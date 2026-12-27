import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:microsoft_webui/microsoft_webui.dart' show BoundaryMode;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';
import 'package:webui_shelf/src/delivery.dart'
    show createWebUIDeliveryForTesting;
import 'package:webui_shelf/webui_shelf.dart';

import 'support/fake_renderer.dart';

void main() {
  group('Unified progressive <boundary> streaming (delivery.streamHtml)', () {
    test('allocates zero sessions before onListen, short-circuits HEAD/POST/basePath/partial Accept, and handles zero-boundary templates', () async {
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      // Unsubscribed GET response allocates zero native sessions.
      final unsubscribedHtml = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        onBoundary: (_) => const BoundaryResolution.inline(RenderState.empty()),
      );
      expect(unsubscribedHtml.statusCode, equals(200));
      expect(renderer.openStreamCalls, equals(0));
      expect(renderer.activeOpenSessions, equals(0));

      // HEAD omits Content-Length and matches GET headers without opening a stream.
      final headRes = delivery.streamHtml(
        Request('HEAD', Uri.parse('http://localhost/stream')),
        cacheControl: 'private, no-store',
        headers: const <String, String>{'Vary': 'Origin', 'X-Trace': '123'},
        onBoundary: (_) => const BoundaryResolution.inline(RenderState.empty()),
      );
      expect(headRes.statusCode, equals(200));
      expect(headRes.headers.containsKey('Content-Length'), isFalse);
      expect(headRes.headers['Content-Type'], equals(webuiHtmlContentType));
      expect(headRes.headers['Cache-Control'], equals('private, no-store'));
      expect(headRes.headers['X-Accel-Buffering'], equals('no'));
      expect(headRes.headers['X-Content-Type-Options'], equals('nosniff'));
      expect(headRes.headers['Vary'], equals('Origin, Accept'));
      expect(headRes.headers['X-Trace'], equals('123'));
      expect(await headRes.readAsString(), isEmpty);
      expect(renderer.openStreamCalls, equals(0));

      // WebUIRouter partial Accept short-circuits to empty 200 text/html (Content-Length: 0).
      var boundaryInvoked = false;
      final partialAcceptRes = delivery.streamHtml(
        Request(
          'GET',
          Uri.parse('http://localhost/stream'),
          headers: const <String, String>{'Accept': 'application/json'},
        ),
        onBoundary: (_) {
          boundaryInvoked = true;
          return const BoundaryResolution.inline(RenderState.empty());
        },
      );
      expect(partialAcceptRes.statusCode, equals(200));
      expect(
        partialAcceptRes.headers['Content-Type'],
        equals(webuiHtmlContentType),
      );
      expect(partialAcceptRes.headers['Content-Length'], equals('0'));
      expect(partialAcceptRes.headers['Vary'], equals('Accept'));
      expect(await partialAcceptRes.readAsString(), isEmpty);
      expect(boundaryInvoked, isFalse);
      expect(renderer.openStreamCalls, equals(0));

      // POST returns 405 Method Not Allowed with Allow: GET, HEAD.
      final postRes = delivery.streamHtml(
        Request('POST', Uri.parse('http://localhost/stream')),
        onBoundary: (_) => const BoundaryResolution.inline(RenderState.empty()),
      );
      expect(postRes.statusCode, equals(405));
      expect(postRes.headers['Allow'], equals('GET, HEAD'));

      // Validation & basePath mismatch checks.
      expect(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream')),
          resolveTimeout: Duration.zero,
          onBoundary: (_) =>
              const BoundaryResolution.inline(RenderState.empty()),
        ),
        throwsArgumentError,
      );
      expect(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream')),
          maxPauseDuration: Duration.zero,
          onBoundary: (_) =>
              const BoundaryResolution.inline(RenderState.empty()),
        ),
        throwsArgumentError,
      );
      final baseDelivery = createWebUIDeliveryForTesting(
        renderer,
        basePath: '/app',
        sessionOpener: renderer.sessionOpener,
      );
      final mismatchStream = baseDelivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/other')),
        onBoundary: (_) => const BoundaryResolution.inline(RenderState.empty()),
      );
      expect(mismatchStream.statusCode, equals(404));

      // Zero-boundary template finishes immediately on session.start() with 0 advance() calls.
      final zeroBoundaryRenderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[],
      );
      final zeroDelivery = createWebUIDeliveryForTesting(
        zeroBoundaryRenderer,
        sessionOpener: zeroBoundaryRenderer.sessionOpener,
      );
      final zeroHtml = await zeroDelivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/empty')),
            initialState: RenderState.fromMap(const <String, Object?>{
              'shell': 'empty',
            }),
            onBoundary: (_) => fail('onBoundary must not run'),
          )
          .readAsString();
      expect(zeroHtml, contains('"shell":"empty"'));
      expect(zeroHtml, contains('<!-- [0,4,0,{}] -->'));
      expect(
        zeroBoundaryRenderer.createdSessions.single.advanceCallCount,
        equals(0),
      );
      expect(zeroBoundaryRenderer.activeOpenSessions, equals(0));
    });

    test('commits inline and inlineCurrent sequentially against retained state without redundant Phase 2 advance', () async {
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'first',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
          BoundaryDescriptor(
            instanceId: 2,
            declarationId: 1,
            owner: 'index.html',
            name: 'second-current',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      final html = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream')),
            initialState: RenderState.fromMap(const <String, Object?>{
              'shellTitle': 'Dashboard',
            }),
            onBoundary: (boundary) {
              if (boundary.name == 'first') {
                return BoundaryResolution.inline(
                  Future<RenderState>.value(
                    RenderState.fromMap(const <String, Object?>{
                      'firstMetric': 99,
                    }),
                  ),
                );
              }
              return const BoundaryResolution.inlineCurrent();
            },
          )
          .readAsString();

      final session = renderer.createdSessions.single;
      expect(
        session.resumeCalls,
        equals(const <(int, BoundaryMode)>[(1, BoundaryMode.finalMode)]),
      );
      expect(
        session.resumeCurrentCalls,
        equals(const <(int, BoundaryMode)>[(2, BoundaryMode.finalMode)]),
      );
      // Exactly 2 advance() calls (one after each inline boundary); no extra Phase 2 advance()!
      expect(session.advanceCallCount, equals(2));
      expect(html, contains('data-boundary="first"'));
      expect(
        html,
        contains(
          'data-boundary="second-current" data-id="2" data-current="true"',
        ),
      );
      // Retained state includes both initialState and boundary 1's overlay.
      expect(html, contains('"shellTitle":"Dashboard"'));
      expect(html, contains('"firstMetric":99'));
      expect(html, isNot(contains('<template for=')));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
    });

    test('defers Light-DOM boundaries out of order (defer & deferCurrent with ready) and flushes shell immediately over shelf_io', () async {
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'slow-report',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
          BoundaryDescriptor(
            instanceId: 2,
            declarationId: 1,
            owner: 'index.html',
            name: 'fast-feed',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
          BoundaryDescriptor(
            instanceId: 3,
            declarationId: 2,
            owner: 'index.html',
            name: 'derived-current',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
          BoundaryDescriptor(
            instanceId: 4,
            declarationId: 3,
            owner: 'index.html',
            name: 'immediate-current',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      final slowCompleter = Completer<RenderState>();
      final fastCompleter = Completer<RenderState>();
      final derivedReady = Completer<void>();

      final server = await shelf_io.serve(
        (req) => delivery.streamHtml(
          req,
          initialState: RenderState.fromMap(const <String, Object?>{
            'shell': 'flushed',
          }),
          onBoundary: (boundary) => switch (boundary.name) {
            'slow-report' => BoundaryResolution.defer(slowCompleter.future),
            'fast-feed' => BoundaryResolution.defer(
              fastCompleter.future.whenComplete(() {
                if (!derivedReady.isCompleted) {
                  derivedReady.complete();
                }
              }),
            ),
            'derived-current' => BoundaryResolution.deferCurrent(
              derivedReady.future,
            ),
            _ => const BoundaryResolution.deferCurrent(),
          },
        ),
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => server.close(force: true));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/stream/defer'),
      );
      final res = await req.close();
      expect(res.statusCode, equals(200));

      final bodyEndSeen = Completer<void>();
      final allChunks = StringBuffer();
      final sub = res.transform(utf8.decoder).listen((chunk) {
        allChunks.write(chunk);
        // Immediate-current (wb4) can even flush at body_end while slow & fast are still pending!
        if (allChunks.toString().contains('<!-- body_end -->') &&
            !bodyEndSeen.isCompleted) {
          bodyEndSeen.complete();
        }
      });
      addTearDown(sub.cancel);

      // Full shell (including fallbacks up to body_end) flushes over TCP while slow & fast are pending!
      await bodyEndSeen.future.timeout(const Duration(seconds: 2));
      expect(allChunks.toString(), contains('"shell":"flushed"'));
      expect(allChunks.toString(), contains('data-fallback="slow-report"'));
      expect(allChunks.toString(), contains('data-fallback="fast-feed"'));
      expect(slowCompleter.isCompleted, isFalse);
      expect(fastCompleter.isCompleted, isFalse);

      // Complete fast-feed BEFORE slow-report!
      fastCompleter.complete(
        RenderState.fromMap(const <String, Object?>{'fastData': 'ok'}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      slowCompleter.complete(
        RenderState.fromMap(const <String, Object?>{'slowData': 'done'}),
      );
      await sub.asFuture<void>();

      final html = allChunks.toString();
      final wb4Pos = html.indexOf('<template for="wb4"');
      final wb2Pos = html.indexOf('<template for="wb2"');
      final wb3Pos = html.indexOf('<template for="wb3"');
      final wb1Pos = html.indexOf('<template for="wb1"');

      expect(wb4Pos, greaterThan(0));
      expect(wb2Pos, greaterThan(wb4Pos));
      expect(wb3Pos, greaterThan(wb2Pos));
      expect(wb1Pos, greaterThan(wb3Pos));
      // derived-current (wb3) waited on derivedReady, so it observes fastData in retained state!
      final wb3Slice = html.substring(wb3Pos, wb1Pos);
      expect(wb3Slice, contains('"fastData":"ok"'));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
      expect(renderer.activeOpenSessions, equals(0));
    });

    test('automatically downgrades defer, deferCurrent, updatable, and updatableCurrent to inline when boundary.deferrable is false (Shadow DOM)', () async {
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'shadow-status',
            name: 'comp-defer',
            key: NoBoundaryKey(),
            deferrable: false,
          ),
          BoundaryDescriptor(
            instanceId: 2,
            declarationId: 1,
            owner: 'shadow-status',
            name: 'comp-defer-current',
            key: NoBoundaryKey(),
            deferrable: false,
          ),
          BoundaryDescriptor(
            instanceId: 3,
            declarationId: 2,
            owner: 'shadow-status',
            name: 'comp-updatable',
            key: NoBoundaryKey(),
            deferrable: false,
          ),
          BoundaryDescriptor(
            instanceId: 4,
            declarationId: 3,
            owner: 'shadow-status',
            name: 'comp-updatable-current',
            key: NoBoundaryKey(),
            deferrable: false,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      final html = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream')),
            initialState: RenderState.fromMap(const <String, Object?>{
              'base': 1,
            }),
            onBoundary: (boundary) => switch (boundary.name) {
              'comp-defer' => BoundaryResolution.defer(
                Future<RenderState>.value(
                  RenderState.fromMap(const <String, Object?>{'d1': true}),
                ),
              ),
              'comp-defer-current' => BoundaryResolution.deferCurrent(
                Future<void>.value(),
              ),
              'comp-updatable' => BoundaryResolution.updatable(
                RenderState.fromMap(const <String, Object?>{'u1': 0}),
                updates: Stream<RenderState>.fromIterable(<RenderState>[
                  RenderState.fromMap(const <String, Object?>{'u1': 1}),
                ]),
              ),
              _ => BoundaryResolution.updatableCurrent(
                ready: Future<void>.value(),
                updates: Stream<RenderState>.fromIterable(<RenderState>[
                  RenderState.fromMap(const <String, Object?>{'u2': 2}),
                ]),
              ),
            },
          )
          .readAsString();

      // All committed inline (zero <template for="wb..."> patches), patches drained before next boundary!
      expect(html, isNot(contains('<template for=')));
      final u1PatchPos = html.indexOf('data-target="3">{"u1":1}');
      final next4Pos = html.indexOf('<!-- next:comp-updatable-current -->');
      expect(u1PatchPos, greaterThan(0));
      expect(next4Pos, greaterThan(u1PatchPos));
      expect(html, contains('data-target="4">{"u2":2}'));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
    });

    test('enforces single-budget pre-commit resolveTimeout + onBoundaryFallback across inline and early-failing parked futures', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final unhandledZoneErrors = <Object>[];

      await runZonedGuarded(
        () async {
          // 1. Single budget across async onBoundary + inner state future triggers fallback.
          final r1 = FakeWebUIRenderer();
          final d1 = createWebUIDeliveryForTesting(
            r1,
            sessionOpener: r1.sessionOpener,
            onStreamDiagnostic: diagnostics.add,
          );
          final abandonedState = Completer<RenderState>();
          final budgetHtml = await d1
              .streamHtml(
                Request('GET', Uri.parse('http://localhost/stream')),
                resolveTimeout: const Duration(milliseconds: 50),
                onBoundary: (_) async {
                  await Future<void>.delayed(const Duration(milliseconds: 25));
                  return BoundaryResolution.inline(abandonedState.future);
                },
                onBoundaryFallback: (boundary, error, _) {
                  expect(boundary.name, equals('summary'));
                  expect(error, isA<TimeoutException>());
                  return RenderState.fromMap(const <String, Object?>{
                    'status': 'budget-fallback',
                  });
                },
              )
              .readAsString();
          expect(budgetHtml, contains('"status":"budget-fallback"'));
          expect(diagnostics.single, isA<WebUIBoundaryFallbackDiagnostic>());

          // Late rejection on abandoned future is swallowed cleanly.
          abandonedState.completeError(StateError('late orphan'));
          await Future<void>.delayed(const Duration(milliseconds: 20));

          // 1b. Async onBoundary itself times out before returning a Future-bearing
          //     BoundaryResolution; late inner Future rejection is swallowed cleanly.
          diagnostics.clear();
          final releaseLateOnBoundary = Completer<void>();
          final lateInnerAfterTimeout = Completer<RenderState>();
          final lateHandlerHtml = await d1
              .streamHtml(
                Request('GET', Uri.parse('http://localhost/stream')),
                resolveTimeout: const Duration(milliseconds: 25),
                onBoundary: (_) async {
                  await releaseLateOnBoundary.future;
                  return BoundaryResolution.defer(lateInnerAfterTimeout.future);
                },
                onBoundaryFallback: (_, error, _) {
                  expect(error, isA<TimeoutException>());
                  return RenderState.fromMap(const <String, Object?>{
                    'status': 'handler-timeout-fallback',
                  });
                },
              )
              .readAsString();
          expect(
            lateHandlerHtml,
            contains('"status":"handler-timeout-fallback"'),
          );
          expect(diagnostics.single, isA<WebUIBoundaryFallbackDiagnostic>());

          releaseLateOnBoundary.complete();
          await Future<void>.delayed(Duration.zero);
          lateInnerAfterTimeout.completeError(
            StateError('late inner rejection after onBoundary timeout'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));

          // 2. Parked deferred future rejects early while Phase 1 awaits a slow inline boundary:
          //    with onBoundaryFallback, recovers at body_end and skips updates!
          diagnostics.clear();
          var fallbackUpdatesSubscribed = false;
          final coldUpdates = Stream<RenderState>.multi((controller) {
            fallbackUpdatesSubscribed = true;
            controller.close();
          });
          final r2 = FakeWebUIRenderer(
            boundaries: const <BoundaryDescriptor>[
              BoundaryDescriptor(
                instanceId: 1,
                declarationId: 0,
                owner: 'index.html',
                name: 'parked-fail',
                key: NoBoundaryKey(),
                deferrable: true,
              ),
              BoundaryDescriptor(
                instanceId: 2,
                declarationId: 1,
                owner: 'index.html',
                name: 'slow-inline',
                key: NoBoundaryKey(),
                deferrable: true,
              ),
            ],
          );
          final d2 = createWebUIDeliveryForTesting(
            r2,
            sessionOpener: r2.sessionOpener,
            onStreamDiagnostic: diagnostics.add,
          );
          final parkedRecoveredHtml = await d2
              .streamHtml(
                Request('GET', Uri.parse('http://localhost/stream/defer')),
                onBoundary: (boundary) {
                  if (boundary.name == 'parked-fail') {
                    return BoundaryResolution.updatable(
                      Future<RenderState>.error(StateError('early boom')),
                      updates: coldUpdates,
                    );
                  }
                  return BoundaryResolution.inline(
                    Future<RenderState>.delayed(
                      const Duration(milliseconds: 40),
                      () => RenderState.fromMap(const <String, Object?>{
                        'inlineOk': true,
                      }),
                    ),
                  );
                },
                onBoundaryFallback: (boundary, error, _) => RenderState.fromMap(
                  <String, Object?>{'recovered': boundary.name},
                ),
              )
              .readAsString();

          expect(fallbackUpdatesSubscribed, isFalse);
          expect(parkedRecoveredHtml, contains('"inlineOk":true'));
          expect(
            parkedRecoveredHtml,
            contains(
              '<template for="wb1" data-boundary="parked-fail" '
              'data-mode="finalMode">',
            ),
          );
          expect(parkedRecoveredHtml, contains('"recovered":"parked-fail"'));
          expect(parkedRecoveredHtml, contains('<!-- [99,4,0,{}] -->'));
          expect(diagnostics.single, isA<WebUIBoundaryFallbackDiagnostic>());

          // 3. Without onBoundaryFallback, early parked rejection aborts Phase 1 IMMEDIATELY
          //    without waiting for a multi-second slow inline boundary!
          diagnostics.clear();
          final neverInline = Completer<RenderState>();
          final r3 = FakeWebUIRenderer(boundaries: r2.scriptedBoundaries);
          final d3 = createWebUIDeliveryForTesting(
            r3,
            sessionOpener: r3.sessionOpener,
            onStreamDiagnostic: diagnostics.add,
          );
          final sw = Stopwatch()..start();
          final truncatedHtml = await d3
              .streamHtml(
                Request('GET', Uri.parse('http://localhost/stream/defer')),
                resolveTimeout: const Duration(seconds: 10),
                onBoundary: (boundary) {
                  if (boundary.name == 'parked-fail') {
                    return BoundaryResolution.defer(
                      Future<RenderState>.error(
                        StateError('unhandled parked failure'),
                      ),
                    );
                  }
                  return BoundaryResolution.inline(neverInline.future);
                },
              )
              .readAsString()
              .timeout(const Duration(seconds: 2));
          sw.stop();

          expect(sw.elapsedMilliseconds, lessThan(1000));
          expect(truncatedHtml, isNot(contains('<!-- [99,4,0,{}] -->')));
          expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
          expect(r3.activeOpenSessions, equals(0));
        },
        (error, _) {
          unhandledZoneErrors.add(error);
        },
      );

      expect(unhandledZoneErrors, isEmpty);
    });

    test('multiplexes concurrent deferred updatable & updatableCurrent streams and demand-paces microtask Stream.fromIterable without premature FinalAdvance', () async {
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'live-cpu',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
          BoundaryDescriptor(
            instanceId: 2,
            declarationId: 1,
            owner: 'index.html',
            name: 'live-mem',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      final cpuUpdates = StreamController<RenderState>();
      final memUpdates = StreamController<RenderState>();

      final bodyFuture = delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            initialState: RenderState.fromMap(const <String, Object?>{
              'memInit': 32,
            }),
            onBoundary: (boundary) {
              if (boundary.name == 'live-cpu') {
                return BoundaryResolution.updatable(
                  RenderState.fromMap(const <String, Object?>{'cpu': 10}),
                  updates: cpuUpdates.stream,
                );
              }
              return BoundaryResolution.updatableCurrent(
                updates: memUpdates.stream,
              );
            },
          )
          .readAsString();

      await Future<void>.delayed(const Duration(milliseconds: 20));
      // Interleave updates across both open boundaries at body_end!
      cpuUpdates.add(RenderState.fromMap(const <String, Object?>{'cpu': 20}));
      memUpdates.add(RenderState.fromMap(const <String, Object?>{'mem': 48}));
      cpuUpdates.add(RenderState.fromMap(const <String, Object?>{'cpu': 30}));
      await cpuUpdates.close();
      memUpdates.add(RenderState.fromMap(const <String, Object?>{'mem': 64}));
      await memUpdates.close();

      final interleavedHtml = await bodyFuture;
      expect(
        interleavedHtml,
        contains(
          '<template for="wb1" data-boundary="live-cpu" data-mode="updatable">',
        ),
      );
      expect(
        interleavedHtml,
        contains(
          '<template for="wb2" data-boundary="live-mem" '
          'data-current="true" data-mode="updatable">',
        ),
      );
      expect(interleavedHtml, contains('data-target="1">{"cpu":20}'));
      expect(interleavedHtml, contains('data-target="2">{"mem":48}'));
      expect(interleavedHtml, contains('data-target="1">{"cpu":30}'));
      expect(interleavedHtml, contains('data-target="2">{"mem":64}'));
      expect(interleavedHtml, contains('<!-- [99,4,0,{}] -->'));

      // Microtask-speed Stream.fromIterable demand pacing: every event flushes before FinalAdvance!
      final burstRenderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'burst',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final burstDelivery = createWebUIDeliveryForTesting(
        burstRenderer,
        sessionOpener: burstRenderer.sessionOpener,
      );
      final generatorEventsEmitted = <int>[];
      Stream<RenderState> pacedGenerator() async* {
        for (var i = 1; i <= 5; i++) {
          generatorEventsEmitted.add(i);
          yield RenderState.fromMap(<String, Object?>{'tick': i});
        }
      }

      final burstHtml = await burstDelivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            onBoundary: (_) => BoundaryResolution.updatable(
              RenderState.fromMap(const <String, Object?>{'tick': 0}),
              updates: pacedGenerator(),
            ),
          )
          .readAsString();

      expect(generatorEventsEmitted, equals(const <int>[1, 2, 3, 4, 5]));
      for (var i = 1; i <= 5; i++) {
        expect(burstHtml, contains('data-target="1">{"tick":$i}'));
      }
      expect(burstHtml.indexOf('<!-- [99,4,0,{}] -->'), greaterThan(0));
    });

    test('counts 128-updatable cap at commit time (ignoring fallback slots) and auto-downgrades 129th without subscribing updates', () async {
      // 130 boundaries: slot 1 (inline) fails pre-commit and falls back (consumes 0 permits),
      // slots 2..65 (inline, 64 permits) and slots 66..129 (deferred, 64 permits) commit as updatable,
      // slot 130 (deferred, 129th updatable commit) -> downgraded to finalMode, cold updates unsubscribed!
      final boundaries = List<BoundaryDescriptor>.generate(
        130,
        (index) => BoundaryDescriptor(
          instanceId: index + 1,
          declarationId: 0,
          owner: 'index.html',
          name: 'slot-${index + 1}',
          key: NumberBoundaryKey(index.toDouble()),
          deferrable: index + 1 >= 66,
        ),
      );
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer(boundaries: boundaries);
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: diagnostics.add,
      );

      var slot130Subscribed = false;
      final slot130ColdUpdates = Stream<RenderState>.multi((controller) {
        slot130Subscribed = true;
        controller.close();
      });

      final html = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            onBoundary: (boundary) {
              if (boundary.instanceId == 1) {
                return BoundaryResolution.updatable(
                  Future<RenderState>.error(StateError('slot 1 pre-commit')),
                  updates: const Stream<RenderState>.empty(),
                );
              }
              if (boundary.instanceId == 130) {
                return BoundaryResolution.updatable(
                  RenderState.fromMap(const <String, Object?>{'n': 130}),
                  updates: slot130ColdUpdates,
                );
              }
              return BoundaryResolution.updatable(
                RenderState.fromMap(<String, Object?>{
                  'n': boundary.instanceId,
                }),
                updates: boundary.instanceId == 2
                    ? Stream<RenderState>.fromIterable(<RenderState>[
                        RenderState.fromMap(const <String, Object?>{
                          'patched': 2,
                        }),
                      ])
                    : const Stream<RenderState>.empty(),
                defer: boundary.deferrable,
              );
            },
            onBoundaryFallback: (_, _, _) =>
                RenderState.fromMap(const <String, Object?>{'fb': 1}),
          )
          .readAsString();

      expect(slot130Subscribed, isFalse);
      expect(html, contains('"patched":2'));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
      expect(
        diagnostics
            .whereType<WebUIBoundaryFallbackDiagnostic>()
            .single
            .boundary
            .instanceId,
        equals(1),
      );
      final downgraded = diagnostics
          .whereType<WebUIUpdatableCapDowngradedDiagnostic>()
          .single;
      expect(downgraded.boundary.instanceId, equals(130));
      expect(downgraded.cap, equals(128));
    });

    test('propagates pause, resume, write-stall eviction, and client disconnect to active updates subscriptions and preserves captured Zone', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final observedZones = <String?>[];
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'live-feed',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: (d) {
          diagnostics.add(d);
          observedZones.add(Zone.current[#traceId] as String?);
        },
      );

      // 1. Pause -> Resume -> Complete propagates to upstream updates controller & preserves Zone.
      var upstreamPausedCount = 0;
      var upstreamResumedCount = 0;
      late final StreamController<RenderState> prUpstream;
      prUpstream = StreamController<RenderState>(
        onPause: () => upstreamPausedCount++,
        onResume: () => upstreamResumedCount++,
      );

      final prRes = runZoned(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream/defer')),
          maxPauseDuration: const Duration(seconds: 5),
          onBoundary: (_) {
            observedZones.add(Zone.current[#traceId] as String?);
            return BoundaryResolution.updatable(
              RenderState.fromMap(const <String, Object?>{'v': 0}),
              updates: prUpstream.stream.map((event) {
                observedZones.add(Zone.current[#traceId] as String?);
                return event;
              }),
            );
          },
        ),
        zoneValues: const <Object, Object>{#traceId: 'span-live'},
      );

      final templateFlushed = Completer<void>();
      final prDone = Completer<void>();
      final prChunks = StringBuffer();
      late final StreamSubscription<String> prSub;
      prSub = prRes.read().transform(utf8.decoder).listen((chunk) {
        prChunks.write(chunk);
        if (prChunks.toString().contains('<template for="wb1"') &&
            !templateFlushed.isCompleted) {
          templateFlushed.complete();
        }
      }, onDone: prDone.complete);
      addTearDown(prSub.cancel);

      await templateFlushed.future;
      prSub.pause();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(upstreamPausedCount, greaterThanOrEqualTo(1));

      prUpstream.add(RenderState.fromMap(const <String, Object?>{'v': 1}));
      prSub.resume();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(upstreamResumedCount, greaterThanOrEqualTo(1));
      await prUpstream.close();
      await prDone.future;

      expect(prChunks.toString(), contains('data-target="1">{"v":1}'));
      expect(observedZones, equals(const <String?>['span-live', 'span-live']));
      expect(diagnostics, isEmpty);

      // 2. Write-stall eviction cancels upstream updates subscription and frees WebUIStreamLimiter!
      var stallUpstreamCancelled = false;
      final stallUpstream = StreamController<RenderState>(
        onCancel: () {
          stallUpstreamCancelled = true;
        },
      );
      addTearDown(stallUpstream.close);
      final limiter = WebUIStreamLimiter(maxConcurrentStreams: 1);
      final limitedHandler = const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              maxPauseDuration: const Duration(milliseconds: 45),
              onBoundary: (_) => BoundaryResolution.updatable(
                const RenderState.empty(),
                updates: stallUpstream.stream,
              ),
            ),
          );

      final stallRes = await limitedHandler(
        Request('GET', Uri.parse('http://localhost/stream/defer')),
      );
      expect(limiter.activeStreams, equals(1));
      late final StreamSubscription<List<int>> stallSub;
      stallSub = stallRes.read().listen((chunk) {
        if (utf8.decode(chunk).contains('<template for="wb1"')) {
          stallSub.pause();
        }
      });
      addTearDown(stallSub.cancel);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(stallUpstreamCancelled, isTrue);
      expect(renderer.activeOpenSessions, equals(0));
      expect(limiter.activeStreams, equals(0));
      expect(diagnostics.single, isA<WebUIWriteStallTimeoutDiagnostic>());
      await stallSub.cancel();

      // 2b. Final-chunk write stall while controller.close() is draining still
      //     evicts after maxPauseDuration and releases WebUIStreamLimiter!
      diagnostics.clear();
      final finalChunkLimiter = WebUIStreamLimiter(maxConcurrentStreams: 1);
      final finalChunkLimitedHandler = const Pipeline()
          .addMiddleware(finalChunkLimiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              maxPauseDuration: const Duration(milliseconds: 45),
              onBoundary: (_) =>
                  const BoundaryResolution.inline(RenderState.empty()),
            ),
          );

      final finalStallRes = await finalChunkLimitedHandler(
        Request('GET', Uri.parse('http://localhost/stream')),
      );
      expect(finalChunkLimiter.activeStreams, equals(1));
      late final StreamSubscription<List<int>> finalStallSub;
      finalStallSub = finalStallRes.read().listen((chunk) {
        if (utf8.decode(chunk).contains('<!-- [99,4,0,{}] -->')) {
          finalStallSub.pause();
        }
      });
      addTearDown(finalStallSub.cancel);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(renderer.activeOpenSessions, equals(0));
      expect(finalChunkLimiter.activeStreams, equals(0));
      expect(diagnostics.single, isA<WebUIWriteStallTimeoutDiagnostic>());

      final nextAdmittedRes = await finalChunkLimitedHandler(
        Request('GET', Uri.parse('http://localhost/stream')),
      );
      expect(nextAdmittedRes.statusCode, equals(200));
      expect(
        await nextAdmittedRes.readAsString(),
        contains('<!-- [99,4,0,{}] -->'),
      );
      expect(finalChunkLimiter.activeStreams, equals(0));
      await finalStallSub.cancel();

      // 3. Client disconnect cancels active updates subscription and emits WebUIClientDisconnectedDiagnostic.
      diagnostics.clear();
      var disconnectUpstreamCancelled = false;
      final disconnectUpstream = StreamController<RenderState>(
        onCancel: () {
          disconnectUpstreamCancelled = true;
        },
      );
      addTearDown(disconnectUpstream.close);
      final dcRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream/defer')),
        onBoundary: (_) => BoundaryResolution.updatable(
          const RenderState.empty(),
          updates: disconnectUpstream.stream,
        ),
      );
      final dcReady = Completer<void>();
      final dcSub = dcRes.read().transform(utf8.decoder).listen((chunk) {
        if (chunk.contains('<template for="wb1"') && !dcReady.isCompleted) {
          dcReady.complete();
        }
      });
      await dcReady.future;
      await dcSub.cancel();
      expect(disconnectUpstreamCancelled, isTrue);
      expect(renderer.activeOpenSessions, equals(0));
      expect(diagnostics.single, isA<WebUIClientDisconnectedDiagnostic>());
    });

    test('fails closed without terminal record on post-commit updates stream error or native session exception', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer(
        boundaries: const <BoundaryDescriptor>[
          BoundaryDescriptor(
            instanceId: 1,
            declarationId: 0,
            owner: 'index.html',
            name: 'live-slot',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: diagnostics.add,
      );

      // 1. Post-commit updates stream error bypasses onBoundaryFallback and truncates fail-closed.
      var fallbackCalled = false;
      Stream<RenderState> failingUpdates() async* {
        yield RenderState.fromMap(const <String, Object?>{'tick': 1});
        throw StateError('mid-stream feed failure');
      }

      final postCommitHtml = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            onBoundary: (_) => BoundaryResolution.updatable(
              RenderState.fromMap(const <String, Object?>{'tick': 0}),
              updates: failingUpdates(),
            ),
            onBoundaryFallback: (_, _, _) {
              fallbackCalled = true;
              return const RenderState.empty();
            },
          )
          .readAsString();

      expect(fallbackCalled, isFalse);
      expect(postCommitHtml, contains('data-target="1">{"tick":1}'));
      expect(postCommitHtml, isNot(contains('<!-- [99,4,0,{}] -->')));
      expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
      expect(renderer.activeOpenSessions, equals(0));

      // 2. Native session.update exception truncates fail-closed.
      diagnostics.clear();
      renderer.throwOnSessionUpdate = const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'simulated update failure',
      );
      final updateErrHtml = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            onBoundary: (_) => BoundaryResolution.updatable(
              const RenderState.empty(),
              updates: Stream<RenderState>.fromIterable(<RenderState>[
                RenderState.fromMap(const <String, Object?>{'bad': 1}),
              ]),
            ),
          )
          .readAsString();

      expect(updateErrHtml, isNot(contains('<!-- [99,4,0,{}] -->')));
      expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
      expect(renderer.activeOpenSessions, equals(0));

      // 3. Native session.resume exception bypasses onBoundaryFallback and truncates fail-closed.
      diagnostics.clear();
      renderer.throwOnSessionUpdate = null;
      renderer.throwOnResumeByInstanceId[1] = const WebUIException(
        operation: 'webui_streaming_session_resume',
        message: 'simulated resume failure',
      );
      final resumeErrHtml = await delivery
          .streamHtml(
            Request('GET', Uri.parse('http://localhost/stream/defer')),
            onBoundary: (_) =>
                const BoundaryResolution.inline(RenderState.empty()),
            onBoundaryFallback: (_, _, _) {
              fallbackCalled = true;
              return const RenderState.empty();
            },
          )
          .readAsString();

      expect(fallbackCalled, isFalse);
      expect(resumeErrHtml, isNot(contains('<!-- [99,4,0,{}] -->')));
      expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
      expect(renderer.activeOpenSessions, equals(0));
    });
  });
}
