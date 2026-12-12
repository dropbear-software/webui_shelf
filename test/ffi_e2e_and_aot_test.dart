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
  Directory? compiledTempDir;

  setUpAll(() async {
    final resolved = await _resolveOrCompileTestProtocol();
    protocolPath = resolved.protocolPath;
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
      File(protocolPath).copySync(p.join(publicTempDir.path, 'protocol.bin'));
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
      expect(getRes.headers['vary'], equals('Accept, X-WebUI-Inventory'));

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
      expect(
        html,
        matches(
          RegExp(
            '<script type="module"[^>]*src="/streaming\\.js"[^>]*nonce="$nonce"',
          ),
        ),
      );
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

    test('2. GET /users/42 negotiates WebUI PartialResponse JSON and deduplicates templates via X-WebUI-Inventory', () async {
      final firstRes = await client.get(
        baseUri.replace(path: '/users/42'),
        headers: const <String, String>{
          'Accept': 'application/json',
          'X-WebUI-Inventory': '00',
        },
      );
      expect(firstRes.statusCode, equals(200));
      expect(firstRes.headers['content-type'], equals(webuiJsonContentType));
      expect(firstRes.headers['vary'], equals('Accept, X-WebUI-Inventory'));

      final firstJson = jsonDecode(firstRes.body) as Map<String, Object?>;
      expect(
        firstJson.keys,
        containsAll(const <String>[
          'state',
          'templates',
          'componentStyles',
          'inventory',
          'path',
          'chain',
        ]),
      );
      expect(firstJson['path'], equals('/users/42'));
      expect(firstJson['chain'], isA<List<Object?>>());
      final state = firstJson['state'] as Map<String, Object?>;
      expect(state['userName'], equals('Ada Lovelace'));

      final firstTemplates = firstJson['templates'] as Map<String, Object?>;
      expect(firstTemplates, isNotEmpty);
      final returnedInventory = firstJson['inventory']! as String;
      expect(returnedInventory, isNotEmpty);

      // Repeat navigation with returned inventory hex: known templates are omitted!
      final secondRes = await client.get(
        baseUri.replace(path: '/users/42'),
        headers: <String, String>{
          'Accept': 'application/json',
          'X-WebUI-Inventory': returnedInventory,
        },
      );
      expect(secondRes.statusCode, equals(200));
      final secondJson = jsonDecode(secondRes.body) as Map<String, Object?>;
      final secondTemplates = secondJson['templates'] as Map<String, Object?>;
      expect(secondTemplates, isEmpty);
    });

    test('3. GET /users/999 preserves domain 404 ({} on partial JSON, route SSR HTML on text/html) and POST /_webui/templates returns 405', () async {
      final partial404 = await client.get(
        baseUri.replace(path: '/users/999'),
        headers: const <String, String>{'Accept': 'application/json'},
      );
      expect(partial404.statusCode, equals(404));
      expect(partial404.headers['content-type'], equals(webuiJsonContentType));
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

      final postTemplates = await client.post(
        baseUri.replace(
          path: '/_webui/templates',
          queryParameters: const <String, String>{'t': 'metric-card'},
        ),
      );
      expect(postTemplates.statusCode, equals(405));
      expect(postTemplates.headers['allow'], equals('GET, HEAD'));
    });

    test('4. GET /_webui/templates?t=metric-card&inv=00 delivers on-demand component template JSON', () async {
      final res = await client.get(
        baseUri.replace(
          path: '/_webui/templates',
          queryParameters: const <String, String>{
            't': 'metric-card',
            'inv': '00',
          },
        ),
      );
      expect(res.statusCode, equals(200));
      expect(res.headers['content-type'], equals(webuiJsonContentType));
      expect(res.headers['cache-control'], equals(webuiNoStoreCacheControl));
      expect(res.headers['vary'], equals('X-WebUI-Inventory'));

      final decoded = jsonDecode(res.body) as Map<String, Object?>;
      expect(res.body, contains('metric-card'));
      expect(decoded, isNotEmpty);
    });

    test('5. GET /stream and GET /stream/live stream progressive boundaries, live slot.update patches, and terminal records', () async {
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
      expect(finalStreamRes.body, contains('Summary Boundary Ready'));
      expect(finalStreamRes.body, contains('Final Boundary Complete'));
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
      expect(liveStreamRes.body, contains('Connecting...'));
      expect(liveStreamRes.body, contains('Live Tick 1'));
      expect(liveStreamRes.body, contains('Live Online'));
      expect(liveStreamRes.body, contains('Live Summary Ready'));
      expect(liveStreamRes.body, matches(terminalRecordPattern));

      final headStreamRes = await client.head(
        baseUri.replace(path: '/stream'),
        headers: const <String, String>{'Accept': 'text/html'},
      );
      expect(headStreamRes.statusCode, equals(200));
      expect(headStreamRes.headers.containsKey('content-length'), isFalse);
      expect(headStreamRes.bodyBytes, isEmpty);
    });

    test('6. Blocks /protocol.bin, /PROTOCOL.BIN, and /%70rotocol.bin with 404 while serving public assets', () async {
      final allowedAsset = await client.get(baseUri.replace(path: '/app.js'));
      expect(allowedAsset.statusCode, equals(200));
      expect(
        allowedAsset.headers['cache-control'],
        equals(webuiRevalidateCacheControl),
      );

      for (final rawBlocked in <String>[
        '/protocol.bin',
        '/PROTOCOL.BIN',
        '/%70rotocol.bin',
      ]) {
        final rawReq = http.Request(
          'GET',
          Uri.parse('http://127.0.0.1:${server.port}$rawBlocked'),
        )..headers['Accept'] = 'application/json';
        final streamed = await client.send(rawReq);
        expect(streamed.statusCode, equals(404), reason: rawBlocked);
      }
    });

    test('7. Subprocess example/main.dart --port=0 serves 200 /, blocks /protocol.bin with 404, and drains cleanly on SIGINT', () async {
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

      // Propagate Stage 1 local pubspec_overrides.yaml when active.
      final repoOverrides = File(p.join(repoRoot, 'pubspec_overrides.yaml'));
      if (repoOverrides.existsSync()) {
        final siblingWebuiDart = p.normalize(
          p.join(repoRoot, '..', 'webui', 'dart'),
        );
        if (Directory(siblingWebuiDart).existsSync()) {
          File(p.join(tempConsumer.path, 'pubspec_overrides.yaml'))
              .writeAsStringSync(
                'dependency_overrides:\n'
                '  microsoft_webui:\n'
                '    path: ${jsonEncode(siblingWebuiDart)}\n',
              );
        }
      }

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
          'navTitle': 'AOT',
          'title': 'Stream AOT',
          'statusKey': 'aot',
        }),
        onBoundary: (_) => RenderState.fromMap(
          const <String, Object?>{'label': 'AOT Streamed'},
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

Future<({String protocolPath, Directory? ownedTempDir})>
_resolveOrCompileTestProtocol() async {
  final envProtocol = Platform.environment['WEBUI_SHELF_TEST_PROTOCOL'];
  if (envProtocol != null && envProtocol.trim().isNotEmpty) {
    final file = File(envProtocol);
    if (!file.existsSync() || file.lengthSync() == 0) {
      throw StateError(
        'WEBUI_SHELF_TEST_PROTOCOL does not point to a non-empty protocol.bin: '
        '$envProtocol',
      );
    }
    return (protocolPath: file.absolute.path, ownedTempDir: null);
  }

  final webuiCli = _locateWebUICliExecutable();
  if (webuiCli == null) {
    throw StateError(
      'Unable to locate compiled protocol.bin or the `webui` CLI. '
      'Set WEBUI_SHELF_TEST_PROTOCOL=<path/to/protocol.bin> or '
      'WEBUI_CLI=<path/to/webui>.',
    );
  }

  final tempOut = Directory.systemTemp.createTempSync(
    'webui_shelf_test_build_',
  );
  final result = await Process.run(webuiCli, <String>[
    'build',
    'example/web',
    '--out',
    tempOut.path,
    '--plugin',
    'webui',
    '--css',
    'style',
  ], workingDirectory: Directory.current.path);
  if (result.exitCode != 0) {
    tempOut.deleteSync(recursive: true);
    throw StateError(
      '`$webuiCli build example/web` failed (exit ${result.exitCode}):\n'
      '${result.stdout}\n${result.stderr}',
    );
  }

  final builtProtocol = File(p.join(tempOut.path, 'protocol.bin'));
  if (!builtProtocol.existsSync() || builtProtocol.lengthSync() == 0) {
    tempOut.deleteSync(recursive: true);
    throw StateError('webui build succeeded without emitting protocol.bin.');
  }
  return (protocolPath: builtProtocol.path, ownedTempDir: tempOut);
}

String? _locateWebUICliExecutable() {
  final envCli = Platform.environment['WEBUI_CLI'];
  if (envCli != null && envCli.trim().isNotEmpty) {
    if (File(envCli).existsSync()) {
      return envCli;
    }
    throw StateError('WEBUI_CLI points to a non-existent binary: $envCli');
  }

  final exeName = Platform.isWindows ? 'webui.exe' : 'webui';
  final siblingCandidate = File(
    p.normalize(p.join('..', 'webui', 'target', 'release', exeName)),
  );
  if (siblingCandidate.existsSync()) {
    return siblingCandidate.absolute.path;
  }

  try {
    final probe = Process.runSync(exeName, const <String>['--version']);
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
