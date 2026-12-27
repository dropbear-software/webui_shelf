import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/webui_shelf.dart';

const Map<String, ({String name, String role, String metric})> _users =
    <String, ({String name, String role, String metric})>{
      '42': (
        name: 'Ada Lovelace',
        role: 'Systems Architect',
        metric: '99.98% Availability',
      ),
    };

/// Builds the example Shelf [Handler] wiring [webuiCspMiddleware],
/// [WebUIDelivery], [WebUIStreamLimiter], and [createWebUIStaticHandler].
///
/// Set [streamStepDelay] to a positive [Duration] (for example 650 ms in the
/// interactive demo CLI) so progressive `<boundary>` resolutions and live
/// [BoundaryResolution.updatable] state transitions are easy to observe in the
/// browser.
Handler buildExampleHandler({
  required WebUIDelivery delivery,
  required String publicDir,
  WebUIStreamLimiter? streamLimiter,
  Duration streamStepDelay = Duration.zero,
  bool enableLogging = true,
}) {
  final limiter = streamLimiter ?? WebUIStreamLimiter(maxConcurrentStreams: 64);

  Future<void> pauseStep() => streamStepDelay <= Duration.zero
      ? Future<void>.value()
      : Future<void>.delayed(streamStepDelay);

  Map<String, Object?> htmlShellState(Request request) => <String, Object?>{
    'cspNonce': webuiCspNonceOf(request) ?? '',
  };

  FutureOr<Response> homeHandler(Request request) => delivery.renderRoute(
    request,
    htmlShellState: () => htmlShellState(request),
    partialState: () => const <String, Object?>{
      'title': 'Home — webui_shelf',
      'headline': 'Microsoft WebUI on Dart Shelf',
      'featuredMetric': '36 µs Native SSR',
      'count': 1,
    },
  );

  FutureOr<Response> userHandler(Request request, String id) {
    final user = _users[id];
    if (user == null) {
      return delivery.renderRoute(
        request,
        statusCode: 404,
        htmlShellState: () => htmlShellState(request),
        partialState: () => <String, Object?>{
          'title': 'User $id Not Found — webui_shelf',
          'userId': id,
          'userName': 'Unknown User',
          'userRole': 'Not Found',
          'metricLabel': 'HTTP 404',
        },
      );
    }
    return delivery.renderRoute(
      request,
      htmlShellState: () => htmlShellState(request),
      partialState: () => <String, Object?>{
        'title': '${user.name} — webui_shelf',
        'userId': id,
        'userName': user.name,
        'userRole': user.role,
        'metricLabel': user.metric,
      },
    );
  }

  final streamFinalHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler(
        (Request request) => delivery.streamHtml(
          request,
          initialState: RenderState.fromMap(<String, Object?>{
            ...htmlShellState(request),
            'streaming': true,
            'title': 'Streaming — webui_shelf',
            'statusKey': 'initial',
          }),
          onBoundary: (boundary) async {
            await pauseStep();
            if (boundary.name == 'summary') {
              return BoundaryResolution.inline(
                RenderState.fromMap(const <String, Object?>{
                  'label': 'Summary Boundary Ready',
                }),
              );
            }
            return BoundaryResolution.inline(
              RenderState.fromMap(const <String, Object?>{
                'label': 'Final Boundary Complete',
              }),
            );
          },
        ),
      );

  Stream<RenderState> liveStatusUpdates() async* {
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'label': 'Live Tick 1 — Syncing telemetry...',
    });
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'label': 'Live Tick 2 — Warming cache...',
    });
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'label': 'Live Online — All systems nominal',
    });
  }

  final streamLiveHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler(
        (Request request) => delivery.streamHtml(
          request,
          initialState: RenderState.fromMap(<String, Object?>{
            ...htmlShellState(request),
            'streaming': true,
            'title': 'Live Session — webui_shelf',
            'statusKey': 'live',
          }),
          onBoundary: (boundary) {
            if (boundary.name == 'live-status') {
              return BoundaryResolution.updatable(
                RenderState.fromMap(const <String, Object?>{
                  'label': 'Connecting...',
                }),
                updates: liveStatusUpdates(),
                defer: false,
              );
            }
            return BoundaryResolution.inline(
              pauseStep().then(
                (_) => RenderState.fromMap(const <String, Object?>{
                  'label': 'Live Summary Ready',
                }),
              ),
            );
          },
        ),
      );

  Stream<RenderState> liveCpuUpdates() async* {
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'reading': 'CPU: 24% (tick 1)',
    });
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'reading': 'CPU: 19% (nominal)',
    });
  }

  Stream<RenderState> liveMemUpdates() async* {
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'reading': 'Memory: 412 MB (tick 1)',
      'count': 2,
    });
    await pauseStep();
    yield RenderState.fromMap(const <String, Object?>{
      'reading': 'Memory: 428 MB (steady)',
      'count': 3,
    });
  }

  final streamDeferHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler((Request request) {
        final liveInitialReady = Completer<void>();
        var readyCount = 0;
        void markLiveReady() {
          readyCount++;
          if (readyCount >= 2 && !liveInitialReady.isCompleted) {
            liveInitialReady.complete();
          }
        }

        return delivery.streamHtml(
          request,
          initialState: RenderState.fromMap(<String, Object?>{
            ...htmlShellState(request),
            'streaming': true,
            'title': 'Out-of-Order Stream — webui_shelf',
            'pageTitle': 'Routed Out-of-Order DPU Boundary Stream',
            'shellSummary': 'Shell Summary Ready from Retained Initial State',
          }),
          onBoundary: (boundary) => switch (boundary.name) {
            'fast-cache' => BoundaryResolution.inline(
              RenderState.fromMap(const <String, Object?>{
                'fastCache': 'Fast Cache Hit — Zero Template Patch Overhead',
              }),
            ),
            'shell-summary' => const BoundaryResolution.inlineCurrent(),
            'shadow-audit' => BoundaryResolution.defer(
              Future<RenderState>.value(
                RenderState.fromMap(const <String, Object?>{
                  'shadowLabel':
                      'Shadow-DOM Boundary Resolved Inline '
                      '(!boundary.deferrable)',
                }),
              ),
            ),
            'slow-report' => BoundaryResolution.defer(
              Future<RenderState>(() async {
                await liveInitialReady.future;
                await Future<void>.delayed(Duration.zero);
                await pauseStep();
                return RenderState.fromMap(const <String, Object?>{
                  'slowReport': 'Quarterly Analytics Report Complete',
                });
              }),
            ),
            'live-cpu' => BoundaryResolution.updatable(
              Future<RenderState>(() async {
                await pauseStep();
                markLiveReady();
                return RenderState.fromMap(const <String, Object?>{
                  'reading': 'CPU: 31% (connected)',
                });
              }),
              updates: liveCpuUpdates(),
            ),
            'live-mem' => BoundaryResolution.updatable(
              Future<RenderState>(() async {
                await pauseStep();
                markLiveReady();
                return RenderState.fromMap(const <String, Object?>{
                  'reading': 'Memory: 396 MB (connected)',
                  'count': 1,
                });
              }),
              updates: liveMemUpdates(),
            ),
            _ => const BoundaryResolution.inline(RenderState.empty()),
          },
        );
      });

  final notFoundCascade = Cascade(statusCodes: const <int>[404])
      .add(createWebUIStaticHandler(publicDir))
      .add(
        (Request request) => delivery.renderRoute(
          request,
          requestPath: '/',
          statusCode: 404,
          htmlShellState: () => htmlShellState(request),
          partialState: () => const <String, Object?>{
            'title': '404 Not Found — webui_shelf',
            'headline': '404 Page Not Found',
            'featuredMetric': 'Missing Route',
            'count': 0,
          },
        ),
      )
      .handler;

  // Register explicit HEAD routes before GET on buffered routes so
  // shelf_router does not overwrite HEAD Content-Length with 0.
  final router = Router(notFoundHandler: notFoundCascade)
    ..all('/_webui/templates', delivery.templatesHandler)
    ..head('/', homeHandler)
    ..get('/', homeHandler)
    ..head('/users/<id>', userHandler)
    ..get('/users/<id>', userHandler)
    ..all('/stream', streamFinalHandler)
    ..all('/stream/live', streamLiveHandler)
    ..all('/stream/defer', streamDeferHandler);

  var pipeline = const Pipeline();
  if (enableLogging) {
    pipeline = pipeline.addMiddleware(logRequests());
  }
  return pipeline.addMiddleware(webuiCspMiddleware()).addHandler(router.call);
}

/// Runs the `package:webui_shelf` example HTTP server.
Future<void> main(List<String> args) async {
  final options = _parseCliOptions(args);
  if (options == null) {
    return;
  }

  final protocolFile = File(options.protocolPath);
  if (!protocolFile.existsSync()) {
    stderr.writeln(
      'Compiled protocol.bin not found at ${options.protocolPath}.\n'
      'Build the example assets first:\n'
      '  dart --packages=tool/empty_package_config.json tool/build_example.dart',
    );
    exitCode = 1;
    return;
  }

  final publicDir = Directory(options.publicDir)..createSync(recursive: true);

  final renderer = WebUIRenderer.fromFileSync(options.protocolPath);
  final delivery = WebUIDelivery(renderer);
  final handler = buildExampleHandler(
    delivery: delivery,
    publicDir: publicDir.path,
    streamStepDelay: Duration(milliseconds: options.delayMs),
  );

  final server = await shelf_io.serve(
    handler,
    InternetAddress.loopbackIPv4,
    options.port,
  );
  stdout.writeln('LISTENING:${server.port}');
  stdout.writeln(
    'Serving WebUI Shelf example on http://127.0.0.1:${server.port}',
  );

  final shutdownCompleter = Completer<void>();
  final subscriptions = <StreamSubscription<ProcessSignal>>[];

  void requestShutdown(ProcessSignal _) {
    if (!shutdownCompleter.isCompleted) {
      shutdownCompleter.complete();
    }
  }

  subscriptions.add(ProcessSignal.sigint.watch().listen(requestShutdown));
  if (!Platform.isWindows) {
    subscriptions.add(ProcessSignal.sigterm.watch().listen(requestShutdown));
  }

  try {
    await shutdownCompleter.future;
    stdout.writeln('Draining active HTTP requests...');
    server.idleTimeout = Duration.zero;
    await server.close(force: false);
  } finally {
    for (final sub in subscriptions) {
      await sub.cancel();
    }
    renderer.close();
  }
}

final class _CliOptions {
  const _CliOptions({
    required this.protocolPath,
    required this.publicDir,
    required this.port,
    required this.delayMs,
  });

  final String protocolPath;
  final String publicDir;
  final int port;
  final int delayMs;
}

_CliOptions? _parseCliOptions(List<String> args) {
  var protocolPath = 'example/dist/protocol.bin';
  var publicDir = 'example/dist/public';
  var port = 8080;
  var delayMs = 650;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'Usage: dart run example/main.dart '
        '[--protocol <path>] [--public <dir>] [--port <port>] '
        '[--delay-ms <ms>]',
      );
      return null;
    } else if (arg == '--protocol' && i + 1 < args.length) {
      protocolPath = args[++i];
    } else if (arg.startsWith('--protocol=')) {
      protocolPath = arg.substring('--protocol='.length);
    } else if (arg == '--public' && i + 1 < args.length) {
      publicDir = args[++i];
    } else if (arg.startsWith('--public=')) {
      publicDir = arg.substring('--public='.length);
    } else if (arg == '--port' && i + 1 < args.length) {
      final parsed = int.tryParse(args[++i]);
      if (parsed == null || parsed < 0 || parsed > 65535) {
        stderr.writeln('Invalid --port value.');
        exitCode = 2;
        return null;
      }
      port = parsed;
    } else if (arg.startsWith('--port=')) {
      final parsed = int.tryParse(arg.substring('--port='.length));
      if (parsed == null || parsed < 0 || parsed > 65535) {
        stderr.writeln('Invalid --port value.');
        exitCode = 2;
        return null;
      }
      port = parsed;
    } else if (arg == '--delay-ms' && i + 1 < args.length) {
      final parsed = int.tryParse(args[++i]);
      if (parsed == null || parsed < 0) {
        stderr.writeln('Invalid --delay-ms value.');
        exitCode = 2;
        return null;
      }
      delayMs = parsed;
    } else if (arg.startsWith('--delay-ms=')) {
      final parsed = int.tryParse(arg.substring('--delay-ms='.length));
      if (parsed == null || parsed < 0) {
        stderr.writeln('Invalid --delay-ms value.');
        exitCode = 2;
        return null;
      }
      delayMs = parsed;
    } else {
      stderr.writeln('Unknown argument: $arg');
      exitCode = 2;
      return null;
    }
  }

  return _CliOptions(
    protocolPath: protocolPath,
    publicDir: publicDir,
    port: port,
    delayMs: delayMs,
  );
}
