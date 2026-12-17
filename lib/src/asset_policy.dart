/// Pure-Dart WebUI static asset cache-policy classifiers.
library;

final RegExp _packFileNamePattern = RegExp(r'^[^/.][^/]*\.[0-9a-f]{16}\.json$');
final RegExp _componentChunkFileNamePattern = RegExp(
  r'^[^/.][^/]*\.[0-9a-f]{16}\.webui\.js$',
);
final RegExp _hashedCssFileNamePattern = RegExp(
  r'^[^/.][^/]*\.[0-9a-f]{8}\.webui\.css$',
);

/// Returns `true` when [assetPath] identifies a content-addressed WebUI build
/// artifact or matches an entry in [immutableAssets], making it safe to serve
/// with `Cache-Control: public, max-age=31536000, immutable`.
///
/// Mirrors `isImmutableAssetPath` in upstream `@microsoft/webui`
/// (`packages/webui/src/http.ts`):
/// 1. Normalized membership in [immutableAssets].
/// 2. Lazy template packs: `.../_webui/packs/<owner>.<16-lower-hex>.json`
///    (including `v3.6.0` deduplicated `_webui/packs/shared.<16-lower-hex>.json`
///    packs).
/// 3. Hashed component chunks: `.../components/<stem>.<16-lower-hex>.webui.js`.
/// 4. Hashed WebUI stylesheets: `<name>.<8-lower-hex>.webui.css`.
bool isImmutableWebUIAsset(
  String assetPath, {
  Set<String> immutableAssets = const <String>{},
}) {
  final normalized = normalizeWebUIAssetLookupPath(assetPath);
  if (normalized == null) {
    return false;
  }
  if (immutableAssets.isNotEmpty) {
    for (final entry in immutableAssets) {
      final normalizedEntry = normalizeWebUIAssetLookupPath(entry);
      if (normalizedEntry != null && normalizedEntry == normalized) {
        return true;
      }
    }
  }
  return isBuiltInImmutableNormalizedAsset(normalized);
}

/// Pre-normalizes caller-supplied `immutableAssets` entries once at handler
/// startup, discarding malformed entries.
Set<String> normalizeImmutableAssetSet(Iterable<String> rawEntries) {
  if (rawEntries.isEmpty) {
    return const <String>{};
  }
  final normalized = <String>{};
  for (final entry in rawEntries) {
    final clean = normalizeWebUIAssetLookupPath(entry);
    if (clean != null) {
      normalized.add(clean);
    }
  }
  return Set<String>.unmodifiable(normalized);
}

/// Checks whether an already-normalized relative POSIX [normalizedPath] matches
/// [preNormalizedImmutableAssets] or a built-in content-addressed WebUI pattern.
bool isPreNormalizedImmutableWebUIAsset(
  String normalizedPath, {
  Set<String> preNormalizedImmutableAssets = const <String>{},
}) =>
    preNormalizedImmutableAssets.contains(normalizedPath) ||
    isBuiltInImmutableNormalizedAsset(normalizedPath);

/// Normalizes [rawPath] to a clean relative forward-slash path, returning
/// `null` if empty or containing NUL bytes, empty `//` segments, `.`, or `..`.
String? normalizeWebUIAssetLookupPath(String rawPath) {
  if (rawPath.isEmpty || rawPath.contains('\x00')) {
    return null;
  }

  var end = rawPath.length;
  for (var i = 0; i < rawPath.length; i++) {
    final cu = rawPath.codeUnitAt(i);
    if (cu == 0x3F || cu == 0x23) {
      end = i;
      break;
    }
  }
  if (end == 0) {
    return null;
  }

  final sliced = end == rawPath.length ? rawPath : rawPath.substring(0, end);
  var normalized = sliced.contains(r'\')
      ? sliced.replaceAll(r'\', '/')
      : sliced;

  if (normalized.startsWith('//')) {
    return null;
  }
  if (normalized.startsWith('/')) {
    normalized = normalized.substring(1);
  }
  while (normalized.startsWith('./')) {
    normalized = normalized.substring(2);
  }
  if (normalized.isEmpty || normalized.startsWith('/')) {
    return null;
  }

  final segments = normalized.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      return null;
    }
  }
  return normalized;
}

/// Checks whether a clean relative POSIX [normalizedPath] matches one of
/// WebUI's three built-in content-addressed filename conventions.
bool isBuiltInImmutableNormalizedAsset(String normalizedPath) {
  final segments = normalizedPath.split('/');
  final fileName = segments.last;
  if (fileName.isEmpty) {
    return false;
  }

  if (fileName.endsWith('.json')) {
    return segments.length >= 3 &&
        segments[segments.length - 3] == '_webui' &&
        segments[segments.length - 2] == 'packs' &&
        _packFileNamePattern.hasMatch(fileName);
  }

  if (fileName.endsWith('.webui.js')) {
    return segments.length >= 2 &&
        segments[segments.length - 2] == 'components' &&
        _componentChunkFileNamePattern.hasMatch(fileName);
  }

  if (fileName.endsWith('.webui.css')) {
    return _hashedCssFileNamePattern.hasMatch(fileName);
  }

  return false;
}
