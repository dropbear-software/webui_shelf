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
  group('Progressive <boundary> streaming (streamHtml & streamSession)', () {
    test('allocates zero native sessions before onListen and short-circuits HEAD, POST, and partial Accept', () async {
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );

      // Unsubscribed GET responses allocate zero sessions.
      final unsubscribedHtml = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        onBoundary: (_) => const RenderState.empty(),
      );
      final unsubscribedSession = delivery.streamSession(
        Request('GET', Uri.parse('http://localhost/stream/live')),
        drive: (_) async {},
      );
      expect(unsubscribedHtml.statusCode, equals(200));
      expect(unsubscribedSession.statusCode, equals(200));
      expect(renderer.openStreamCalls, equals(0));
      expect(renderer.activeOpenSessions, equals(0));

      // HEAD omits Content-Length and matches GET headers without opening a stream.
      final headRes = delivery.streamHtml(
        Request('HEAD', Uri.parse('http://localhost/stream')),
        cacheControl: 'private, no-store',
        headers: const <String, String>{'Vary': 'Origin', 'X-Trace': '123'},
        onBoundary: (_) => const RenderState.empty(),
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
          return const RenderState.empty();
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
      final postRes = delivery.streamSession(
        Request('POST', Uri.parse('http://localhost/stream')),
        drive: (_) async {},
      );
      expect(postRes.statusCode, equals(405));
      expect(postRes.headers['Allow'], equals('GET, HEAD'));

      // Validation & basePath mismatch checks.
      expect(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream')),
          resolveTimeout: Duration.zero,
          onBoundary: (_) => const RenderState.empty(),
        ),
        throwsArgumentError,
      );
      expect(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream')),
          maxPauseDuration: Duration.zero,
          onBoundary: (_) => const RenderState.empty(),
        ),
        throwsArgumentError,
      );
      final baseDelivery = WebUIDelivery(renderer, basePath: '/app');
      final mismatchStream = baseDelivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/other')),
        onBoundary: (_) => const RenderState.empty(),
      );
      expect(mismatchStream.statusCode, equals(404));
    });

    test('streamHtml handles pause/resume, write-stall eviction, and client disconnect', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer();
      final delivery = WebUIDelivery(
        renderer,
        onStreamDiagnostic: diagnostics.add,
      );

      // 1. Pause then resume completes normally.
      final pauseResumeRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        maxPauseDuration: const Duration(seconds: 5),
        onBoundary: (_) async =>
            RenderState.fromMap(const <String, Object?>{'resumed': true}),
      );
      final chunks = <int>[];
      final done = Completer<void>();
      late final StreamSubscription<List<int>> prSub;
      prSub = pauseResumeRes.read().listen((chunk) {
        chunks.addAll(chunk);
        prSub.pause();
        Future<void>.delayed(const Duration(milliseconds: 20), prSub.resume);
      }, onDone: done.complete);
      addTearDown(prSub.cancel);
      await done.future;
      expect(utf8.decode(chunks), contains('"resumed":true'));
      expect(diagnostics, isEmpty);

      // 2. Write-stall timeout on streamHtml.
      final stallRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        maxPauseDuration: const Duration(milliseconds: 40),
        onBoundary: (_) async {
          await Future<void>.delayed(const Duration(seconds: 2));
          return const RenderState.empty();
        },
      );
      late final StreamSubscription<List<int>> stallSub;
      stallSub = stallRes.read().listen((_) {
        stallSub.pause();
      });
      addTearDown(stallSub.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(diagnostics.single, isA<WebUIWriteStallTimeoutDiagnostic>());
      await stallSub.cancel();

      // 3. Mid-stream client disconnect on streamHtml.
      diagnostics.clear();
      final hold = Completer<RenderState>();
      final cancelRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        onBoundary: (_) => hold.future,
      );
      final firstSeen = Completer<void>();
      final cancelSub = cancelRes.read().listen((_) {
        if (!firstSeen.isCompleted) {
          firstSeen.complete();
        }
      });
      await firstSeen.future;
      await cancelSub.cancel();
      expect(diagnostics.single, isA<WebUIClientDisconnectedDiagnostic>());
    });

    test('flushes initial HTML shell immediately over shelf_io while boundary is pending', () async {
      final renderer = FakeWebUIRenderer();
      final delivery = WebUIDelivery(renderer);
      final boundaryGate = Completer<RenderState>();

      final server = await shelf_io.serve(
        (req) => delivery.streamHtml(
          req,
          initialState: RenderState.fromMap(const <String, Object?>{
            'shell': 'ready',
          }),
          onBoundary: (_) => boundaryGate.future,
        ),
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => server.close(force: true));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/stream'),
      );
      final response = await request.close();
      expect(response.statusCode, equals(200));

      final firstChunkCompleter = Completer<String>();
      final allChunks = StringBuffer();
      late final StreamSubscription<String> sub;
      sub = response.transform(utf8.decoder).listen((chunk) {
        allChunks.write(chunk);
        if (!firstChunkCompleter.isCompleted) {
          firstChunkCompleter.complete(chunk);
        }
      });
      addTearDown(sub.cancel);

      final firstChunk = await firstChunkCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      expect(firstChunk, contains('"shell":"ready"'));
      expect(boundaryGate.isCompleted, isFalse);

      boundaryGate.complete(
        RenderState.fromMap(const <String, Object?>{'metric': 42}),
      );
      await sub.asFuture<void>();
      expect(allChunks.toString(), contains('"metric":42'));
      expect(allChunks.toString(), contains('<!-- [1,4,0,{}] -->'));
      expect(renderer.activeOpenSessions, equals(0));
    });

    test('preserves captured Zone across onBoundary, onBoundaryFallback, drive, and onStreamDiagnostic', () async {
      final renderer = FakeWebUIRenderer();
      final observedZones = <String?>[];
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: (_) {
          observedZones.add(Zone.current[#traceId] as String?);
        },
      );

      final tier1Response = runZoned(
        () => delivery.streamHtml(
          Request('GET', Uri.parse('http://localhost/stream')),
          onBoundary: (_) async {
            observedZones.add(Zone.current[#traceId] as String?);
            throw StateError('trigger fallback');
          },
          onBoundaryFallback: (_, _, _) {
            observedZones.add(Zone.current[#traceId] as String?);
            return RenderState.fromMap(const <String, Object?>{'fb': true});
          },
        ),
        zoneValues: const <Object, Object>{#traceId: 'span-tier1'},
      );
      // Read outside the zone to prove Zone.current was captured at handler call time.
      final tier1Html = await tier1Response.readAsString();
      expect(tier1Html, contains('"fb":true'));
      expect(
        observedZones,
        equals(const <String?>['span-tier1', 'span-tier1', 'span-tier1']),
      );

      observedZones.clear();
      final tier2Response = runZoned(
        () => delivery.streamSession(
          Request('GET', Uri.parse('http://localhost/stream/live')),
          drive: (controller) async {
            observedZones.add(Zone.current[#traceId] as String?);
            // Intentionally return early before isDone to trigger diagnostic in zone.
          },
        ),
        zoneValues: const <Object, Object>{#traceId: 'span-tier2'},
      );
      await tier2Response.readAsString();
      expect(
        observedZones,
        equals(const <String?>['span-tier2', 'span-tier2']),
      );
    });

    test('handles resolveTimeout + onBoundaryFallback, suppresses abandoned errors, and truncates without fallback', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer();
      final delivery = WebUIDelivery(
        renderer,
        onStreamDiagnostic: diagnostics.add,
      );

      final abandonedCompleter = Completer<RenderState>();
      final recoveredRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        resolveTimeout: const Duration(milliseconds: 30),
        onBoundary: (_) => abandonedCompleter.future,
        onBoundaryFallback: (boundary, error, _) {
          expect(boundary.name, equals('summary'));
          expect(error, isA<TimeoutException>());
          return RenderState.fromMap(const <String, Object?>{
            'status': 'degraded',
          });
        },
      );

      final recoveredBody = await recoveredRes.readAsString();
      expect(recoveredBody, contains('"status":"degraded"'));
      expect(diagnostics.single, isA<WebUIBoundaryFallbackDiagnostic>());

      // Late error on abandoned future must be swallowed without unhandled Zone crash.
      abandonedCompleter.completeError(StateError('late orphaned failure'));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Without fallback, error emits WebUIFatalTruncationDiagnostic and truncates cleanly without trailing <!-- error --> comment.
      diagnostics.clear();
      final truncatedRes = delivery.streamHtml(
        Request('GET', Uri.parse('http://localhost/stream')),
        onBoundary: (_) async =>
            throw const WebUIException(operation: 'test_op', message: 'boom'),
      );
      final truncatedBody = await truncatedRes.readAsString();
      expect(truncatedBody, startsWith('<!doctype html>'));
      expect(truncatedBody, isNot(contains('<!-- [1,4,0,{}] -->')));
      expect(truncatedBody, isNot(contains('render error')));
      expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
    });

    test('streamSession supports resumeUpdatable, slot.update, uniform 129th downgrade, and post-done no-op', () async {
      final boundaries130 = List<BoundaryDescriptor>.generate(
        130,
        (i) => BoundaryDescriptor(
          instanceId: i + 1,
          declarationId: 0,
          owner: 'stream-page',
          name: 'slot-${i + 1}',
          key: NumberBoundaryKey(i.toDouble()),
        ),
      );
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer(boundaries: boundaries130);
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: diagnostics.add,
      );

      WebUIUpdatableSlot? firstSlot;
      WebUIUpdatableSlot? slot129;
      var iterations = 0;

      final res = delivery.streamSession(
        Request('GET', Uri.parse('http://localhost/stream/live')),
        drive: (controller) async {
          while (!controller.isDone && controller.pendingBoundary != null) {
            iterations++;
            final current = controller.pendingBoundary!;
            if (current.instanceId == 130) {
              await controller.resumeFinal(
                RenderState.fromMap(const <String, Object?>{'final': 130}),
              );
              continue;
            }

            final slot = await controller.resumeUpdatable(
              RenderState.fromMap(<String, Object?>{'n': current.instanceId}),
            );
            if (current.instanceId == 1) {
              firstSlot = slot;
              expect(slot, isNotNull);
              expect(slot!.isActive, isTrue);
              final updated = await slot.update(
                RenderState.fromMap(const <String, Object?>{'patched': true}),
              );
              expect(updated, isTrue);
            } else if (current.instanceId == 129) {
              slot129 = slot;
            }

            // Uniform advance() across both 1..128 updatable slots AND 129th auto-downgraded slot!
            await controller.advance();
          }
          expect(controller.isDone, isTrue);
          expect(controller.committedUpdatableCount, equals(128));
          expect(firstSlot!.isActive, isFalse);
          // Post-completion slot.update is a safe no-op returning false (0 FFI calls).
          expect(
            await firstSlot!.update(
              RenderState.fromMap(const <String, Object?>{'late': true}),
            ),
            isFalse,
          );
        },
      );

      final html = await res.readAsString();
      expect(iterations, equals(130));
      expect(slot129, isNull);
      expect(html, contains('"patched":true'));
      expect(html, contains('data-id="129" data-mode="finalMode"'));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
      expect(
        diagnostics.whereType<WebUIUpdatableCapDowngradedDiagnostic>().length,
        equals(1),
      );
      final fakeSession = renderer.createdSessions.single;
      expect(
        fakeSession.resumeCalls[128],
        equals((129, BoundaryMode.finalMode)),
      );
      expect(fakeSession.updateCalls.length, equals(1));
      expect(renderer.activeOpenSessions, equals(0));
    });

    test('releases WebUIStreamLimiter slot immediately when paused beyond maxPauseDuration', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: diagnostics.add,
      );
      final limiter = WebUIStreamLimiter(maxConcurrentStreams: 1);

      final handler = const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamSession(
              req,
              maxPauseDuration: const Duration(milliseconds: 50),
              drive: (controller) async {
                final slot = await controller.resumeUpdatable(
                  const RenderState.empty(),
                );
                await controller.cancelled;
                expect(await slot!.update(const RenderState.empty()), isFalse);
              },
            ),
          );

      final response = await handler(
        Request('GET', Uri.parse('http://localhost/stream/live')),
      );
      expect(limiter.activeStreams, equals(1));

      late final StreamSubscription<List<int>> sub;
      sub = response.read().listen((_) {
        // Pause immediately after receiving initial shell bytes (slow-loris stall).
        sub.pause();
      });

      await Future<void>.delayed(const Duration(milliseconds: 120));

      // Even while downstream subscription remains paused, session & limiter slot are freed!
      expect(renderer.activeOpenSessions, equals(0));
      expect(limiter.activeStreams, equals(0));
      expect(diagnostics.single, isA<WebUIWriteStallTimeoutDiagnostic>());
      await sub.cancel();
    });

    test('emits WebUIClientDisconnectedDiagnostic on mid-stream disconnect and WebUIFatalTruncationDiagnostic on slot.update FFI error', () async {
      final diagnostics = <WebUIStreamDiagnostic>[];
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
        onStreamDiagnostic: diagnostics.add,
      );

      // 1. Mid-stream client disconnect.
      final hold = Completer<void>();
      final disconnectRes = delivery.streamSession(
        Request('GET', Uri.parse('http://localhost/stream/live')),
        drive: (controller) async {
          await Future.any(<Future<void>>[hold.future, controller.cancelled]);
        },
      );
      final firstChunk = Completer<void>();
      final sub = disconnectRes.read().listen((_) {
        if (!firstChunk.isCompleted) {
          firstChunk.complete();
        }
      });
      await firstChunk.future;
      await sub.cancel();
      expect(renderer.activeOpenSessions, equals(0));
      expect(diagnostics.single, isA<WebUIClientDisconnectedDiagnostic>());

      // 2. Injected WebUIException inside slot.update truncates cleanly.
      diagnostics.clear();
      renderer.throwOnSessionUpdate = const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'simulated update failure',
      );
      final fatalRes = delivery.streamSession(
        Request('GET', Uri.parse('http://localhost/stream/live')),
        drive: (controller) async {
          final slot = await controller.resumeUpdatable(
            const RenderState.empty(),
          );
          await slot!.update(
            RenderState.fromMap(const <String, Object?>{'bad': 1}),
          );
        },
      );
      final fatalHtml = await fatalRes.readAsString();
      expect(fatalHtml, isNot(contains('<!-- [99,4,0,{}] -->')));
      expect(fatalHtml, isNot(contains('<!-- webui:')));
      expect(renderer.activeOpenSessions, equals(0));
      expect(diagnostics.single, isA<WebUIFatalTruncationDiagnostic>());
    });
  });
}
