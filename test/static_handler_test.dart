import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/src/io/static_handler.dart'
    show isAllowedWebUIStaticSegments;
import 'package:webui_shelf/webui_shelf.dart';

/// Minimal [Request] fake delivering a malformed percent-encoded `request.url`
/// to exercise `createWebUIStaticHandler`'s `try / on FormatException` guard.
final class _MalformedStaticUrlRequest implements Request {
  _MalformedStaticUrlRequest(this.url);

  @override
  final Uri url;

  @override
  String get method => 'GET';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('createWebUIStaticHandler', () {
    late Directory tempRoot;
    late Directory distDir;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('webui_shelf_static_');
      distDir = Directory(p.join(tempRoot.path, 'dist'))..createSync();
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    void writeDistFile(String relativePosixPath, List<int> bytes) {
      final target = File(
        p.joinAll(<String>[distDir.path, ...relativePosixPath.split('/')]),
      );
      target.parent.createSync(recursive: true);
      target.writeAsBytesSync(bytes);
    }

    test('validates startup directory existence, pubspec.yaml guard, and symlinked parent mounts', () async {
      expect(() => createWebUIStaticHandler(''), throwsArgumentError);
      expect(
        () => createWebUIStaticHandler(p.join(tempRoot.path, 'nonexistent')),
        throwsArgumentError,
      );
      expect(
        () => createWebUIStaticHandler(
          distDir.path,
          mutableCacheControl: 'bad\r\nheader',
        ),
        throwsArgumentError,
      );

      final pkgRoot = Directory(p.join(tempRoot.path, 'pkg_root'))
        ..createSync();
      File(p.join(pkgRoot.path, 'pubspec.yaml'))
          .writeAsStringSync('name: sample\n');
      expect(() => createWebUIStaticHandler(pkgRoot.path), throwsArgumentError);

      // Mounting via a symlinked parent directory (e.g. macOS /var -> /private/var) succeeds.
      writeDistFile('index.js', 'console.log(1);'.codeUnits);
      final symlinkParent = Link(p.join(tempRoot.path, 'linked_parent'))
        ..createSync(tempRoot.path);
      final handlerViaLinkedParent = createWebUIStaticHandler(
        p.join(symlinkParent.path, 'dist'),
      );
      final res = await handlerViaLinkedParent(
        Request('GET', Uri.parse('http://localhost/index.js')),
      );
      expect(res.statusCode, equals(200));
      expect(await res.readAsString(), equals('console.log(1);'));
    });

    test('blocks server artifacts, percent-encoding tricks, dotfiles, and inner symlinks with 404 and zero immutable headers', () async {
      writeDistFile('protocol.bin', <int>[1, 2, 3, 4]);
      writeDistFile('sdk.json', '{}'.codeUnits);
      writeDistFile('webui.toml', '[app]\n'.codeUnits);
      writeDistFile('libwebui_ffi.so', <int>[0x7f, 0x45, 0x4c, 0x46]);
      writeDistFile('libwebui_ffi.so.3.5.1', <int>[0x7f, 0x45, 0x4c, 0x46]);
      writeDistFile('libwebui_ffi.a', <int>[1, 2]);
      writeDistFile('libwebui_ffi.dylib', <int>[1, 2]);
      writeDistFile('webui_ffi.dll', <int>[1, 2]);
      writeDistFile('webui_ffi.dll.lib', <int>[1, 2]);
      writeDistFile('webui_ffi.pdb', <int>[1, 2]);
      writeDistFile('lazy.webui.js', 'export {};'.codeUnits);
      writeDistFile('lazy.index.webui.js', 'export {};'.codeUnits);
      writeDistFile('lazy.admin-shell.webui.js', 'export {};'.codeUnits);
      writeDistFile('lazy.webui.d.ts', 'export {};'.codeUnits);
      writeDistFile(
        'protocol.ssr.mjs',
        'export function render() {}'.codeUnits,
      );
      writeDistFile('index.ssr.mjs', 'export function render() {}'.codeUnits);
      writeDistFile(
        'protocol.ssr.d.mts',
        'export declare function render(): string;'.codeUnits,
      );
      writeDistFile('types.d.ts', 'export type T = 1;'.codeUnits);
      writeDistFile('types.d.cts', 'export type T = 1;'.codeUnits);
      writeDistFile('projection.json', '{}'.codeUnits);
      writeDistFile('webui-projection.json', '{}'.codeUnits);
      writeDistFile('.env', 'SECRET=1'.codeUnits);
      writeDistFile('.webui/sdk/sdk.json', '{}'.codeUnits);
      writeDistFile('sub/.git/config', '[core]'.codeUnits);
      writeDistFile('index.js', 'export const ok = 1;'.codeUnits);
      writeDistFile('index.js.map', '{"version":3}'.codeUnits);
      writeDistFile(
        'components/metric-card.0123456789abcdef.webui.js',
        'export {};'.codeUnits,
      );

      // Inner file symlink & inner directory symlink inside dist/.
      final outsideSecret = File(p.join(tempRoot.path, 'outside.js'))
        ..writeAsStringSync('secret');
      Link(p.join(distDir.path, 'linked-file.js'))
          .createSync(outsideSecret.path);
      final realSubDir = Directory(p.join(tempRoot.path, 'outside_dir'))
        ..createSync();
      File(p.join(realSubDir.path, 'app.js')).writeAsStringSync('app');
      Link(p.join(distDir.path, 'linked-dir')).createSync(realSubDir.path);

      final handler = createWebUIStaticHandler(distDir.path);

      final blockedPaths = <String>[
        '/protocol.bin',
        '/PROTOCOL.BIN',
        '/%70rotocol.bin',
        '/protocol%2ebin',
        '/components%2f..%2fprotocol.bin',
        '/sub%2f.git/config',
        '/protocol.bin.',
        '/protocol.bin%20',
        '/sdk.json',
        '/webui.toml',
        '/WEBUI.TOML',
        '/%77ebui.toml',
        '/webui%2etoml',
        '/libwebui_ffi.so',
        '/libwebui_ffi.so.3.5.1',
        '/libwebui_ffi.a',
        '/libwebui_ffi.dylib',
        '/webui_ffi.dll',
        '/webui_ffi.dll.lib',
        '/webui_ffi.pdb',
        '/lazy.webui.js',
        '/lazy.index.webui.js',
        '/LAZY.INDEX.WEBUI.JS',
        '/%6cazy.index.webui.js',
        '/lazy.admin-shell.webui.js',
        '/lazy.webui.d.ts',
        '/protocol.ssr.mjs',
        '/PROTOCOL.SSR.MJS',
        '/protocol%2essr.mjs',
        '/index.ssr.mjs',
        '/protocol.ssr.d.mts',
        '/PROTOCOL.SSR.D.MTS',
        '/protocol.ssr.%64.mts',
        '/types.d.ts',
        '/types.d.cts',
        '/TYPES.D.CTS',
        '/types.%64.cts',
        '/projection.json',
        '/webui-projection.json',
        '/.env',
        '/%2eenv',
        '/.webui/sdk/sdk.json',
        '/sub/.git/config',
        '/linked-file.js',
        '/linked-dir/app.js',
        '/index.js.map',
        '/c%3a/index.js',
        '/index.js%00',
        '/components',
        '/${'a/' * 33}index.js',
        '/${'a' * 1025}.js',
      ];

      for (final rawPath in blockedPaths) {
        final res = await handler(
          Request('GET', Uri.parse('http://localhost$rawPath')),
        );
        expect(
          res.statusCode,
          equals(404),
          reason: 'Expected 404 Not Found for $rawPath',
        );
        expect(
          res.headers['Cache-Control'],
          isNot(contains('immutable')),
          reason: '404 response for $rawPath must not carry immutable caching',
        );
      }

      // Malformed UTF-8 percent-encoded URL (%FF) returns 404, not 500.
      final malformedRes = await handler(
        _MalformedStaticUrlRequest(Uri.parse('http://localhost/%FF')),
      );
      expect(malformedRes.statusCode, equals(404));

      // Opting into serveSourceMaps: true serves .map with no-cache.
      final devHandler = createWebUIStaticHandler(
        distDir.path,
        serveSourceMaps: true,
      );
      final mapRes = await devHandler(
        Request('GET', Uri.parse('http://localhost/index.js.map')),
      );
      expect(mapRes.statusCode, equals(200));
      expect(
        mapRes.headers['Cache-Control'],
        equals(webuiRevalidateCacheControl),
      );
      expect(mapRes.headers['X-Content-Type-Options'], equals('nosniff'));
    });

    test('supports allowWellKnown: true strictly for leading .well-known without exposing dotfiles', () async {
      writeDistFile(
        '.well-known/security.txt',
        'Contact: sec@example.com'.codeUnits,
      );
      writeDistFile('.well-known/.hidden', 'secret'.codeUnits);
      writeDistFile('.well-known/protocol.bin', <int>[1, 2]);
      writeDistFile('.git/config', '[core]'.codeUnits);

      final defaultHandler = createWebUIStaticHandler(distDir.path);
      final blockedDefault = await defaultHandler(
        Request('GET', Uri.parse('http://localhost/.well-known/security.txt')),
      );
      expect(blockedDefault.statusCode, equals(404));

      final wellKnownHandler = createWebUIStaticHandler(
        distDir.path,
        allowWellKnown: true,
      );
      final allowedRes = await wellKnownHandler(
        Request('GET', Uri.parse('http://localhost/.well-known/security.txt')),
      );
      expect(allowedRes.statusCode, equals(200));
      expect(
        allowedRes.headers['Cache-Control'],
        equals(webuiRevalidateCacheControl),
      );
      expect(allowedRes.headers['X-Content-Type-Options'], equals('nosniff'));

      final nestedDotRes = await wellKnownHandler(
        Request('GET', Uri.parse('http://localhost/.well-known/.hidden')),
      );
      expect(nestedDotRes.statusCode, equals(404));

      final nestedArtifactRes = await wellKnownHandler(
        Request('GET', Uri.parse('http://localhost/.well-known/protocol.bin')),
      );
      expect(nestedArtifactRes.statusCode, equals(404));

      final gitRes = await wellKnownHandler(
        Request('GET', Uri.parse('http://localhost/.git/config')),
      );
      expect(gitRes.statusCode, equals(404));
    });

    test('applies immutable vs no-cache headers, ETag/304, MIME overrides, and Cascade fallthrough', () async {
      writeDistFile(
        '_webui/packs/app.0123456789abcdef.json',
        '{"templates":{}}'.codeUnits,
      );
      writeDistFile(
        '_webui/packs/shared.0123456789abcdef.json',
        '{"templates":{}}'.codeUnits,
      );
      writeDistFile(
        'components/metric-card.0123456789abcdef.webui.js',
        'export class MetricCard {}'.codeUnits,
      );
      writeDistFile(
        'components/lazy-card.0123456789abcdef.webui.js',
        'export class LazyCard {}'.codeUnits,
      );
      writeDistFile(
        'styles.1234abcd.webui.css',
        ':host { display: block; }'.codeUnits,
      );
      writeDistFile('vendor/runtime.js', 'export const v = 1;'.codeUnits);
      writeDistFile(
        'metric-card.webui.js',
        "import './components/metric-card.0123456789abcdef.webui.js';"
            .codeUnits,
      );
      writeDistFile(
        'lazy-card.webui.js',
        "import './components/lazy-card.0123456789abcdef.webui.js';".codeUnits,
      );
      writeDistFile('index.js', 'console.log("app");'.codeUnits);
      writeDistFile('module.mjs', 'export default 42;'.codeUnits);
      writeDistFile(
        'routes/home.client.mjs',
        'export function registerRoute() {}'.codeUnits,
      );
      writeDistFile('shards.json', '{"shards":[]}'.codeUnits);
      writeDistFile('shell.0123456789abcdef.bin', <int>[
        0x57,
        0x55,
        0x50,
        0x32,
      ]);
      writeDistFile('shard.0123456789abcdef.bin', <int>[
        0x57,
        0x55,
        0x50,
        0x32,
      ]);
      writeDistFile('engine.wasm', <int>[0x00, 0x61, 0x73, 0x6D]);

      final staticHandler = createWebUIStaticHandler(
        distDir.path,
        immutableAssets: const <String>{'./vendor/runtime.js'},
      );

      // Immutable assets.
      for (final immutableUrl in <String>[
        '/_webui/packs/app.0123456789abcdef.json',
        '/_webui/packs/shared.0123456789abcdef.json',
        '/components/metric-card.0123456789abcdef.webui.js',
        '/components/lazy-card.0123456789abcdef.webui.js',
        '/styles.1234abcd.webui.css',
        '/vendor/runtime.js',
      ]) {
        final res = await staticHandler(
          Request('GET', Uri.parse('http://localhost$immutableUrl')),
        );
        expect(res.statusCode, equals(200), reason: immutableUrl);
        expect(
          res.headers['Cache-Control'],
          equals(webuiImmutableCacheControl),
          reason: immutableUrl,
        );
        expect(res.headers['X-Content-Type-Options'], equals('nosniff'));
      }

      // Mutable entrypoints + conditional ETag -> 304 Not Modified.
      for (final mutableUrl in <String>[
        '/metric-card.webui.js',
        '/lazy-card.webui.js',
        '/index.js',
      ]) {
        final res = await staticHandler(
          Request('GET', Uri.parse('http://localhost$mutableUrl')),
        );
        expect(res.statusCode, equals(200));
        expect(
          res.headers['Cache-Control'],
          equals(webuiRevalidateCacheControl),
        );
        expect(res.headers['X-Content-Type-Options'], equals('nosniff'));
        expect(
          res.headers['Content-Type'],
          equals('text/javascript; charset=utf-8'),
        );
        final etag = res.headers['ETag'];
        expect(etag, isNotNull);

        final res304 = await staticHandler(
          Request(
            'GET',
            Uri.parse('http://localhost$mutableUrl'),
            headers: <String, String>{'If-None-Match': etag!},
          ),
        );
        expect(res304.statusCode, equals(304));
        expect(
          res304.headers['Cache-Control'],
          equals(webuiRevalidateCacheControl),
        );
        expect(res304.headers['X-Content-Type-Options'], equals('nosniff'));
      }

      // MIME overrides for .mjs (including legitimate .client.mjs chunks),
      // opt-in Service Worker WASM shard artifacts, and .wasm.
      final mjsRes = await staticHandler(
        Request('GET', Uri.parse('http://localhost/module.mjs')),
      );
      expect(mjsRes.statusCode, equals(200));
      expect(
        mjsRes.headers['Content-Type'],
        equals('text/javascript; charset=utf-8'),
      );

      final clientMjsRes = await staticHandler(
        Request('GET', Uri.parse('http://localhost/routes/home.client.mjs')),
      );
      expect(clientMjsRes.statusCode, equals(200));
      expect(
        clientMjsRes.headers['Content-Type'],
        equals('text/javascript; charset=utf-8'),
      );
      expect(
        clientMjsRes.headers['Cache-Control'],
        equals(webuiRevalidateCacheControl),
      );
      expect(clientMjsRes.headers['X-Content-Type-Options'], equals('nosniff'));

      for (final shardUrl in <String>[
        '/shards.json',
        '/shell.0123456789abcdef.bin',
        '/shard.0123456789abcdef.bin',
      ]) {
        final shardRes = await staticHandler(
          Request('GET', Uri.parse('http://localhost$shardUrl')),
        );
        expect(shardRes.statusCode, equals(200), reason: shardUrl);
        expect(
          shardRes.headers['Cache-Control'],
          equals(webuiRevalidateCacheControl),
          reason: shardUrl,
        );
        expect(shardRes.headers['X-Content-Type-Options'], equals('nosniff'));
      }

      final wasmRes = await staticHandler(
        Request('GET', Uri.parse('http://localhost/engine.wasm')),
      );
      expect(wasmRes.statusCode, equals(200));
      expect(wasmRes.headers['Content-Type'], equals('application/wasm'));

      // Range request (206 Partial Content) receives Cache-Control and nosniff.
      final rangeRes = await staticHandler(
        Request(
          'GET',
          Uri.parse('http://localhost/index.js'),
          headers: const <String, String>{'Range': 'bytes=0-6'},
        ),
      );
      expect(rangeRes.statusCode, equals(206));
      expect(
        rangeRes.headers['Cache-Control'],
        equals(webuiRevalidateCacheControl),
      );
      expect(rangeRes.headers['X-Content-Type-Options'], equals('nosniff'));

      // Direct unit checks on isAllowedWebUIStaticSegments branches.
      for (final badSegs in <List<String>>[
        const <String>[],
        const <String>[''],
        const <String>['.'],
        const <String>['..'],
        const <String>['a/b'],
        const <String>[r'a\b'],
        const <String>['a:b'],
        const <String>['a\x00b'],
      ]) {
        expect(
          isAllowedWebUIStaticSegments(
            badSegs,
            serveSourceMaps: true,
            allowWellKnown: true,
          ),
          isFalse,
        );
      }

      // Cascade(statusCodes: [404]) fallthrough on GET /, unmatched files, and POST.
      final cascaded = Cascade(statusCodes: const <int>[404])
          .add(staticHandler)
          .add((req) => Response.ok('fallback:${req.method}:${req.url.path}'))
          .handler;

      final rootFallthrough = await cascaded(
        Request('GET', Uri.parse('http://localhost/')),
      );
      expect(await rootFallthrough.readAsString(), equals('fallback:GET:'));

      final missingFallthrough = await cascaded(
        Request('GET', Uri.parse('http://localhost/missing.png')),
      );
      expect(
        await missingFallthrough.readAsString(),
        equals('fallback:GET:missing.png'),
      );

      final postFallthrough = await cascaded(
        Request('POST', Uri.parse('http://localhost/index.js')),
      );
      expect(
        await postFallthrough.readAsString(),
        equals('fallback:POST:index.js'),
      );
    });
  });
}
