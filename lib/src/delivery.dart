import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:microsoft_webui/microsoft_webui.dart'
    show
        BoundaryResolver,
        RenderOptions,
        RenderState,
        WebUIDocumentInjection,
        WebUIRenderer;
import 'package:shelf/shelf.dart';

import 'csp.dart';
import 'diagnostics.dart';
import 'headers.dart';
import 'negotiation.dart';
import 'streaming.dart';

final Uint8List _emptyBytes = Uint8List(0);
final Uint8List _emptyJsonBytes = Uint8List.fromList(const <int>[0x7B, 0x7D]);

const List<String> _routeVaryTokens = <String>['Accept', webuiInventoryHeader];
const List<String> _templatesVaryTokens = <String>[webuiInventoryHeader];

/// Isolate-local HTTP delivery controller bridging [WebUIRenderer] to
/// `package:shelf` routes, `/_webui/templates`, and progressive `<boundary>`
/// HTML streams.
final class WebUIDelivery {
  /// Creates an isolate-local [WebUIDelivery] wrapping [renderer].
  ///
  /// When [basePath] is non-`null` and non-empty (for example `'/dashboard'`),
  /// incoming `request.requestedUri.path` values have [basePath] stripped on a
  /// segment boundary before matching WebUI `<route>` definitions.
  WebUIDelivery(
    WebUIRenderer renderer, {
    String defaultEntryId = 'index.html',
    String? basePath,
    String defaultCacheControl = webuiNoStoreCacheControl,
    int maxInventoryHexLength = 4096,
    int maxTemplateTags = 64,
    Duration defaultMaxPauseDuration = const Duration(seconds: 30),
    WebUIStreamDiagnosticCallback? onStreamDiagnostic,
  }) : this._(
         renderer,
         defaultEntryId: defaultEntryId,
         basePath: basePath,
         defaultCacheControl: defaultCacheControl,
         maxInventoryHexLength: maxInventoryHexLength,
         maxTemplateTags: maxTemplateTags,
         defaultMaxPauseDuration: defaultMaxPauseDuration,
         onStreamDiagnostic: onStreamDiagnostic,
         sessionOpener: defaultSessionOpenerFor(renderer),
       );

  WebUIDelivery._(
    this.renderer, {
    required String defaultEntryId,
    required String? basePath,
    required String defaultCacheControl,
    required int maxInventoryHexLength,
    required int maxTemplateTags,
    required Duration defaultMaxPauseDuration,
    required this._onStreamDiagnostic,
    required this._sessionOpener,
  }) : _defaultEntryId = defaultEntryId,
       _basePath = validateBasePath(basePath),
       _defaultCacheControl = defaultCacheControl,
       _maxInventoryHexLength = maxInventoryHexLength,
       _maxTemplateTags = maxTemplateTags,
       _defaultMaxPauseDuration = defaultMaxPauseDuration {
    validateEntryId(defaultEntryId, 'defaultEntryId');
    if (defaultCacheControl.trim().isEmpty ||
        defaultCacheControl.contains('\r') ||
        defaultCacheControl.contains('\n') ||
        defaultCacheControl.contains('\x00')) {
      throw ArgumentError.value(
        defaultCacheControl,
        'defaultCacheControl',
        'Must be a non-empty single-line header value.',
      );
    }
    if (maxInventoryHexLength < 2 || maxInventoryHexLength.isOdd) {
      throw ArgumentError.value(
        maxInventoryHexLength,
        'maxInventoryHexLength',
        'Must be a positive even integer.',
      );
    }
    if (maxTemplateTags < 1) {
      throw ArgumentError.value(
        maxTemplateTags,
        'maxTemplateTags',
        'Must be at least 1.',
      );
    }
    if (defaultMaxPauseDuration <= Duration.zero) {
      throw ArgumentError.value(
        defaultMaxPauseDuration,
        'defaultMaxPauseDuration',
        'Must be greater than Duration.zero.',
      );
    }
  }

  /// Underlying single-isolate [WebUIRenderer].
  final WebUIRenderer renderer;

  final String _defaultEntryId;
  final String? _basePath;
  final String _defaultCacheControl;
  final int _maxInventoryHexLength;
  final int _maxTemplateTags;
  final Duration _defaultMaxPauseDuration;
  final WebUIStreamDiagnosticCallback? _onStreamDiagnostic;
  final WebUIStreamSessionOpener _sessionOpener;

  late final Handler _templatesHandler = _handleTemplatesRequest;

  /// Hardened Shelf [Handler] serving on-demand component `<template>` JSON for
  /// `GET /_webui/templates?t=<tags>&inv=<hex>`.
  ///
  /// Mount using `router.all('/_webui/templates', delivery.templatesHandler)` so
  /// `HEAD` preserves `Content-Length` and unsupported verbs receive `405` with
  /// `Allow: GET, HEAD`.
  Handler get templatesHandler => _templatesHandler;

  /// Renders a matched route with automatic RFC 9110 `Accept` negotiation
  /// between full UTF-8 HTML and buffered WebUI partial JSON (`application/json`
  /// on `200` `GET`/`HEAD` requests).
  ///
  /// Preserves exact `Content-Length` on `HEAD` requests, merges
  /// `Vary: Accept, X-WebUI-Inventory`, and short-circuits non-`200` partial
  /// requests to `{}` without invoking `libwebui_ffi`.
  Response render(
    Request request, {
    RenderState state = const RenderState.empty(),
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  }) {
    _ensureRendererOpen();
    final effectiveEntryId = entryId ?? _defaultEntryId;
    validateEntryId(effectiveEntryId, 'entryId');
    if (nonce != null) {
      validateWebUICspNonce(nonce);
    }

    final resolvedPath = resolveRequestPath(
      request,
      overridePath: requestPath,
      basePath: _basePath,
    );
    if (resolvedPath == null) {
      return _basePathMismatchResponse(statusCode);
    }

    final isGetOrHead = request.method == 'GET' || request.method == 'HEAD';
    final isPartial =
        isGetOrHead && acceptsWebUIPartial(request.headers['accept']);

    if (isPartial) {
      if (statusCode != 200) {
        return _bufferedResponse(
          request,
          statusCode: statusCode,
          bytes: _emptyJsonBytes,
          contentType: webuiJsonContentType,
          cacheControl: cacheControl,
          callerHeaders: headers,
          requiredVaryTokens: _routeVaryTokens,
        );
      }

      final rawInv = request.headers[webuiInventoryHeader] ?? '';
      if (!validateInventoryHex(rawInv, maxLength: _maxInventoryHexLength)) {
        return _jsonErrorResponse(
          request,
          statusCode: 400,
          errorMessage: 'invalid X-WebUI-Inventory',
          requiredVaryTokens: _routeVaryTokens,
        );
      }

      final partialBytes = renderer.renderPartialBytes(
        state,
        entryId: effectiveEntryId,
        requestPath: resolvedPath,
        inventoryHex: rawInv,
      );
      return _bufferedResponse(
        request,
        statusCode: 200,
        bytes: partialBytes,
        contentType: webuiJsonContentType,
        cacheControl: cacheControl,
        callerHeaders: headers,
        requiredVaryTokens: _routeVaryTokens,
      );
    }

    final effectiveNonce = resolveEffectiveHtmlNonce(
      request,
      explicitNonce: nonce,
    );
    final htmlBytes = renderer.renderBytes(
      state,
      options: RenderOptions(
        entryId: effectiveEntryId,
        requestPath: resolvedPath,
        nonce: effectiveNonce,
      ),
    );
    return _bufferedResponse(
      request,
      statusCode: statusCode,
      bytes: htmlBytes,
      contentType: webuiHtmlContentType,
      cacheControl: cacheControl,
      callerHeaders: headers,
      requiredVaryTokens: _routeVaryTokens,
    );
  }

  /// Renders a matched route with lazy separation between document-shell state
  /// ([htmlShellState]) and route-scoped state ([partialState]).
  ///
  /// - On `200` `GET`/`HEAD` partial requests, skips [htmlShellState], omits
  ///   document-level [injection], evaluates [partialState], and calls
  ///   [WebUIRenderer.renderPartialBytes].
  /// - On non-`200` `GET`/`HEAD` partial requests, skips both state callbacks
  ///   and FFI rendering, returning `{}` with [statusCode].
  /// - On full-HTML requests, evaluates [htmlShellState] then [partialState]
  ///   sequentially, merges `{...?shell, ...?partial}` with [injection], and
  ///   calls [WebUIRenderer.renderBytes].
  FutureOr<Response> renderRoute(
    Request request, {
    FutureOr<Map<String, Object?>> Function()? partialState,
    FutureOr<Map<String, Object?>> Function()? htmlShellState,
    WebUIDocumentInjection? injection,
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  }) {
    _ensureRendererOpen();
    final effectiveEntryId = entryId ?? _defaultEntryId;
    validateEntryId(effectiveEntryId, 'entryId');
    if (nonce != null) {
      validateWebUICspNonce(nonce);
    }
    if (injection != null) {
      // Validate interior NUL invariants synchronously before async callbacks.
      RenderState.fromMap(const <String, Object?>{}, injection: injection);
    }

    final resolvedPath = resolveRequestPath(
      request,
      overridePath: requestPath,
      basePath: _basePath,
    );
    if (resolvedPath == null) {
      return _basePathMismatchResponse(statusCode);
    }

    final isGetOrHead = request.method == 'GET' || request.method == 'HEAD';
    final isPartial =
        isGetOrHead && acceptsWebUIPartial(request.headers['accept']);

    if (isPartial) {
      if (statusCode != 200) {
        return _bufferedResponse(
          request,
          statusCode: statusCode,
          bytes: _emptyJsonBytes,
          contentType: webuiJsonContentType,
          cacheControl: cacheControl,
          callerHeaders: headers,
          requiredVaryTokens: _routeVaryTokens,
        );
      }

      final rawInv = request.headers[webuiInventoryHeader] ?? '';
      if (!validateInventoryHex(rawInv, maxLength: _maxInventoryHexLength)) {
        return _jsonErrorResponse(
          request,
          statusCode: 400,
          errorMessage: 'invalid X-WebUI-Inventory',
          requiredVaryTokens: _routeVaryTokens,
        );
      }

      if (partialState == null) {
        final partialBytes = renderer.renderPartialBytes(
          const RenderState.empty(),
          entryId: effectiveEntryId,
          requestPath: resolvedPath,
          inventoryHex: rawInv,
        );
        return _bufferedResponse(
          request,
          statusCode: 200,
          bytes: partialBytes,
          contentType: webuiJsonContentType,
          cacheControl: cacheControl,
          callerHeaders: headers,
          requiredVaryTokens: _routeVaryTokens,
        );
      }

      final partialOutcome = partialState();
      if (partialOutcome is Map<String, Object?>) {
        return _finishPartialRouteRender(
          request,
          partialMap: partialOutcome,
          entryId: effectiveEntryId,
          resolvedPath: resolvedPath,
          inventoryHex: rawInv,
          cacheControl: cacheControl,
          callerHeaders: headers,
        );
      }
      return partialOutcome.then(
        (partialMap) => _finishPartialRouteRender(
          request,
          partialMap: partialMap,
          entryId: effectiveEntryId,
          resolvedPath: resolvedPath,
          inventoryHex: rawInv,
          cacheControl: cacheControl,
          callerHeaders: headers,
        ),
      );
    }

    final effectiveNonce = resolveEffectiveHtmlNonce(
      request,
      explicitNonce: nonce,
    );

    final shellOutcome = htmlShellState?.call();
    if (shellOutcome is Future<Map<String, Object?>>) {
      return _finishAsyncFullHtmlRouteRender(
        request,
        shellFuture: shellOutcome,
        partialState: partialState,
        injection: injection,
        statusCode: statusCode,
        entryId: effectiveEntryId,
        resolvedPath: resolvedPath,
        effectiveNonce: effectiveNonce,
        cacheControl: cacheControl,
        callerHeaders: headers,
      );
    }

    final shellMap = shellOutcome;
    final partialOutcome = partialState?.call();
    if (partialOutcome is Future<Map<String, Object?>>) {
      return partialOutcome.then(
        (partialMap) => _finishSyncFullHtmlRouteRender(
          request,
          shellMap: shellMap,
          partialMap: partialMap,
          injection: injection,
          statusCode: statusCode,
          entryId: effectiveEntryId,
          resolvedPath: resolvedPath,
          effectiveNonce: effectiveNonce,
          cacheControl: cacheControl,
          callerHeaders: headers,
        ),
      );
    }

    return _finishSyncFullHtmlRouteRender(
      request,
      shellMap: shellMap,
      partialMap: partialOutcome,
      injection: injection,
      statusCode: statusCode,
      entryId: effectiveEntryId,
      resolvedPath: resolvedPath,
      effectiveNonce: effectiveNonce,
      cacheControl: cacheControl,
      callerHeaders: headers,
    );
  }

  /// Renders a full UTF-8 HTML document without partial JSON `Accept`
  /// negotiation and without forcing `Vary: Accept, X-WebUI-Inventory`.
  Response renderHtml(
    Request request, {
    RenderState state = const RenderState.empty(),
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  }) {
    _ensureRendererOpen();
    final effectiveEntryId = entryId ?? _defaultEntryId;
    validateEntryId(effectiveEntryId, 'entryId');
    if (nonce != null) {
      validateWebUICspNonce(nonce);
    }

    final resolvedPath = resolveRequestPath(
      request,
      overridePath: requestPath,
      basePath: _basePath,
    );
    if (resolvedPath == null) {
      return _basePathMismatchResponse(statusCode);
    }

    final effectiveNonce = resolveEffectiveHtmlNonce(
      request,
      explicitNonce: nonce,
    );
    final htmlBytes = renderer.renderBytes(
      state,
      options: RenderOptions(
        entryId: effectiveEntryId,
        requestPath: resolvedPath,
        nonce: effectiveNonce,
      ),
    );
    return _bufferedResponse(
      request,
      statusCode: statusCode,
      bytes: htmlBytes,
      contentType: webuiHtmlContentType,
      cacheControl: cacheControl,
      callerHeaders: headers,
    );
  }

  /// Streams progressive UTF-8 HTML for `<boundary>` templates resolving slots
  /// in final mode via [onBoundary].
  ///
  /// Allocates zero native streaming resources before `onListen`, preserves
  /// `Zone.current` across deferred boundary callbacks, disables `shelf_io`
  /// output buffering, short-circuits `HEAD` and partial-`Accept` preflights,
  /// and enforces [resolveTimeout] (with optional [onBoundaryFallback]) and
  /// [maxPauseDuration].
  Response streamHtml(
    Request request, {
    RenderState initialState = const RenderState.empty(),
    required BoundaryResolver onBoundary,
    Duration? resolveTimeout,
    WebUIBoundaryFallback? onBoundaryFallback,
    Duration? maxPauseDuration,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  }) => buildStreamHtmlResponse(
    renderer: renderer,
    request: request,
    initialState: initialState,
    onBoundary: onBoundary,
    resolveTimeout: resolveTimeout,
    onBoundaryFallback: onBoundaryFallback,
    maxPauseDuration: maxPauseDuration,
    defaultMaxPauseDuration: _defaultMaxPauseDuration,
    defaultEntryId: _defaultEntryId,
    basePath: _basePath,
    defaultCacheControl: _defaultCacheControl,
    onStreamDiagnostic: _onStreamDiagnostic,
    entryId: entryId,
    requestPath: requestPath,
    nonce: nonce,
    cacheControl: cacheControl,
    headers: headers,
  );

  /// Streams progressive UTF-8 HTML for `<boundary>` templates requiring
  /// live updatable `<boundary>` slots via [drive] and
  /// [WebUIShelfStreamController].
  ///
  /// Allocates zero native streaming resources before `onListen`, preserves
  /// `Zone.current` inside [drive], disables `shelf_io` output buffering,
  /// enforces [maxPauseDuration] write-stall eviction, and automatically
  /// downgrades the 129th updatable boundary to final mode.
  Response streamSession(
    Request request, {
    RenderState initialState = const RenderState.empty(),
    required Future<void> Function(WebUIShelfStreamController controller) drive,
    Duration? maxPauseDuration,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  }) => buildStreamSessionResponse(
    renderer: renderer,
    sessionOpener: _sessionOpener,
    request: request,
    initialState: initialState,
    drive: drive,
    maxPauseDuration: maxPauseDuration,
    defaultMaxPauseDuration: _defaultMaxPauseDuration,
    defaultEntryId: _defaultEntryId,
    basePath: _basePath,
    defaultCacheControl: _defaultCacheControl,
    onStreamDiagnostic: _onStreamDiagnostic,
    entryId: entryId,
    requestPath: requestPath,
    nonce: nonce,
    cacheControl: cacheControl,
    headers: headers,
  );

  void _ensureRendererOpen() {
    if (renderer.isClosed) {
      throw StateError('WebUIRenderer is closed.');
    }
  }

  Response _finishPartialRouteRender(
    Request request, {
    required Map<String, Object?> partialMap,
    required String entryId,
    required String resolvedPath,
    required String inventoryHex,
    required String? cacheControl,
    required Map<String, String>? callerHeaders,
  }) {
    _ensureRendererOpen();
    final state = RenderState.fromMap(partialMap);
    final partialBytes = renderer.renderPartialBytes(
      state,
      entryId: entryId,
      requestPath: resolvedPath,
      inventoryHex: inventoryHex,
    );
    return _bufferedResponse(
      request,
      statusCode: 200,
      bytes: partialBytes,
      contentType: webuiJsonContentType,
      cacheControl: cacheControl,
      callerHeaders: callerHeaders,
      requiredVaryTokens: _routeVaryTokens,
    );
  }

  Future<Response> _finishAsyncFullHtmlRouteRender(
    Request request, {
    required Future<Map<String, Object?>> shellFuture,
    required FutureOr<Map<String, Object?>> Function()? partialState,
    required WebUIDocumentInjection? injection,
    required int statusCode,
    required String entryId,
    required String resolvedPath,
    required String? effectiveNonce,
    required String? cacheControl,
    required Map<String, String>? callerHeaders,
  }) async {
    final shellMap = await shellFuture;
    final partialMap = partialState == null ? null : await partialState();
    return _finishSyncFullHtmlRouteRender(
      request,
      shellMap: shellMap,
      partialMap: partialMap,
      injection: injection,
      statusCode: statusCode,
      entryId: entryId,
      resolvedPath: resolvedPath,
      effectiveNonce: effectiveNonce,
      cacheControl: cacheControl,
      callerHeaders: callerHeaders,
    );
  }

  Response _finishSyncFullHtmlRouteRender(
    Request request, {
    required Map<String, Object?>? shellMap,
    required Map<String, Object?>? partialMap,
    required WebUIDocumentInjection? injection,
    required int statusCode,
    required String entryId,
    required String resolvedPath,
    required String? effectiveNonce,
    required String? cacheControl,
    required Map<String, String>? callerHeaders,
  }) {
    _ensureRendererOpen();
    final merged = <String, Object?>{...?shellMap, ...?partialMap};
    final state = RenderState.fromMap(merged, injection: injection);
    final htmlBytes = renderer.renderBytes(
      state,
      options: RenderOptions(
        entryId: entryId,
        requestPath: resolvedPath,
        nonce: effectiveNonce,
      ),
    );
    return _bufferedResponse(
      request,
      statusCode: statusCode,
      bytes: htmlBytes,
      contentType: webuiHtmlContentType,
      cacheControl: cacheControl,
      callerHeaders: callerHeaders,
      requiredVaryTokens: _routeVaryTokens,
    );
  }

  Response _handleTemplatesRequest(Request request) {
    _ensureRendererOpen();
    if (request.method != 'GET' && request.method != 'HEAD') {
      final errBytes = utf8.encode('{"error":"method not allowed"}');
      return Response(
        405,
        body: errBytes,
        headers: <String, String>{
          'Allow': 'GET, HEAD',
          'Content-Type': webuiJsonContentType,
          'Content-Length': '${errBytes.length}',
          'Cache-Control': webuiNoStoreCacheControl,
          'X-Content-Type-Options': 'nosniff',
        },
      );
    }

    final rawQuery = request.requestedUri.query;
    if (rawQuery.length > maxTemplatesQueryLength) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'query string exceeds maximum length',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }

    final Map<String, List<String>> queryParams;
    try {
      queryParams = request.requestedUri.queryParametersAll;
    } on FormatException {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'malformed query encoding',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }

    final invValues = queryParams['inv'];
    if (invValues != null && invValues.length > 1) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'duplicate inv query parameter',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }

    final queryInv = (invValues != null && invValues.isNotEmpty)
        ? invValues.first
        : '';
    final headerInv = request.headers[webuiInventoryHeader] ?? '';
    if (queryInv.isNotEmpty &&
        !validateInventoryHex(queryInv, maxLength: _maxInventoryHexLength)) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'invalid inv query parameter',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }
    if (headerInv.isNotEmpty &&
        !validateInventoryHex(headerInv, maxLength: _maxInventoryHexLength)) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'invalid X-WebUI-Inventory',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }
    final effectiveInv = queryInv.isNotEmpty ? queryInv : headerInv;

    final rawTags = queryParams['t'];
    if (rawTags == null || rawTags.isEmpty) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'missing t query parameter',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }
    final validatedTags = parseAndValidateTemplateTags(
      rawTags,
      maxTags: _maxTemplateTags,
    );
    if (validatedTags == null) {
      return _jsonErrorResponse(
        request,
        statusCode: 400,
        errorMessage: 'invalid component tag names',
        requiredVaryTokens: _templatesVaryTokens,
      );
    }

    final payloadBytes = renderer.renderComponentTemplatesBytes(
      validatedTags,
      inventoryHex: effectiveInv,
    );
    return _bufferedResponse(
      request,
      statusCode: 200,
      bytes: payloadBytes,
      contentType: webuiJsonContentType,
      cacheControl: webuiNoStoreCacheControl,
      callerHeaders: null,
      requiredVaryTokens: _templatesVaryTokens,
    );
  }

  Response _bufferedResponse(
    Request request, {
    required int statusCode,
    required Uint8List bytes,
    required String contentType,
    required String? cacheControl,
    required Map<String, String>? callerHeaders,
    List<String> requiredVaryTokens = const <String>[],
  }) {
    final responseHeaders = mergeResponseHeaders(
      callerHeaders: callerHeaders,
      contentType: contentType,
      contentLength: bytes.length,
      explicitCacheControl: cacheControl,
      defaultCacheControl: _defaultCacheControl,
      requiredVaryTokens: requiredVaryTokens,
    );
    final body = request.method == 'HEAD' ? _emptyBytes : bytes;
    return Response(statusCode, body: body, headers: responseHeaders);
  }

  Response _jsonErrorResponse(
    Request request, {
    required int statusCode,
    required String errorMessage,
    required List<String> requiredVaryTokens,
  }) {
    final bytes = utf8.encode(
      jsonEncode(<String, String>{'error': errorMessage}),
    );
    final responseHeaders = mergeResponseHeaders(
      callerHeaders: null,
      contentType: webuiJsonContentType,
      contentLength: bytes.length,
      explicitCacheControl: webuiNoStoreCacheControl,
      defaultCacheControl: webuiNoStoreCacheControl,
      requiredVaryTokens: requiredVaryTokens,
    );
    final body = request.method == 'HEAD' ? _emptyBytes : bytes;
    return Response(statusCode, body: body, headers: responseHeaders);
  }

  Response _basePathMismatchResponse(int statusCode) => Response(
    statusCode == 200 ? 404 : statusCode,
    body: _emptyBytes,
    headers: const <String, String>{
      'Content-Length': '0',
      'Cache-Control': webuiNoStoreCacheControl,
      'X-Content-Type-Options': 'nosniff',
    },
  );
}

/// Package-internal test constructor exposing a custom [sessionOpener] seam for
/// deterministic Tier 2 `streamSession` unit tests.
WebUIDelivery createWebUIDeliveryForTesting(
  WebUIRenderer renderer, {
  String defaultEntryId = 'index.html',
  String? basePath,
  String defaultCacheControl = webuiNoStoreCacheControl,
  int maxInventoryHexLength = 4096,
  int maxTemplateTags = 64,
  Duration defaultMaxPauseDuration = const Duration(seconds: 30),
  WebUIStreamDiagnosticCallback? onStreamDiagnostic,
  required WebUIStreamSessionOpener sessionOpener,
}) => WebUIDelivery._(
  renderer,
  defaultEntryId: defaultEntryId,
  basePath: basePath,
  defaultCacheControl: defaultCacheControl,
  maxInventoryHexLength: maxInventoryHexLength,
  maxTemplateTags: maxTemplateTags,
  defaultMaxPauseDuration: defaultMaxPauseDuration,
  onStreamDiagnostic: onStreamDiagnostic,
  sessionOpener: sessionOpener,
);
