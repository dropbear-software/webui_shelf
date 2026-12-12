import 'package:shelf/shelf.dart';

/// Canonical `Content-Type` header value for UTF-8 HTML documents.
const String webuiHtmlContentType = 'text/html; charset=utf-8';

/// Canonical `Content-Type` header value for WebUI partial and template JSON.
const String webuiJsonContentType = 'application/json';

/// Canonical `Cache-Control` header value for content-addressed WebUI assets.
const String webuiImmutableCacheControl = 'public, max-age=31536000, immutable';

/// Canonical `Cache-Control` header value for mutable static assets requiring
/// `ETag` or `Last-Modified` revalidation.
const String webuiRevalidateCacheControl = 'no-cache';

/// Canonical `Cache-Control` header value disabling storage of dynamic SSR,
/// partial JSON, `/_webui/templates`, and progressive streaming responses.
const String webuiNoStoreCacheControl = 'no-store';

/// HTTP request header carrying the client's known component template hex
/// bitmask (`X-WebUI-Inventory`).
const String webuiInventoryHeader = 'X-WebUI-Inventory';

/// HTTP request header sent by `@microsoft/webui-delivery` carrying the
/// client's known component style bitmask (`X-WebUI-Style-Inventory`).
const String webuiStyleInventoryHeader = 'X-WebUI-Style-Inventory';

/// HTTP request header sent by `@microsoft/webui-delivery` carrying the
/// client's build identifier (`X-WebUI-Build`).
const String webuiBuildHeader = 'X-WebUI-Build';

/// Request headers sent by `@microsoft/webui-delivery` on partial and template
/// `fetch()` calls, suitable for CORS `Access-Control-Allow-Headers` allowlists.
const List<String> webuiDeliveryRequestHeaders = <String>[
  webuiInventoryHeader,
  webuiStyleInventoryHeader,
  webuiBuildHeader,
];

/// Maximum permitted character length for a single custom-element tag name in
/// `GET /_webui/templates?t=...`.
const int maxTemplateTagLength = 128;

/// Maximum permitted raw query-string length on `GET /_webui/templates`.
const int maxTemplatesQueryLength = 8192;

final RegExp _customElementTagPattern = RegExp(
  r'^[a-z][a-z0-9._-]*-[a-z0-9._-]*$',
);

const Set<String> _reservedHtmlHyphenatedTags = <String>{
  'annotation-xml',
  'color-profile',
  'font-face',
  'font-face-src',
  'font-face-uri',
  'font-face-format',
  'font-face-name',
  'missing-glyph',
};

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

/// Validates an untrusted `X-WebUI-Inventory` or `?inv=` hex bitmask string.
///
/// Returns `true` when [value] is empty or consists of an even number of ASCII
/// hexadecimal characters (`<= maxLength`).
bool validateInventoryHex(String value, {int maxLength = 4096}) {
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
  if (value.length > maxLength || value.length.isOdd) {
    return false;
  }
  for (var i = 0; i < value.length; i++) {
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

/// Parses, validates, and deduplicates comma-separated custom-element tag names
/// from `?t=` query parameters.
///
/// Enforces [maxTags] on raw comma-separated segments during scanning before
/// regular-expression evaluation. Returns `null` when [rawValues] is empty or
/// any segment is empty, exceeds [maxTemplateTagLength], fails custom-element
/// ASCII syntax, or matches a reserved HTML hyphenated element name.
List<String>? parseAndValidateTemplateTags(
  List<String> rawValues, {
  int maxTags = 64,
}) {
  if (maxTags < 1) {
    throw ArgumentError.value(maxTags, 'maxTags', 'Must be at least 1.');
  }
  if (rawValues.isEmpty) {
    return null;
  }

  var rawSegmentCount = 0;
  final seen = <String>{};
  final tags = <String>[];

  for (final raw in rawValues) {
    if (raw.isEmpty) {
      return null;
    }
    var start = 0;
    while (true) {
      final commaIndex = raw.indexOf(',', start);
      final end = commaIndex == -1 ? raw.length : commaIndex;
      rawSegmentCount++;
      if (rawSegmentCount > maxTags) {
        return null;
      }
      final segmentLen = end - start;
      if (segmentLen <= 0 || segmentLen > maxTemplateTagLength) {
        return null;
      }
      final segment = raw.substring(start, end);
      if (!_customElementTagPattern.hasMatch(segment) ||
          _reservedHtmlHyphenatedTags.contains(segment)) {
        return null;
      }
      if (seen.add(segment)) {
        tags.add(segment);
      }
      if (commaIndex == -1) {
        break;
      }
      start = commaIndex + 1;
    }
  }

  return tags.isEmpty ? null : tags;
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
