import 'dart:io';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_static/shelf_static.dart' as shelf_static;

import '../asset_policy.dart';
import '../headers.dart';

const int _maxRawStaticUrlLength = 1024;
const int _maxStaticSegmentDepth = 32;

const Set<String> _blockedExactLowerFileNames = <String>{
  'protocol.bin',
  'sdk.json',
  'webui.toml',
  'lazy.webui.js',
  'projection.json',
  'webui-projection.json',
};

final RegExp _versionedSharedObjectPattern = RegExp(r'\.so(\..+)?$');

/// Creates a hardened Shelf [Handler] serving public browser assets from
/// [publicRoot] via `package:shelf_static`.
///
/// Enforces defense-in-depth containment against accidental server-artifact
/// exposure:
/// - Canonicalizes [publicRoot] at startup and throws an [ArgumentError] if the
///   directory does not exist or contains `pubspec.yaml`.
/// - Returns `404 Not Found` (preserving `shelf.Cascade` fallthrough) on
///   non-`GET`/`HEAD` verbs, malformed percent-encoding, inner symlinks,
///   Windows NTFS 8.3 short-name aliases, dotfiles (unless [allowWellKnown] is
///   `true` for leading `.well-known`), `protocol.bin`, `sdk.json`,
///   `webui.toml`, native libraries, `lazy.webui.js`, `lazy.*.webui.js`,
///   `*.ssr.mjs`, `*.d.ts`, `*.d.mts`, `*.d.cts`, and `*.map` (unless
///   [serveSourceMaps] is `true`), while keeping browser chunks
///   (`*.client.mjs`) and opt-in Service Worker WASM shards (`shards.json`,
///   `shell.*.bin`, `shard.*.bin`) servable.
/// - Attaches `X-Content-Type-Options: nosniff` and either
///   [webuiImmutableCacheControl] (for content-addressed WebUI packs, component
///   chunks, hashed stylesheets, and [immutableAssets]) or
///   [mutableCacheControl] strictly on `200`, `206`, and `304` responses.
Handler createWebUIStaticHandler(
  String publicRoot, {
  bool serveSourceMaps = false,
  bool allowWellKnown = false,
  Set<String> immutableAssets = const <String>{},
  String mutableCacheControl = webuiRevalidateCacheControl,
}) {
  if (publicRoot.trim().isEmpty) {
    throw ArgumentError.value(
      publicRoot,
      'publicRoot',
      'Static root path must not be empty.',
    );
  }
  if (mutableCacheControl.trim().isEmpty ||
      mutableCacheControl.contains('\r') ||
      mutableCacheControl.contains('\n') ||
      mutableCacheControl.contains('\x00')) {
    throw ArgumentError.value(
      mutableCacheControl,
      'mutableCacheControl',
      'Must be a non-empty single-line header value.',
    );
  }

  final rootDir = Directory(publicRoot);
  if (!rootDir.existsSync()) {
    throw ArgumentError.value(
      publicRoot,
      'publicRoot',
      'Static root directory does not exist.',
    );
  }

  final String canonicalRoot;
  try {
    canonicalRoot = p.normalize(rootDir.resolveSymbolicLinksSync());
  } on FileSystemException catch (error) {
    throw ArgumentError.value(
      publicRoot,
      'publicRoot',
      'Failed to canonicalize static root directory: ${error.message}',
    );
  }

  if (File(p.join(canonicalRoot, 'pubspec.yaml')).existsSync()) {
    throw ArgumentError.value(
      publicRoot,
      'publicRoot',
      'Refusing to serve a Dart package root containing pubspec.yaml.',
    );
  }

  final normalizedImmutable = normalizeImmutableAssetSet(immutableAssets);
  final mimeResolver = MimeTypeResolver()
    ..addExtension('js', 'text/javascript; charset=utf-8')
    ..addExtension('mjs', 'text/javascript; charset=utf-8')
    ..addExtension('wasm', 'application/wasm');

  final innerHandler = shelf_static.createStaticHandler(
    canonicalRoot,
    serveFilesOutsidePath: false,
    contentTypeResolver: mimeResolver,
  );

  return (Request request) async {
    if (request.method != 'GET' && request.method != 'HEAD') {
      return Response.notFound('');
    }

    final List<String> decodedSegments;
    try {
      final rawUrlPath = request.url.path;
      if (rawUrlPath.isEmpty ||
          rawUrlPath.length > _maxRawStaticUrlLength ||
          rawUrlPath.contains('\x00') ||
          rawUrlPath.contains(r'\') ||
          rawUrlPath.contains(':')) {
        return Response.notFound('');
      }
      decodedSegments = request.url.pathSegments;
    } on FormatException {
      return Response.notFound('');
    }

    if (!isAllowedWebUIStaticSegments(
      decodedSegments,
      serveSourceMaps: serveSourceMaps,
      allowWellKnown: allowWellKnown,
    )) {
      return Response.notFound('');
    }

    var currentPath = canonicalRoot;
    for (var i = 0; i < decodedSegments.length - 1; i++) {
      currentPath = p.join(currentPath, decodedSegments[i]);
      final dirType = await FileSystemEntity.type(
        currentPath,
        followLinks: false,
      );
      if (dirType != FileSystemEntityType.directory) {
        return Response.notFound('');
      }
    }

    final leafCandidate = p.join(currentPath, decodedSegments.last);
    final leafType = await FileSystemEntity.type(
      leafCandidate,
      followLinks: false,
    );
    if (leafType != FileSystemEntityType.file) {
      return Response.notFound('');
    }

    final String canonicalLeaf;
    try {
      canonicalLeaf = p.normalize(
        await File(leafCandidate).resolveSymbolicLinks(),
      );
    } on FileSystemException {
      return Response.notFound('');
    }

    if (!p.isWithin(canonicalRoot, canonicalLeaf)) {
      return Response.notFound('');
    }

    final canonicalRelative = p.relative(canonicalLeaf, from: canonicalRoot);
    final canonicalSegments = p.split(canonicalRelative);
    if (!isAllowedWebUIStaticSegments(
      canonicalSegments,
      serveSourceMaps: serveSourceMaps,
      allowWellKnown: allowWellKnown,
    )) {
      return Response.notFound('');
    }

    final response = await innerHandler(request);
    final status = response.statusCode;
    if (status != 200 && status != 206 && status != 304) {
      return response;
    }

    final normalizedLookupPath = p.posix.joinAll(canonicalSegments);
    final isImmutable = isPreNormalizedImmutableWebUIAsset(
      normalizedLookupPath,
      preNormalizedImmutableAssets: normalizedImmutable,
    );

    return response.change(
      headers: <String, String>{
        'Cache-Control': isImmutable
            ? webuiImmutableCacheControl
            : mutableCacheControl,
        'X-Content-Type-Options': 'nosniff',
      },
    );
  };
}

/// Validates percent-decoded or canonical relative path [segments] against
/// WebUI's static artifact denylist and dot-segment containment rules.
bool isAllowedWebUIStaticSegments(
  List<String> segments, {
  required bool serveSourceMaps,
  required bool allowWellKnown,
}) {
  if (segments.isEmpty || segments.length > _maxStaticSegmentDepth) {
    return false;
  }

  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    if (segment.isEmpty || segment == '.' || segment == '..') {
      return false;
    }
    if (segment.contains('/') ||
        segment.contains(r'\') ||
        segment.contains(':') ||
        segment.contains('\x00')) {
      return false;
    }
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      return false;
    }
    if (segment.startsWith('.')) {
      final isAllowedWellKnownRoot =
          allowWellKnown && i == 0 && segment == '.well-known';
      if (!isAllowedWellKnownRoot) {
        return false;
      }
    }

    final lower = segment.toLowerCase();
    if (_blockedExactLowerFileNames.contains(lower)) {
      return false;
    }
    if ((lower.startsWith('lazy.') && lower.endsWith('.webui.js')) ||
        lower.endsWith('.ssr.mjs') ||
        lower.endsWith('.d.ts') ||
        lower.endsWith('.d.mts') ||
        lower.endsWith('.d.cts') ||
        lower.endsWith('.a') ||
        lower.endsWith('.dylib') ||
        lower.endsWith('.dll') ||
        lower.endsWith('.lib') ||
        lower.endsWith('.pdb') ||
        _versionedSharedObjectPattern.hasMatch(lower)) {
      return false;
    }
    if (!serveSourceMaps && lower.endsWith('.map')) {
      return false;
    }
  }

  return true;
}
