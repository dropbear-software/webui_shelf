import 'package:shelf/shelf.dart';

/// Canonical `Content-Type` header value for UTF-8 HTML documents.
const String webuiHtmlContentType = 'text/html; charset=utf-8';

/// Canonical `Content-Type` header value for WebUI partial JSON.
const String webuiJsonContentType = 'application/json';

/// Canonical `Cache-Control` header value for content-addressed WebUI assets.
const String webuiImmutableCacheControl = 'public, max-age=31536000, immutable';

/// Canonical `Cache-Control` header value for mutable static assets requiring
/// `ETag` or `Last-Modified` revalidation.
const String webuiRevalidateCacheControl = 'no-cache';

/// Canonical `Cache-Control` header value disabling storage of dynamic SSR,
/// partial JSON, and progressive streaming responses.
const String webuiNoStoreCacheControl = 'no-store';

/// HTTP request header sent by `@microsoft/webui-delivery` carrying the
/// client's known component style bitmask (`X-WebUI-Style-Inventory`).
const String webuiStyleInventoryHeader = 'X-WebUI-Style-Inventory';

/// HTTP request header sent by `@microsoft/webui-delivery` carrying the
/// client's build identifier (`X-WebUI-Build`).
const String webuiBuildHeader = 'X-WebUI-Build';

/// HTTP request header sent by `@microsoft/webui-delivery` (`'1'`) on
/// speculative `routePreload()` partial fetches (`X-WebUI-Prefetch`).
const String webuiPrefetchHeader = 'X-WebUI-Prefetch';

/// Request headers sent by `@microsoft/webui-delivery` on partial route
/// `fetch()` calls, suitable for CORS `Access-Control-Allow-Headers`
/// allowlists.
const List<String> webuiDeliveryRequestHeaders = <String>[
  webuiStyleInventoryHeader,
  webuiBuildHeader,
  webuiPrefetchHeader,
];

/// Merges [requiredTokens] into an [existing] HTTP `Vary` header value without
/// duplicating tokens case-insensitively or overwriting `Vary: *`.
///
/// Preserves existing token ordering and casing, appending missing entries from
/// [requiredTokens] in their supplied canonical casing.
String mergeVaryHeader(String? existing, List<String> requiredTokens) {
  final seenLower = <String>{};
  final merged = <String>[];

  if (existing != null && existing.isNotEmpty) {
    for (final rawToken in existing.split(',')) {
      final token = rawToken.trim();
      if (token.isEmpty) {
        continue;
      }
      if (token == '*') {
        return '*';
      }
      if (seenLower.add(token.toLowerCase())) {
        merged.add(token);
      }
    }
  }

  for (final rawRequired in requiredTokens) {
    final token = rawRequired.trim();
    if (token.isEmpty) {
      continue;
    }
    if (token == '*') {
      return '*';
    }
    if (seenLower.add(token.toLowerCase())) {
      merged.add(token);
    }
  }

  return merged.join(', ');
}

/// Assembles response headers case-insensitively while enforcing WebUI security
/// and cache invariants.
Map<String, String> mergeResponseHeaders({
  Map<String, String>? callerHeaders,
  required String contentType,
  int? contentLength,
  String? explicitCacheControl,
  required String defaultCacheControl,
  List<String> requiredVaryTokens = const <String>[],
  Map<String, String> extraFixedHeaders = const <String, String>{},
}) {
  final byLower = <String, ({String name, String value})>{};
  String? existingVary;
  String? callerCacheControl;

  if (callerHeaders != null) {
    for (final entry in callerHeaders.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'vary') {
        existingVary = existingVary == null
            ? entry.value
            : '$existingVary, ${entry.value}';
      } else if (lower == 'cache-control') {
        callerCacheControl = entry.value;
      }
      byLower[lower] = (name: entry.key, value: entry.value);
    }
  }

  for (final entry in extraFixedHeaders.entries) {
    byLower[entry.key.toLowerCase()] = (name: entry.key, value: entry.value);
  }

  byLower['content-type'] = (name: 'Content-Type', value: contentType);
  if (contentLength != null) {
    byLower['content-length'] = (
      name: 'Content-Length',
      value: '$contentLength',
    );
  } else {
    byLower.remove('content-length');
  }
  byLower['x-content-type-options'] = (
    name: 'X-Content-Type-Options',
    value: 'nosniff',
  );
  byLower['cache-control'] = (
    name: 'Cache-Control',
    value: explicitCacheControl ?? callerCacheControl ?? defaultCacheControl,
  );

  if (requiredVaryTokens.isNotEmpty) {
    final vary = mergeVaryHeader(existingVary, requiredVaryTokens);
    if (vary.isNotEmpty) {
      byLower['vary'] = (name: 'Vary', value: vary);
    }
  } else if (existingVary != null) {
    byLower['vary'] = (name: 'Vary', value: existingVary);
  }

  return <String, String>{
    for (final entry in byLower.values) entry.name: entry.value,
  };
}

/// Validates that [entryId] is non-empty and contains no interior NUL
/// characters.
void validateEntryId(String entryId, [String argumentName = 'entryId']) {
  if (entryId.isEmpty) {
    throw ArgumentError.value(
      entryId,
      argumentName,
      'Entry ID must not be empty.',
    );
  }
  if (entryId.contains('\x00')) {
    throw ArgumentError.value(
      entryId,
      argumentName,
      'Entry ID must not contain interior NUL characters.',
    );
  }
}

/// Validates and normalizes an optional mount [basePath] (returning `null` when
/// disabled via `null` or `''`).
///
/// Throws an [ArgumentError] if [basePath] does not start with `'/'`, equals
/// `'/'`, ends with `'/'`, or contains `'?'`, `'#'`, `'\\'`, NUL, CR, or LF.
String? validateBasePath(String? basePath) {
  if (basePath == null || basePath.isEmpty) {
    return null;
  }
  if (!basePath.startsWith('/')) {
    throw ArgumentError.value(basePath, 'basePath', 'Must start with "/".');
  }
  if (basePath == '/' || basePath.endsWith('/')) {
    throw ArgumentError.value(
      basePath,
      'basePath',
      'Must not equal "/" or end with a trailing "/".',
    );
  }
  if (_containsForbiddenPathChar(basePath)) {
    throw ArgumentError.value(
      basePath,
      'basePath',
      r'Must not contain "?", "#", "\", NUL, CR, or LF.',
    );
  }
  return basePath;
}

/// Resolves the pathname forwarded to WebUI route matching for [request].
///
/// When [overridePath] is non-`null`, validates it synchronously (throwing an
/// [ArgumentError] on invalid syntax) and bypasses [basePath] stripping. When
/// [overridePath] is `null`, inspects `request.requestedUri.path` and strips an
/// active [basePath] on a segment boundary, returning `null` when the request
/// URL does not fall under [basePath] or contains forbidden control characters.
String? resolveRequestPath(
  Request request, {
  String? overridePath,
  String? basePath,
}) {
  if (overridePath != null) {
    if (overridePath.isEmpty ||
        !overridePath.startsWith('/') ||
        _containsForbiddenPathChar(overridePath)) {
      throw ArgumentError.value(
        overridePath,
        'requestPath',
        r'Must start with "/" and contain no "?", "#", "\", NUL, CR, or LF.',
      );
    }
    return overridePath;
  }

  final normalizedBase = validateBasePath(basePath);
  final rawPath = request.requestedUri.path.isEmpty
      ? '/'
      : request.requestedUri.path;
  if (!rawPath.startsWith('/') || _containsForbiddenPathChar(rawPath)) {
    return null;
  }
  if (normalizedBase == null) {
    return rawPath;
  }
  if (rawPath == normalizedBase) {
    return '/';
  }
  if (rawPath.startsWith('$normalizedBase/')) {
    return rawPath.substring(normalizedBase.length);
  }
  return null;
}

/// Validates an untrusted `X-WebUI-Style-Inventory` header token matching
/// upstream `resolve_client_inventory` syntax.
///
/// Returns `true` when [value] is empty, consists of an even number of ASCII
/// hexadecimal characters (`<= maxLength`), or is a build-guarded
/// `<buildId>:<hex>` token (`<= maxLength`) with a non-empty visible printable
/// ASCII `<buildId>` (`0x21..0x7E`) before the final `':'` and an empty or
/// even-length ASCII hexadecimal `<hex>` suffix after the final `':'`.
bool validateStyleInventoryToken(String value, {int maxLength = 4096}) {
  if (maxLength < 2 || maxLength.isOdd) {
    throw ArgumentError.value(
      maxLength,
      'maxLength',
      'Must be a positive even integer.',
    );
  }
  if (value.isEmpty) {
    return true;
  }
  if (value.length > maxLength) {
    return false;
  }

  final lastColon = value.lastIndexOf(':');
  if (lastColon == -1) {
    return _isValidEvenAsciiHexRange(value, 0, value.length);
  }
  if (lastColon <= 0) {
    return false;
  }
  for (var i = 0; i < lastColon; i++) {
    final cu = value.codeUnitAt(i);
    if (cu < 0x21 || cu > 0x7E) {
      return false;
    }
  }
  return _isValidEvenAsciiHexRange(value, lastColon + 1, value.length);
}

bool _isValidEvenAsciiHexRange(String value, int start, int end) {
  if ((end - start).isOdd) {
    return false;
  }
  for (var i = start; i < end; i++) {
    final cu = value.codeUnitAt(i);
    final isDigit = cu >= 0x30 && cu <= 0x39;
    final isUpperHex = cu >= 0x41 && cu <= 0x46;
    final isLowerHex = cu >= 0x61 && cu <= 0x66;
    if (!isDigit && !isUpperHex && !isLowerHex) {
      return false;
    }
  }
  return true;
}

bool _containsForbiddenPathChar(String value) {
  for (var i = 0; i < value.length; i++) {
    switch (value.codeUnitAt(i)) {
      case 0x00: // NUL
      case 0x0A: // LF
      case 0x0D: // CR
      case 0x23: // #
      case 0x3F: // ?
      case 0x5C: // \
        return true;
    }
  }
  return false;
}
