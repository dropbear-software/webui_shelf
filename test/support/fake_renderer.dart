import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:microsoft_webui/microsoft_webui.dart';
// ignore: implementation_imports
import 'package:microsoft_webui/src/state.dart' show prepareRenderStateUtf8;
import 'package:webui_shelf/src/streaming.dart'
    show WebUIStreamSessionHandle, WebUIStreamSessionOpener;

/// Recorded buffered `renderBytes` call on [FakeWebUIRenderer].
final class RecordedRenderCall {
  /// Creates a [RecordedRenderCall].
  const RecordedRenderCall({required this.stateJson, required this.options});

  /// Decoded UTF-8 JSON string passed to `renderBytes`.
  final String stateJson;

  /// Per-request [RenderOptions] forwarded to `renderBytes`.
  final RenderOptions options;
}

/// Recorded `renderPartialBytes` call on [FakeWebUIRenderer].
final class RecordedPartialCall {
  /// Creates a [RecordedPartialCall].
  const RecordedPartialCall({
    required this.stateJson,
    required this.entryId,
    required this.requestPath,
    required this.inventoryHex,
  });

  /// Decoded UTF-8 JSON string passed to `renderPartialBytes`.
  final String stateJson;

  /// Target HTML entry document identifier.
  final String entryId;

  /// Target request pathname.
  final String requestPath;

  /// Client inventory hex bitmask.
  final String inventoryHex;
}

/// Recorded `renderComponentTemplatesBytes` call on [FakeWebUIRenderer].
final class RecordedTemplatesCall {
  /// Creates a [RecordedTemplatesCall].
  const RecordedTemplatesCall({
    required this.componentTags,
    required this.inventoryHex,
  });

  /// Requested custom-element tag list.
  final List<String> componentTags;

  /// Client inventory hex bitmask.
  final String inventoryHex;
}

/// Deterministic in-memory [WebUIRenderer] double for unit tests.
final class FakeWebUIRenderer implements WebUIRenderer {
  /// Creates a [FakeWebUIRenderer] with optional scripted [boundaries].
  FakeWebUIRenderer({
    this.plugin = const HydrationPlugin.webui(),
    List<BoundaryDescriptor>? boundaries,
  }) : scriptedBoundaries =
           boundaries ??
           const <BoundaryDescriptor>[
             BoundaryDescriptor(
               instanceId: 1,
               declarationId: 0,
               owner: 'stream-page',
               name: 'summary',
               key: NoBoundaryKey(),
             ),
           ];

  @override
  final HydrationPlugin plugin;

  /// Scripted `<boundary>` descriptors emitted during streaming.
  List<BoundaryDescriptor> scriptedBoundaries;

  /// Optional exception thrown when opening a session in [sessionOpener].
  Object? throwOnSessionOpen;

  /// Optional exception thrown when calling [FakeStreamingSession.start].
  Object? throwOnSessionStart;

  /// Optional exception thrown when calling [FakeStreamingSession.advance].
  Object? throwOnSessionAdvance;

  /// Optional exception thrown when resuming a specific `instanceId` in
  /// [FakeStreamingSession.resume].
  Map<int, Object> throwOnResumeByInstanceId = <int, Object>{};

  /// Optional exception thrown when resuming a specific `instanceId` in
  /// [FakeStreamingSession.resumeCurrent].
  Map<int, Object> throwOnResumeCurrentByInstanceId = <int, Object>{};

  /// Optional exception thrown when calling [FakeStreamingSession.update].
  Object? throwOnSessionUpdate;

  /// Recorded buffered `renderBytes` calls.
  final List<RecordedRenderCall> renderCalls = <RecordedRenderCall>[];

  /// Recorded `renderPartialBytes` calls.
  final List<RecordedPartialCall> partialCalls = <RecordedPartialCall>[];

  /// Recorded `renderComponentTemplatesBytes` calls.
  final List<RecordedTemplatesCall> templatesCalls = <RecordedTemplatesCall>[];

  /// Total number of streaming sessions opened (`onListen` invocations).
  int openStreamCalls = 0;

  /// Number of currently open streaming sessions not yet closed/cancelled.
  int activeOpenSessions = 0;

  /// All [FakeStreamingSession] instances created by [sessionOpener].
  final List<FakeStreamingSession> createdSessions = <FakeStreamingSession>[];

  bool _isClosed = false;

  @override
  bool get isClosed => _isClosed;

  /// Returns a [WebUIStreamSessionOpener] wired to this fake renderer's
  /// counters and scripted boundaries for `createWebUIDeliveryForTesting`.
  WebUIStreamSessionOpener get sessionOpener => (RenderOptions options) {
    if (_isClosed) {
      throw StateError('WebUIRenderer is closed.');
    }
    final openError = throwOnSessionOpen;
    if (openError != null) {
      throw openError;
    }
    openStreamCalls++;
    activeOpenSessions++;
    final session = FakeStreamingSession(
      owner: this,
      options: options,
      boundaries: List<BoundaryDescriptor>.of(scriptedBoundaries),
    );
    createdSessions.add(session);
    return session;
  };

  @override
  List<String> readTokens() {
    _ensureOpen();
    return const <String>['--brand-primary'];
  }

  @override
  Uint8List renderBytes(
    RenderState state, {
    RenderOptions options = const RenderOptions(),
  }) {
    _ensureOpen();
    final stateJson = _decodeStateJson(state);
    renderCalls.add(RecordedRenderCall(stateJson: stateJson, options: options));
    final nonceAttr = options.nonce == null ? '' : ' nonce="${options.nonce}"';
    final html =
        '<!doctype html><html><head>'
        '<script id="webui-data" type="application/json"$nonceAttr>'
        '$stateJson</script></head>'
        '<body data-entry="${options.entryId}" '
        'data-path="${options.requestPath}">ok</body></html>';
    return utf8.encode(html);
  }

  @override
  String renderHtml(
    RenderState state, {
    RenderOptions options = const RenderOptions(),
  }) => utf8.decode(renderBytes(state, options: options));

  @override
  Uint8List renderPartialBytes(
    RenderState state, {
    String entryId = 'index.html',
    required String requestPath,
    String inventoryHex = '',
  }) {
    _ensureOpen();
    final stateJson = _decodeStateJson(state);
    partialCalls.add(
      RecordedPartialCall(
        stateJson: stateJson,
        entryId: entryId,
        requestPath: requestPath,
        inventoryHex: inventoryHex,
      ),
    );
    final payload = <String, Object?>{
      'state': jsonDecode(stateJson),
      'templates': const <String, String>{},
      'componentStyles': const <String, String>{},
      'inventory': inventoryHex.isEmpty ? '01' : inventoryHex,
      'path': requestPath,
      'chain': <String>[requestPath],
    };
    return utf8.encode(jsonEncode(payload));
  }

  @override
  Uint8List renderComponentTemplatesBytes(
    List<String> componentTags, {
    String inventoryHex = '',
  }) {
    _ensureOpen();
    templatesCalls.add(
      RecordedTemplatesCall(
        componentTags: List<String>.unmodifiable(componentTags),
        inventoryHex: inventoryHex,
      ),
    );
    final payload = <String, Object?>{
      'templates': <String, String>{
        for (final tag in componentTags) tag: '<template id="$tag"></template>',
      },
      'inventory': inventoryHex.isEmpty ? '03' : inventoryHex,
    };
    return utf8.encode(jsonEncode(payload));
  }

  @override
  WebUIStreamingSession openStream({
    RenderOptions options = const RenderOptions(),
  }) {
    throw UnsupportedError(
      'WebUIStreamingSession is a final native class; wire '
      'createWebUIDeliveryForTesting(renderer, sessionOpener: '
      'renderer.sessionOpener) in unit tests.',
    );
  }

  @override
  Stream<Uint8List> streamBytes(
    RenderState initialState, {
    RenderOptions options = const RenderOptions(),
    required BoundaryResolver onBoundary,
  }) {
    throw UnsupportedError(
      'WebUIDelivery.streamHtml uses sessionOpener directly; wire '
      'createWebUIDeliveryForTesting(renderer, sessionOpener: '
      'renderer.sessionOpener) in unit tests.',
    );
  }

  @override
  void close() {
    _isClosed = true;
  }

  void _ensureOpen() {
    if (_isClosed) {
      throw StateError('WebUIRenderer is closed.');
    }
  }
}

/// Deterministic in-memory [WebUIStreamSessionHandle] double mimicking WebUI
/// `v3.6.0` Rust `ContinuationVm` and `SessionCore` state transitions (`start`,
/// `resume`, `resumeCurrent`, `deferredCount`, `update`, `advance`, `close`,
/// `_retainedState` top-level overlays, `at_body_end` gating, and
/// 128-updatable-occurrence enforcement).
final class FakeStreamingSession implements WebUIStreamSessionHandle {
  /// Creates a [FakeStreamingSession].
  FakeStreamingSession({
    required this.owner,
    required this.options,
    required this.boundaries,
  });

  /// Parent [FakeWebUIRenderer] tracking open session counts.
  final FakeWebUIRenderer owner;

  /// Render options passed when opening this session.
  final RenderOptions options;

  /// Scripted boundaries traversed by this session.
  final List<BoundaryDescriptor> boundaries;

  final Set<int> _updatableIds = <int>{};
  final Map<int, BoundaryDescriptor> _parkedBoundaries =
      <int, BoundaryDescriptor>{};
  final Map<String, Object?> _retainedState = <String, Object?>{};

  /// Recorded `(instanceId, mode)` tuples passed to [resume].
  final List<(int, BoundaryMode)> resumeCalls = <(int, BoundaryMode)>[];

  /// Recorded `(instanceId, mode)` tuples passed to [resumeCurrent].
  final List<(int, BoundaryMode)> resumeCurrentCalls = <(int, BoundaryMode)>[];

  /// Recorded `(instanceId, patchJson)` tuples passed to [update].
  final List<(int, String)> updateCalls = <(int, String)>[];

  /// Total number of [advance] calls invoked on this session.
  int advanceCallCount = 0;

  bool _isClosed = false;
  bool _started = false;
  bool _done = false;
  bool _failed = false;
  bool _awaitingAdvance = false;
  bool _atBodyEnd = false;
  int _nextIndex = 0;
  BoundaryDescriptor? _currentPending;

  @override
  bool get isClosed => _isClosed;

  @override
  int get deferredCount {
    _checkUsable('deferred_count');
    return _parkedBoundaries.length;
  }

  /// Snapshot of the session's current retained top-level state map.
  Map<String, Object?> get retainedStateSnapshot =>
      Map<String, Object?>.unmodifiable(_retainedState);

  @override
  WebUIStreamingStep start(RenderState initialState) {
    _checkUsable('start');
    if (_started) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_start',
        message: 'session already started',
      );
    }
    _started = true;
    final startError = owner.throwOnSessionStart;
    if (startError != null) {
      _failed = true;
      throw startError;
    }

    final initJson = _decodeStateJson(initialState);
    final decodedInit = jsonDecode(initJson);
    if (decodedInit is Map<String, Object?>) {
      _retainedState
        ..clear()
        ..addAll(decodedInit);
    }

    final nonceAttr = options.nonce == null ? '' : ' nonce="${options.nonce}"';
    if (boundaries.isEmpty) {
      _done = true;
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<!doctype html><html><head><meta name="webui-nonce"$nonceAttr></head>'
          '<body data-init=\'$initJson\'></body></html><!-- [0,4,0,{}] -->',
        ),
        done: true,
      );
    }

    final first = boundaries[_nextIndex++];
    _currentPending = first;
    return WebUIStreamingStep(
      bytes: utf8.encode(
        '<!doctype html><html><head><meta name="webui-nonce"$nonceAttr></head>'
        '<body data-path="${options.requestPath}" data-init=\'$initJson\'>',
      ),
      done: false,
      boundary: first,
    );
  }

  @override
  WebUIStreamingStep resume(
    int boundaryInstanceId,
    RenderState state, {
    BoundaryMode mode = BoundaryMode.finalMode,
  }) {
    _checkUsable('resume');
    if (!_started || _done) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_resume',
        message: 'invalid session state for resume',
      );
    }

    final injected = owner.throwOnResumeByInstanceId[boundaryInstanceId];
    if (injected != null) {
      _failed = true;
      throw injected;
    }

    final stateJson = _decodeStateJson(state);
    final decoded = jsonDecode(stateJson);
    if (decoded is! Map<String, Object?>) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_resume',
        message: 'boundary state must be a JSON object',
      );
    }

    // 1. Inline commit on the active cursor boundary.
    final pending = _currentPending;
    if (!_atBodyEnd &&
        !_awaitingAdvance &&
        pending != null &&
        pending.instanceId == boundaryInstanceId) {
      _registerUpdatableIfNeeded(boundaryInstanceId, mode, 'resume');
      _retainedState.addAll(decoded);
      final retainedJson = jsonEncode(_retainedState);
      resumeCalls.add((boundaryInstanceId, mode));
      _currentPending = null;
      _awaitingAdvance = true;
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<div data-boundary="${pending.name}" '
          'data-id="$boundaryInstanceId" '
          'data-mode="${mode.name}">$retainedJson</div>',
        ),
        done: false,
      );
    }

    // 2. Deferred commit on a parked boundary.
    if (_parkedBoundaries.containsKey(boundaryInstanceId)) {
      if (!_atBodyEnd) {
        _failed = true;
        throw const WebUIException(
          operation: 'webui_streaming_session_resume',
          message: 'deferred_boundary_requires_body_end_error',
        );
      }
      _registerUpdatableIfNeeded(boundaryInstanceId, mode, 'resume');
      final parked = _parkedBoundaries.remove(boundaryInstanceId)!;
      _retainedState.addAll(decoded);
      final retainedJson = jsonEncode(_retainedState);
      resumeCalls.add((boundaryInstanceId, mode));
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<template for="wb$boundaryInstanceId" '
          'data-boundary="${parked.name}" '
          'data-mode="${mode.name}">$retainedJson</template>\n',
        ),
        done: false,
      );
    }

    _failed = true;
    throw const WebUIException(
      operation: 'webui_streaming_session_resume',
      message: 'invalid resume state or boundary instance id',
    );
  }

  @override
  WebUIStreamingStep resumeCurrent(
    int boundaryInstanceId, {
    BoundaryMode mode = BoundaryMode.finalMode,
  }) {
    _checkUsable('resume_current');
    if (!_started || _done) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_resume_current',
        message: 'invalid session state for resumeCurrent',
      );
    }

    final injected = owner.throwOnResumeCurrentByInstanceId[boundaryInstanceId];
    if (injected != null) {
      _failed = true;
      throw injected;
    }

    final retainedJson = jsonEncode(_retainedState);

    // 1. Inline commit against retained state at the active cursor boundary.
    final pending = _currentPending;
    if (!_atBodyEnd &&
        !_awaitingAdvance &&
        pending != null &&
        pending.instanceId == boundaryInstanceId) {
      _registerUpdatableIfNeeded(boundaryInstanceId, mode, 'resume_current');
      resumeCurrentCalls.add((boundaryInstanceId, mode));
      _currentPending = null;
      _awaitingAdvance = true;
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<div data-boundary="${pending.name}" '
          'data-id="$boundaryInstanceId" '
          'data-current="true" '
          'data-mode="${mode.name}">$retainedJson</div>',
        ),
        done: false,
      );
    }

    // 2. Deferred commit against retained state at `body_end`.
    if (_parkedBoundaries.containsKey(boundaryInstanceId)) {
      if (!_atBodyEnd) {
        _failed = true;
        throw const WebUIException(
          operation: 'webui_streaming_session_resume_current',
          message: 'deferred_boundary_requires_body_end_error',
        );
      }
      _registerUpdatableIfNeeded(boundaryInstanceId, mode, 'resume_current');
      final parked = _parkedBoundaries.remove(boundaryInstanceId)!;
      resumeCurrentCalls.add((boundaryInstanceId, mode));
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<template for="wb$boundaryInstanceId" '
          'data-boundary="${parked.name}" '
          'data-current="true" '
          'data-mode="${mode.name}">$retainedJson</template>\n',
        ),
        done: false,
      );
    }

    _failed = true;
    throw const WebUIException(
      operation: 'webui_streaming_session_resume_current',
      message: 'invalid resumeCurrent state or boundary instance id',
    );
  }

  @override
  WebUIStreamingStep advance() {
    _checkUsable('advance');
    advanceCallCount++;
    final injected = owner.throwOnSessionAdvance;
    if (injected != null) {
      _failed = true;
      throw injected;
    }
    if (!_started || _done) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_advance',
        message: 'session is not awaiting advance',
      );
    }

    // 1. Deferring/parking the currently suspended cursor boundary.
    final pending = _currentPending;
    if (pending != null && !_awaitingAdvance && !_atBodyEnd) {
      if (!pending.deferrable) {
        _failed = true;
        throw const WebUIException(
          operation: 'webui_streaming_session_advance',
          message: 'boundary-not-deferrable',
        );
      }
      _parkedBoundaries[pending.instanceId] = pending;
      _currentPending = null;
      final placeholder =
          '<?wb${pending.instanceId}>'
          '<div data-fallback="${pending.name}">loading</div>';
      return _advanceShellWalk(prefixHtml: placeholder);
    }

    // 2. Advancing after an inline resume/resumeCurrent commit.
    if (_awaitingAdvance && _currentPending == null && !_atBodyEnd) {
      _awaitingAdvance = false;
      return _advanceShellWalk(prefixHtml: '');
    }

    // 3. Final advance at `body_end` once all deferred boundaries have resumed.
    if (_atBodyEnd) {
      if (_parkedBoundaries.isNotEmpty) {
        _failed = true;
        throw const WebUIException(
          operation: 'webui_streaming_session_advance',
          message:
              'deferred_boundary_requires_body_end_error: '
              'unresolved deferred boundaries remain',
        );
      }
      _atBodyEnd = false;
      _done = true;
      return WebUIStreamingStep(
        bytes: utf8.encode('</body></html><!-- [99,4,0,{}] -->'),
        done: true,
      );
    }

    _failed = true;
    throw const WebUIException(
      operation: 'webui_streaming_session_advance',
      message: 'session is not awaiting advance',
    );
  }

  WebUIStreamingStep _advanceShellWalk({required String prefixHtml}) {
    if (_nextIndex < boundaries.length) {
      final next = boundaries[_nextIndex++];
      _currentPending = next;
      return WebUIStreamingStep(
        bytes: utf8.encode('$prefixHtml<!-- next:${next.name} -->'),
        done: false,
        boundary: next,
      );
    }

    if (_parkedBoundaries.isNotEmpty) {
      _atBodyEnd = true;
      return WebUIStreamingStep(
        bytes: utf8.encode('$prefixHtml<!-- body_end -->'),
        done: false,
      );
    }

    _done = true;
    return WebUIStreamingStep(
      bytes: utf8.encode('$prefixHtml</body></html><!-- [99,4,0,{}] -->'),
      done: true,
    );
  }

  void _registerUpdatableIfNeeded(
    int boundaryInstanceId,
    BoundaryMode mode,
    String op,
  ) {
    if (mode == BoundaryMode.updatable) {
      if (_updatableIds.length >= 128) {
        _failed = true;
        throw WebUIException(
          operation: 'webui_streaming_session_$op',
          message: 'maximum 128 updatable boundary occurrences exceeded',
        );
      }
      _updatableIds.add(boundaryInstanceId);
    }
  }

  @override
  Uint8List update(int boundaryInstanceId, RenderState state) {
    _checkUsable('update');
    if (_done) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'the streaming response has already completed',
      );
    }
    if (!_updatableIds.contains(boundaryInstanceId)) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'boundary instance is not updatable',
      );
    }
    final injected = owner.throwOnSessionUpdate;
    if (injected != null) {
      _failed = true;
      throw injected;
    }

    final patchJson = _decodeStateJson(state);
    updateCalls.add((boundaryInstanceId, patchJson));
    return utf8.encode(
      '<script type="webui/patch" data-target="$boundaryInstanceId">'
      '$patchJson</script>',
    );
  }

  @override
  void close() {
    if (_isClosed) {
      return;
    }
    _isClosed = true;
    owner.activeOpenSessions--;
  }

  void _checkUsable(String op) {
    if (_isClosed) {
      throw StateError('FakeStreamingSession is closed ($op).');
    }
    if (_failed) {
      throw WebUIException(
        operation: 'webui_streaming_session_$op',
        message: 'streaming session previously failed',
      );
    }
  }
}

String _decodeStateJson(RenderState state) {
  final prepared = prepareRenderStateUtf8(state);
  if (prepared.validateNulOnCopy && prepared.bytes.contains(0)) {
    throw ArgumentError.value(
      prepared.bytes,
      'utf8Json',
      'Must not contain interior NUL bytes.',
    );
  }
  return utf8.decode(prepared.bytes);
}
