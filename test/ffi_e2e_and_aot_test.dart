import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';
import 'package:webui_shelf/webui_shelf.dart';

import '../example/main.dart' show buildExampleHandler;

void main() {
  late String protocolPath;
  String? compiledPublicDir;
  Directory? compiledTempDir;

  setUpAll(() async {
    final resolved = await _resolveOrCompileTestAssets();
    protocolPath = resolved.protocolPath;
    compiledPublicDir = resolved.publicDir;
    compiledTempDir = resolved.ownedTempDir;
  });

  tearDownAll(() {
    final temp = compiledTempDir;
    if (temp != null && temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  group('Real libwebui_ffi shelf_io end-to-end integration', () {
    late Directory publicTempDir;
    late WebUIRenderer renderer;
    late HttpServer server;
    late Uri baseUri;
    late http.Client client;

    setUp(() async {
      publicTempDir = Directory.systemTemp.createTempSync(
        'webui_shelf_ffi_e2e_dist_',
      );
      if (compiledPublicDir != null) {
        _copyDirectoryRecursiveSync(
          Directory(compiledPublicDir!),
          publicTempDir,
        );
      }
      File(protocolPath).copySync(p.join(publicTempDir.path, 'protocol.bin'));
      File(p.join(publicTempDir.path, 'webui.toml'))
          .writeAsStringSync('[app]\n');
      File(p.join(publicTempDir.path, 'app.js'))
          .writeAsStringSync('export const booted = true;\n');

      renderer = WebUIRenderer.fromFileSync(protocolPath);
      final delivery = WebUIDelivery(renderer);
      final handler = buildExampleHandler(
        delivery: delivery,
        publicDir: publicTempDir.path,
        enableLogging: false,
      );

      server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
      baseUri = Uri.parse('http://127.0.0.1:${server.port}');
      client = http.Client();
    });

    tearDown(() async {
      client.close();
      await server.close(force: true);
      renderer.close();
      if (publicTempDir.existsSync()) {
        publicTempDir.deleteSync(recursive: true);
      }
    });

    test('1. GET / stamps synchronized CSP3 nonces across HTML, style, and module script; HEAD / preserves Content-Length', () async {
      final getRes = await client.get(
        baseUri.replace(path: '/'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(getRes.statusCode, equals(200));
      expect(getRes.headers['content-type'], equals(webuiHtmlContentType));
      expect(getRes.headers['cache-control'], equals(webuiNoStoreCacheControl));
      expect(getRes.headers['x-content-type-options'], equals('nosniff'));
      expect(getRes.headers['vary'], equals('Accept, X-WebUI-Style-Inventory'));

      final csp = getRes.headers['content-security-policy']!;
      final nonceMatch = RegExp(r"'nonce-([A-Za-z0-9_-]{22})'").firstMatch(csp);
      expect(nonceMatch, isNotNull, reason: 'CSP header: $csp');
      final nonce = nonceMatch!.group(1)!;

      expect(csp, contains("script-src 'self' 'nonce-$nonce'"));
      expect(csp, contains("style-src-elem 'self' 'nonce-$nonce'"));
      expect(csp, contains("style-src-attr 'unsafe-inline'"));

      final html = getRes.body;
      expect(html, isNot(contains('{{')));
      expect(html, contains('Microsoft WebUI on Dart Shelf'));
      expect(html, contains('36 µs Native SSR'));
      expect(html, contains('<link rel="stylesheet" href="/transitions.css">'));
      expect(html, contains('<meta name="webui-nonce" content="$nonce">'));
      final styleTags = RegExp(r'<style\b[^>]*>').allMatches(html).toList();
      expect(styleTags, isNotEmpty);
      for (final match in styleTags) {
        expect(match.group(0), contains('nonce="$nonce"'));
      }
      expect(html, isNot(contains('/streaming.js')));
      expect(
        html,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/index\\.js"[^>]*nonce="$nonce"',
          ),
        ),
      );

      final headRes = await client.head(
        baseUri.replace(path: '/'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(headRes.statusCode, equals(200));
      expect(
        headRes.headers['content-length'],
        equals(getRes.headers['content-length']),
      );
      expect(headRes.bodyBytes, isEmpty);
    });

    test('2. GET /users/42 negotiates WebUI v3.7.0 PartialResponse JSON and deduplicates componentStyles via X-WebUI-Style-Inventory', () async {
      final firstRes = await client.get(
        baseUri.replace(path: '/users/42'),
        headers: const <String, String>{
          'Accept': 'application/json',
          'X-WebUI-Style-Inventory': '00',
        },
      );
      expect(firstRes.statusCode, equals(200));
      expect(firstRes.headers['content-type'], equals(webuiJsonContentType));
      expect(
        firstRes.headers['vary'],
        equals('Accept, X-WebUI-Style-Inventory'),
      );

      final firstJson = jsonDecode(firstRes.body) as Map<String, Object?>;
      expect(firstJson.containsKey('templates'), isFalse);
      expect(firstJson.containsKey('inventory'), isFalse);
      expect(
        firstJson.keys,
        containsAll(const <String>[
          'buildId',
          'styleInventory',
          'componentStyles',
          'path',
          'chain',
          'state',
        ]),
      );
      expect(firstJson['path'], equals('/users/42'));
      expect(firstJson['chain'], isA<List<Object?>>());
      final state = firstJson['state'] as Map<String, Object?>;
      expect(state['userName'], equals('Ada Lovelace'));

      final buildId = firstJson['buildId']! as String;
      expect(buildId, isNotEmpty);
      final returnedStyleInventory = firstJson['styleInventory']! as String;
      expect(returnedStyleInventory, isNotEmpty);

      final firstComponentStyles =
          firstJson['componentStyles']! as Map<String, Object?>;
      final firstResources =
          firstComponentStyles['resources']! as Map<String, Object?>;
      expect(firstResources, isNotEmpty);

      // Warm repeat navigation with raw styleInventory hex: known component styles are omitted.
      final secondRes = await client.get(
        baseUri.replace(path: '/users/42'),
        headers: <String, String>{
          'Accept': 'application/json',
          'X-WebUI-Style-Inventory': returnedStyleInventory,
        },
      );
      expect(secondRes.statusCode, equals(200));
      final secondJson = jsonDecode(secondRes.body) as Map<String, Object?>;
      expect(secondJson.containsKey('templates'), isFalse);
      expect(secondJson.containsKey('inventory'), isFalse);
      final secondResources =
          (secondJson['componentStyles']! as Map<String, Object?>)['resources']!
              as Map<String, Object?>;
      expect(secondResources, isEmpty);

      // Warm repeat navigation with build-guarded <buildId>:<styleInventory> token.
      final guardedRes = await client.get(
        baseUri.replace(path: '/users/42'),
        headers: <String, String>{
          'Accept': 'application/json',
          'X-WebUI-Style-Inventory': '$buildId:$returnedStyleInventory',
        },
      );
      expect(guardedRes.statusCode, equals(200));
      final guardedJson = jsonDecode(guardedRes.body) as Map<String, Object?>;
      final guardedResources =
          (guardedJson['componentStyles']!
                  as Map<String, Object?>)['resources']!
              as Map<String, Object?>;
      expect(guardedResources, isEmpty);
    });

    test('3. GET /users/999 preserves domain 404 ({} on partial JSON, route SSR HTML on text/html)', () async {
      final partial404 = await client.get(
        baseUri.replace(path: '/users/999'),
        headers: const <String, String>{'Accept': 'application/json'},
      );
      expect(partial404.statusCode, equals(404));
      expect(partial404.headers['content-type'], equals(webuiJsonContentType));
      expect(
        partial404.headers['vary'],
        equals('Accept, X-WebUI-Style-Inventory'),
      );
      expect(partial404.body, equals('{}'));

      final html404 = await client.get(
        baseUri.replace(path: '/users/999'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(html404.statusCode, equals(404));
      expect(html404.headers['content-type'], equals(webuiHtmlContentType));
      // Route-specific 404 text (not overwritten by Cascade notFoundHandler's '404 Page Not Found').
      expect(html404.body, contains('Unknown User'));
      expect(html404.body, isNot(contains('404 Page Not Found')));
    });

    test('4. GET /stream and GET /stream/live stream progressive boundaries, live updates, and terminal records', () async {
      final terminalRecordPattern = RegExp(
        r'\[\s*\d+\s*,\s*4\s*,\s*0\s*,\s*\{\s*\}\s*\]',
      );

      final finalStreamRes = await client.get(
        baseUri.replace(path: '/stream'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(finalStreamRes.statusCode, equals(200));
      expect(finalStreamRes.headers['x-accel-buffering'], equals('no'));
      final finalStreamNonce = RegExp(r"'nonce-([A-Za-z0-9_-]{22})'")
          .firstMatch(finalStreamRes.headers['content-security-policy']!)!
          .group(1)!;
      expect(finalStreamRes.body, isNot(contains('{{')));
      for (final match in RegExp(
        r'<style\b[^>]*>',
      ).allMatches(finalStreamRes.body)) {
        expect(match.group(0), contains('nonce="$finalStreamNonce"'));
      }
      expect(
        finalStreamRes.body,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/streaming\\.js"[^>]*nonce="$finalStreamNonce"',
          ),
        ),
      );
      expect(
        finalStreamRes.body,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/index\\.js"[^>]*nonce="$finalStreamNonce"',
          ),
        ),
      );
      expect(finalStreamRes.body, contains('<header class="site-header">'));
      expect(finalStreamRes.body, contains('Summary Boundary Ready'));
      expect(finalStreamRes.body, contains('Final Boundary Complete'));
      expect(finalStreamRes.body, isNot(contains('<template for=')));
      expect(finalStreamRes.body, matches(terminalRecordPattern));

      final liveStreamRes = await client.get(
        baseUri.replace(path: '/stream/live'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(liveStreamRes.statusCode, equals(200));
      final liveStreamNonce = RegExp(r"'nonce-([A-Za-z0-9_-]{22})'")
          .firstMatch(liveStreamRes.headers['content-security-policy']!)!
          .group(1)!;
      expect(liveStreamRes.body, isNot(contains('{{')));
      for (final match in RegExp(
        r'<style\b[^>]*>',
      ).allMatches(liveStreamRes.body)) {
        expect(match.group(0), contains('nonce="$liveStreamNonce"'));
      }
      expect(liveStreamRes.body, contains('<header class="site-header">'));
      expect(liveStreamRes.body, contains('Connecting...'));
      expect(liveStreamRes.body, contains('Live Tick 1'));
      expect(liveStreamRes.body, contains('Live Online'));
      expect(liveStreamRes.body, contains('Live Summary Ready'));
      expect(liveStreamRes.body, isNot(contains('<template for=')));
      expect(liveStreamRes.body, matches(terminalRecordPattern));

      final headStreamRes = await client.head(
        baseUri.replace(path: '/stream'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(headStreamRes.statusCode, equals(200));
      expect(headStreamRes.headers.containsKey('content-length'), isFalse);
      expect(headStreamRes.bodyBytes, isEmpty);
    });

    test('5. GET /stream/defer streams routed Light-DOM <outlet /> <fallback> placeholders, Shadow-DOM auto-inline fallback, out-of-order <template for="wb..."> DPU patches, inlineCurrent, and concurrent live updates', () async {
      final terminalRecordPattern = RegExp(
        r'\[\s*\d+\s*,\s*4\s*,\s*0\s*,\s*\{\s*\}\s*\]',
      );
      final updateRecordPattern = RegExp(r'\[\s*\d+\s*,\s*2\s*,');

      final deferRes = await client.get(
        baseUri.replace(path: '/stream/defer'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(deferRes.statusCode, equals(200));
      expect(deferRes.headers['x-accel-buffering'], equals('no'));

      final deferNonce = RegExp(r"'nonce-([A-Za-z0-9_-]{22})'")
          .firstMatch(deferRes.headers['content-security-policy']!)!
          .group(1)!;
      final html = deferRes.body;
      expect(html, isNot(contains('{{')));
      for (final match in RegExp(r'<style\b[^>]*>').allMatches(html)) {
        expect(match.group(0), contains('nonce="$deferNonce"'));
      }

      expect(html, contains('<header class="site-header">'));
      expect(
        html,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/streaming\\.js"[^>]*nonce="$deferNonce"',
          ),
        ),
      );
      expect(
        html,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/index\\.js"[^>]*nonce="$deferNonce"',
          ),
        ),
      );

      // 1. Inline boundaries (fast-cache, shell-summary via inlineCurrent, and
      //    Shadow-DOM shadow-audit auto-downgraded from BoundaryResolution.defer)
      //    flush in order inside the routed shell.
      final fastInlinePos = html.indexOf(
        'Fast Cache Hit — Zero Template Patch Overhead',
      );
      final currentInlinePos = html.indexOf(
        'Shell Summary Ready from Retained Initial State',
      );
      final shadowInlinePos = html.indexOf(
        'Shadow-DOM Boundary Resolved Inline (!boundary.deferrable)',
      );
      expect(fastInlinePos, greaterThan(0));
      expect(currentInlinePos, greaterThan(fastInlinePos));
      expect(shadowInlinePos, greaterThan(currentInlinePos));

      // 2. Shell <fallback> skeletons flushed in declaration order (slow-report before live-cpu & live-mem).
      final slowFallbackPos = html.indexOf('Loading slow analytics report…');
      final cpuFallbackPos = html.indexOf('Connecting CPU telemetry feed…');
      final memFallbackPos = html.indexOf('Connecting memory telemetry feed…');
      expect(slowFallbackPos, greaterThan(shadowInlinePos));
      expect(cpuFallbackPos, greaterThan(slowFallbackPos));
      expect(memFallbackPos, greaterThan(cpuFallbackPos));

      // 3. Out-of-order DPU <template for="wb..."> patches arrive at body_end:
      //    live-cpu and live-mem commit BEFORE slow-report despite slow-report being declared earlier!
      expect(html, matches(RegExp(r'<template\b[^>]*\bfor="wb\d+"')));
      final cpuResolvedPos = html.indexOf('CPU: 31% (connected)');
      final memResolvedPos = html.indexOf('Memory: 396 MB (connected)');
      final slowResolvedPos = html.indexOf(
        'Quarterly Analytics Report Complete',
      );
      expect(cpuResolvedPos, greaterThan(memFallbackPos));
      expect(memResolvedPos, greaterThan(memFallbackPos));
      expect(
        slowResolvedPos,
        greaterThan(cpuResolvedPos),
        reason: 'Expected live-cpu patch to arrive before slow-report patch',
      );
      expect(
        slowResolvedPos,
        greaterThan(memResolvedPos),
        reason: 'Expected live-mem patch to arrive before slow-report patch',
      );

      // 4. Concurrent live update records ([...,2,...]) and terminal [...,4,0,{}] record.
      expect(html, matches(updateRecordPattern));
      expect(html, contains('CPU: 24% (tick 1)'));
      expect(html, contains('CPU: 19% (nominal)'));
      expect(html, contains('Memory: 412 MB (tick 1)'));
      expect(html, contains('Memory: 428 MB (steady)'));
      expect(html, matches(terminalRecordPattern));
    });

    test('6. Blocks /protocol.bin, /PROTOCOL.BIN, /%70rotocol.bin, and /webui.toml with 404 while serving public assets and esbuild split AOT route chunks', () async {
      final allowedAsset = await client.get(baseUri.replace(path: '/app.js'));
      expect(allowedAsset.statusCode, equals(200));
      expect(
        allowedAsset.headers['cache-control'],
        equals(webuiRevalidateCacheControl),
      );

      if (compiledPublicDir != null) {
        for (final bundlePath in const <String>[
          '/index.js',
          '/streaming.js',
          '/transitions.css',
        ]) {
          final bundleRes = await client.get(baseUri.replace(path: bundlePath));
          expect(bundleRes.statusCode, equals(200), reason: bundlePath);
        }
        final publicEntries = Directory(compiledPublicDir!)
            .listSync()
            .map((e) => p.basename(e.path))
            .toList(growable: false);
        final jsEntries = publicEntries
            .where((name) => name.endsWith('.js'))
            .toList(growable: false);
        // esbuild --splitting emits shared/lazy chunks plus split AOT route chunks alongside index.js & streaming.js.
        expect(
          jsEntries.length,
          greaterThanOrEqualTo(5),
          reason:
              'Expected split ESM and AOT route chunks in public/: ${publicEntries.join(', ')}',
        );
        final aotRouteChunks = jsEntries
            .where(
              (name) =>
                  name != 'index.js' &&
                  name != 'streaming.js' &&
                  !name.startsWith('chunk-'),
            )
            .toList(growable: false);
        expect(
          aotRouteChunks,
          isNotEmpty,
          reason:
              'Expected dynamically imported split AOT route chunks in public/: ${jsEntries.join(', ')}',
        );
        for (final chunkName in aotRouteChunks) {
          final chunkRes = await client.get(
            baseUri.replace(path: '/$chunkName'),
          );
          expect(chunkRes.statusCode, equals(200), reason: chunkName);
        }
      }

      for (final rawBlocked in <String>[
        '/protocol.bin',
        '/PROTOCOL.BIN',
        '/%70rotocol.bin',
        '/webui.toml',
        '/WEBUI.TOML',
      ]) {
        final rawReq = http.Request(
          'GET',
          Uri.parse('http://127.0.0.1:${server.port}$rawBlocked'),
        )..headers['Accept'] = 'application/json';
        final streamed = await client.send(rawReq);
        expect(streamed.statusCode, equals(404), reason: rawBlocked);
      }
    });

    test('7. Subprocess example/main.dart --port=0 serves 200 / and /stream/defer, blocks /protocol.bin with 404, and drains cleanly on SIGINT', () async {
      final proc = await Process.start(Platform.resolvedExecutable, <String>[
        'example/main.dart',
        '--protocol',
        protocolPath,
        '--public',
        publicTempDir.path,
        '--port=0',
        '--delay-ms=0',
      ], workingDirectory: Directory.current.path);
      addTearDown(proc.kill);

      final portCompleter = Completer<int>();
      final stdoutSub = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('LISTENING:') && !portCompleter.isCompleted) {
              portCompleter.complete(
                int.parse(line.substring('LISTENING:'.length).trim()),
              );
            }
          });
      addTearDown(stdoutSub.cancel);

      final stderrBuf = StringBuffer();
      final stderrSub = proc.stderr
          .transform(utf8.decoder)
          .listen(stderrBuf.write);
      addTearDown(stderrSub.cancel);

      final port = await portCompleter.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw StateError(
          'Timed out waiting for example/main.dart LISTENING:<port>. '
          'stderr: $stderrBuf',
        ),
      );

      final subBase = Uri.parse('http://127.0.0.1:$port');
      final okRes = await client.get(
        subBase.replace(path: '/'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(okRes.statusCode, equals(200));
      expect(okRes.body, contains('Microsoft WebUI on Dart Shelf'));

      final deferSubRes = await client.get(
        subBase.replace(path: '/stream/defer'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(deferSubRes.statusCode, equals(200));
      expect(deferSubRes.body, contains('Quarterly Analytics Report Complete'));

      final blockedRes = await client.get(
        subBase.replace(path: '/protocol.bin'),
      );
      expect(blockedRes.statusCode, equals(404));

      if (Platform.isWindows) {
        proc.kill();
      } else {
        proc.kill(ProcessSignal.sigint);
        final code = await proc.exitCode.timeout(const Duration(seconds: 10));
        expect(code, equals(0));
      }
    });
  });

  test(
    'Standalone external consumer compiles and serves via dart build cli',
    tags: const <String>['aot'],
    () async {
      final repoRoot = Directory.current.absolute.path;
      final repoSdkDir = Directory(p.join(repoRoot, '.webui', 'sdk'));
      expect(
        repoSdkDir.existsSync(),
        isTrue,
        reason: 'Expected staged .webui/sdk in repository root.',
      );

      final tempConsumer = Directory.systemTemp.createTempSync(
        'webui_shelf_aot_consumer_',
      );
      addTearDown(() {
        if (tempConsumer.existsSync()) {
          tempConsumer.deleteSync(recursive: true);
        }
      });

      // Copy .webui/sdk into the external consumer workspace (Tier 3 discovery).
      _copyDirectoryRecursiveSync(
        repoSdkDir,
        Directory(p.join(tempConsumer.path, '.webui', 'sdk')),
      );

      // Copy compiled protocol.bin into consumer dist/.
      final consumerDist = Directory(p.join(tempConsumer.path, 'dist'))
        ..createSync(recursive: true);
      File(protocolPath).copySync(p.join(consumerDist.path, 'protocol.bin'));

      // Note: downstream consumer declares ONLY webui_shelf (no duplicate microsoft_webui)!
      final repoRootJson = jsonEncode(repoRoot);
      File(p.join(tempConsumer.path, 'pubspec.yaml')).writeAsStringSync(
        'name: webui_shelf_aot_consumer\n'
        'publish_to: none\n'
        'environment:\n'
        '  sdk: ^3.14.0\n'
        'dependencies:\n'
        '  shelf: ^1.4.2\n'
        '  webui_shelf:\n'
        '    path: $repoRootJson\n',
      );

      File(p.join(tempConsumer.path, 'bin', 'server.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('''
import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/webui_shelf.dart';

Future<void> main(List<String> args) async {
  final distDir = args.first;
  final renderer = WebUIRenderer.fromFileSync('\$distDir/protocol.bin');
  final delivery = WebUIDelivery(renderer);
  final staticHandler = createWebUIStaticHandler(distDir);

  FutureOr<Response> appHandler(Request req) {
    final path = req.requestedUri.path;
    if (path == '/') {
      return delivery.renderRoute(
        req,
        htmlShellState: () => <String, Object?>{
          'cspNonce': webuiCspNonceOf(req) ?? '',
          'navTitle': 'AOT',
        },
        partialState: () => const <String, Object?>{
          'title': 'AOT Consumer',
          'headline': 'Standalone Native Binary',
          'featuredMetric': 'AOT OK',
        },
      );
    }
    if (path == '/users/42') {
      return delivery.renderRoute(
        req,
        htmlShellState: () => <String, Object?>{
          'cspNonce': webuiCspNonceOf(req) ?? '',
          'navTitle': 'AOT',
        },
        partialState: () => const <String, Object?>{
          'title': 'Ada',
          'userId': '42',
          'userName': 'Ada AOT',
          'userRole': 'Architect',
          'metricLabel': 'Bundled',
        },
      );
    }
    if (path == '/stream') {
      return delivery.streamHtml(
        req,
        initialState: RenderState.fromMap(<String, Object?>{
          'cspNonce': webuiCspNonceOf(req) ?? '',
          'streaming': true,
          'navTitle': 'AOT',
          'title': 'Stream AOT',
          'statusKey': 'aot',
        }),
        onBoundary: (_) => BoundaryResolution.inline(
          RenderState.fromMap(
            const <String, Object?>{'label': 'AOT Streamed'},
          ),
        ),
      );
    }
    return staticHandler(req);
  }

  final handler = const Pipeline()
      .addMiddleware(webuiCspMiddleware())
      .addHandler(appHandler);

  final server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
  stdout.writeln('LISTENING:\${server.port}');

  if (!Platform.isWindows) {
    await ProcessSignal.sigint.watch().first;
    await server.close(force: false);
    renderer.close();
  } else {
    await Completer<void>().future;
  }
}
''');

      final pubGetResult = await Process.run(
        Platform.resolvedExecutable,
        const <String>['pub', 'get'],
        workingDirectory: tempConsumer.path,
      );
      expect(
        pubGetResult.exitCode,
        equals(0),
        reason:
            'dart pub get failed:\n${pubGetResult.stdout}\n${pubGetResult.stderr}',
      );

      final buildResult = await Process.run(
        Platform.resolvedExecutable,
        const <String>[
          'build',
          'cli',
          '-t',
          'bin/server.dart',
          '-o',
          'build/out',
        ],
        workingDirectory: tempConsumer.path,
      );
      expect(
        buildResult.exitCode,
        equals(0),
        reason:
            'dart build cli failed:\n${buildResult.stdout}\n${buildResult.stderr}',
      );

      final binaryName = Platform.isWindows ? 'server.exe' : 'server';
      final binaryPath = p.join(
        tempConsumer.path,
        'build',
        'out',
        'bundle',
        'bin',
        binaryName,
      );
      expect(File(binaryPath).existsSync(), isTrue);

      final proc = await Process.start(binaryPath, <String>[
        consumerDist.path,
      ], workingDirectory: tempConsumer.path);
      addTearDown(() {
        proc.kill();
      });

      final portCompleter = Completer<int>();
      final stdoutSub = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('LISTENING:') && !portCompleter.isCompleted) {
              portCompleter.complete(
                int.parse(line.substring('LISTENING:'.length).trim()),
              );
            }
          });
      addTearDown(stdoutSub.cancel);

      final stderrBuffer = StringBuffer();
      final stderrSub = proc.stderr
          .transform(utf8.decoder)
          .listen(stderrBuffer.write);
      addTearDown(stderrSub.cancel);

      final port = await portCompleter.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw StateError(
          'Timed out waiting for AOT server LISTENING:<port>. '
          'stderr: $stderrBuffer',
        ),
      );

      final client = http.Client();
      try {
        final aotBase = Uri.parse('http://127.0.0.1:$port');

        final ssrRes = await client.get(
          aotBase.replace(path: '/'),
          headers: const <String, String>{'Accept': 'text/html'},
        );
        expect(ssrRes.statusCode, equals(200));
        expect(ssrRes.body, contains('Standalone Native Binary'));

        final partialRes = await client.get(
          aotBase.replace(path: '/users/42'),
          headers: const <String, String>{'Accept': 'application/json'},
        );
        expect(partialRes.statusCode, equals(200));
        expect(partialRes.body, contains('Ada AOT'));

        final streamRes = await client.get(
          aotBase.replace(path: '/stream'),
          headers: const <String, String>{'Accept': 'text/html'},
        );
        expect(streamRes.statusCode, equals(200));
        expect(streamRes.body, contains('AOT Streamed'));

        final blockedRes = await client.get(
          aotBase.replace(path: '/protocol.bin'),
        );
        expect(blockedRes.statusCode, equals(404));
      } finally {
        client.close();
      }

      if (Platform.isWindows) {
        proc.kill();
      } else {
        proc.kill(ProcessSignal.sigint);
        final exitCode = await proc.exitCode.timeout(
          const Duration(seconds: 10),
        );
        expect(exitCode, equals(0));
      }
    },
  );
}

Future<({String protocolPath, String? publicDir, Directory? ownedTempDir})>
_resolveOrCompileTestAssets() async {
  final envProtocol = Platform.environment['WEBUI_SHELF_TEST_PROTOCOL'];
  if (envProtocol != null && envProtocol.trim().isNotEmpty) {
    final file = File(envProtocol);
    if (!file.existsSync() || file.lengthSync() == 0) {
      throw StateError(
        'WEBUI_SHELF_TEST_PROTOCOL does not point to a non-empty protocol.bin: '
        '$envProtocol',
      );
    }
    return (
      protocolPath: file.absolute.path,
      publicDir: null,
      ownedTempDir: null,
    );
  }

  final testBuildsRoot = Directory(p.join('.dart_tool', 'test_builds'))
    ..createSync(recursive: true);
  final tempOut = testBuildsRoot.createTempSync('webui_shelf_test_build_');

  final nodeModulesDir = Directory(p.join('example', 'web', 'node_modules'));
  if (nodeModulesDir.existsSync()) {
    final defaultWebuiDir = Directory(p.join('example', 'web', '.webui'));
    final beforeSnapshot = _snapshotDirectoryTree(defaultWebuiDir);

    final buildResult = await Process.run(Platform.resolvedExecutable, <String>[
      '--packages=tool/empty_package_config.json',
      'tool/build_example.dart',
      '--out',
      tempOut.path,
    ], workingDirectory: Directory.current.path);
    if (buildResult.exitCode != 0) {
      tempOut.deleteSync(recursive: true);
      throw StateError(
        '`tool/build_example.dart --out ${tempOut.path}` failed '
        '(exit ${buildResult.exitCode}):\n'
        '${buildResult.stdout}\n${buildResult.stderr}',
      );
    }

    final afterSnapshot = _snapshotDirectoryTree(defaultWebuiDir);
    if (!_directorySnapshotsEqual(beforeSnapshot, afterSnapshot)) {
      tempOut.deleteSync(recursive: true);
      throw StateError(
        '`tool/build_example.dart --out ${tempOut.path}` mutated '
        '`example/web/.webui` (beforeExists=${beforeSnapshot != null}, '
        'afterExists=${afterSnapshot != null}).',
      );
    }

    final builtProtocol = File(p.join(tempOut.path, 'protocol.bin'));
    final builtPublic = Directory(p.join(tempOut.path, 'public'));
    if (!builtProtocol.existsSync() ||
        builtProtocol.lengthSync() == 0 ||
        !builtPublic.existsSync()) {
      tempOut.deleteSync(recursive: true);
      throw StateError(
        'tool/build_example.dart succeeded without emitting protocol.bin and public/.',
      );
    }
    return (
      protocolPath: builtProtocol.path,
      publicDir: builtPublic.path,
      ownedTempDir: tempOut,
    );
  }

  final webuiCli = _locateWebUICliExecutable();
  if (webuiCli == null) {
    tempOut.deleteSync(recursive: true);
    throw StateError(
      'Unable to locate compiled protocol.bin or the `webui` CLI. '
      'Run `cd example/web && npm install`, set '
      'WEBUI_SHELF_TEST_PROTOCOL=<path/to/protocol.bin>, or set '
      'WEBUI_CLI=<path/to/webui>.',
    );
  }

  final builtProtocolPath = p.join(tempOut.path, 'protocol.bin');
  final fallbackModulesOut = p.join(tempOut.path, 'modules');
  final result = await Process.run(
    webuiCli,
    <String>[
      'build',
      'example/web',
      '--out',
      builtProtocolPath,
      '--modules-out',
      fallbackModulesOut,
      '--plugin',
      'webui',
      '--css',
      'style',
    ],
    workingDirectory: Directory.current.path,
    runInShell: Platform.isWindows && webuiCli.toLowerCase().endsWith('.cmd'),
  );
  if (result.exitCode != 0) {
    tempOut.deleteSync(recursive: true);
    throw StateError(
      '`$webuiCli build example/web` failed (exit ${result.exitCode}):\n'
      '${result.stdout}\n${result.stderr}',
    );
  }

  final builtProtocol = File(builtProtocolPath);
  if (!builtProtocol.existsSync() || builtProtocol.lengthSync() == 0) {
    tempOut.deleteSync(recursive: true);
    throw StateError('webui build succeeded without emitting protocol.bin.');
  }
  return (
    protocolPath: builtProtocol.path,
    publicDir: null,
    ownedTempDir: tempOut,
  );
}

String? _locateWebUICliExecutable() {
  final envCli = Platform.environment['WEBUI_CLI'];
  if (envCli != null && envCli.trim().isNotEmpty) {
    if (File(envCli).existsSync()) {
      return envCli;
    }
    throw StateError('WEBUI_CLI points to a non-existent binary: $envCli');
  }

  final localBinName = Platform.isWindows ? 'webui.cmd' : 'webui';
  final localCandidate = File(
    p.join('example', 'web', 'node_modules', '.bin', localBinName),
  );
  if (localCandidate.existsSync()) {
    return localCandidate.absolute.path;
  }

  final exeName = Platform.isWindows ? 'webui.exe' : 'webui';
  try {
    final probe = Process.runSync(exeName, const <String>[
      '--help',
    ], runInShell: Platform.isWindows);
    if (probe.exitCode == 0) {
      return exeName;
    }
  } on ProcessException {
    // `webui` is not on PATH.
  }
  return null;
}

void _copyDirectoryRecursiveSync(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entity in source.listSync(followLinks: false)) {
    final name = p.basename(entity.path);
    if (entity is Directory) {
      _copyDirectoryRecursiveSync(entity, Directory(p.join(target.path, name)));
    } else if (entity is File) {
      entity.copySync(p.join(target.path, name));
    }
  }
}

Map<String, List<int>>? _snapshotDirectoryTree(Directory root) {
  if (!root.existsSync()) {
    return null;
  }
  final files = <String, List<int>>{};
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is File) {
      final rel = p.posix.joinAll(
        p.split(p.relative(entity.path, from: root.path)),
      );
      files[rel] = entity.readAsBytesSync();
    }
  }
  return files;
}

bool _directorySnapshotsEqual(
  Map<String, List<int>>? a,
  Map<String, List<int>>? b,
) {
  if (identical(a, b)) {
    return true;
  }
  if (a == null || b == null || a.length != b.length) {
    return false;
  }
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || other.length != entry.value.length) {
      return false;
    }
    for (var i = 0; i < other.length; i++) {
      if (other[i] != entry.value[i]) {
        return false;
      }
    }
  }
  return true;
}
