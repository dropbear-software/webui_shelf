import 'dart:async';

import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/src/delivery.dart'
    show createWebUIDeliveryForTesting;
import 'package:webui_shelf/webui_shelf.dart';

import 'support/fake_renderer.dart';

void main() {
  group('WebUIStreamLimiter', () {
    test('validates constructor invariants synchronously', () {
      expect(
        () => WebUIStreamLimiter(maxConcurrentStreams: 0),
        throwsArgumentError,
      );
      expect(
        () => WebUIStreamLimiter(unsubscribedReservationExpiry: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => WebUIStreamLimiter(retryAfterSeconds: 0),
        throwsArgumentError,
      );
    });

    test(
      'sheds burst streaming requests beyond maxConcurrentStreams with 503',
      () async {
        final renderer = FakeWebUIRenderer();
        final delivery = createWebUIDeliveryForTesting(
          renderer,
          sessionOpener: renderer.sessionOpener,
        );
        final limiter = WebUIStreamLimiter(
          maxConcurrentStreams: 8,
          retryAfterSeconds: 3,
        );
        final gate = Completer<void>();

        final handler = const Pipeline()
            .addMiddleware(limiter.middleware)
            .addHandler(
              (req) => delivery.streamHtml(
                req,
                onBoundary: (_) async {
                  await gate.future;
                  return BoundaryResolution.inline(
                    RenderState.fromMap(const <String, Object?>{'ok': true}),
                  );
                },
              ),
            );

        final responses = await Future.wait<Response>(
          List<Future<Response>>.generate(20, (index) async {
            final headers = index.isEven
                ? const <String, String>{'Accept': 'text/html'}
                : const <String, String>{'Accept': 'application/json'};
            // Note: partial Accept short-circuits in streamHtml when admitted,
            // so use text/html for the first 10 and test JSON 503 among shed requests.
            final reqHeaders = index < 10
                ? const <String, String>{'Accept': 'text/html'}
                : headers;
            return await handler(
              Request(
                'GET',
                Uri.parse('http://localhost/stream'),
                headers: reqHeaders,
              ),
            );
          }),
        );

        final okResponses = responses
            .where((r) => r.statusCode == 200)
            .toList(growable: false);
        final shedResponses = responses
            .where((r) => r.statusCode == 503)
            .toList(growable: false);

        expect(okResponses.length, equals(8));
        expect(shedResponses.length, equals(12));
        expect(limiter.activeStreams, equals(8));
        expect(limiter.peakActiveStreams, equals(8));
        expect(limiter.rejected503Count, equals(12));

        // Verify 503 plain-text vs JSON formatting and Retry-After header.
        final plain503 = shedResponses.firstWhere(
          (r) => r.headers['Content-Type']!.startsWith('text/plain'),
        );
        expect(plain503.headers['Retry-After'], equals('3'));
        expect(plain503.headers['Cache-Control'], equals('no-store'));
        expect(plain503.headers['X-Content-Type-Options'], equals('nosniff'));
        expect(await plain503.readAsString(), equals('Service Unavailable'));

        final json503 = shedResponses.firstWhere(
          (r) => r.headers['Content-Type'] == webuiJsonContentType,
        );
        expect(
          await json503.readAsString(),
          equals('{"error":"service unavailable"}'),
        );

        // Start listening to all 8 admitted streams, then release gate.
        final bodyFutures = okResponses
            .map((r) => r.readAsString())
            .toList(growable: false);
        gate.complete();
        final bodies = await Future.wait(bodyFutures);
        for (final body in bodies) {
          expect(body, contains('"ok":true'));
        }

        expect(limiter.activeStreams, equals(0));
        expect(limiter.peakActiveStreams, equals(8));
        expect(renderer.activeOpenSessions, equals(0));
      },
    );

    test('holds permit across deferred out-of-order and concurrent updatable streams until terminal completion', () async {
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
            name: 'live-cpu',
            key: NoBoundaryKey(),
            deferrable: true,
          ),
        ],
      );
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );
      final limiter = WebUIStreamLimiter(maxConcurrentStreams: 1);

      final slowCompleter = Completer<RenderState>();
      final liveUpdatesController = StreamController<RenderState>();

      final handler = const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              onBoundary: (boundary) {
                if (boundary.name == 'slow-report') {
                  return BoundaryResolution.defer(slowCompleter.future);
                }
                return BoundaryResolution.updatable(
                  RenderState.fromMap(const <String, Object?>{'cpu': 10}),
                  updates: liveUpdatesController.stream,
                );
              },
            ),
          );

      final response = await handler(
        Request('GET', Uri.parse('http://localhost/stream/defer')),
      );
      expect(response.statusCode, equals(200));
      expect(limiter.activeStreams, equals(1));

      // Second concurrent request is shed while Phase 2 is active.
      final bodyFuture = response.readAsString();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final shedRes = await handler(
        Request('GET', Uri.parse('http://localhost/stream/defer')),
      );
      expect(shedRes.statusCode, equals(503));
      expect(limiter.activeStreams, equals(1));

      // Deferred report finishes, but live updates stream is still open -> permit still held!
      slowCompleter.complete(
        RenderState.fromMap(const <String, Object?>{'report': 'ready'}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(limiter.activeStreams, equals(1));

      // Emit one live update and close updates stream -> stream completes and releases permit!
      liveUpdatesController.add(
        RenderState.fromMap(const <String, Object?>{'cpu': 45}),
      );
      await liveUpdatesController.close();
      final html = await bodyFuture;

      expect(html, contains('"report":"ready"'));
      expect(html, contains('"cpu":45'));
      expect(html, contains('<!-- [99,4,0,{}] -->'));
      expect(limiter.activeStreams, equals(0));
      expect(renderer.activeOpenSessions, equals(0));
    });

    test('passes buffered 200 OK responses, HEAD, 404, and thrown errors through releasing slots immediately', () async {
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );
      final limiter = WebUIStreamLimiter(maxConcurrentStreams: 2);

      final bufferedHandler = const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler((req) {
            if (req.url.path == 'boom') {
              throw StateError('handler boom');
            }
            if (req.url.path == 'missing') {
              return Response.notFound('missing');
            }
            return delivery.render(
              req,
              state: RenderState.fromMap(const <String, Object?>{
                'title': 'Buffered',
              }),
            );
          });

      // Buffered 200 OK response retains Content-Length and holds 0 slots!
      final bufferedRes = await bufferedHandler(
        Request('GET', Uri.parse('http://localhost/')),
      );
      expect(bufferedRes.statusCode, equals(200));
      expect(bufferedRes.contentLength, greaterThan(20));
      expect(limiter.activeStreams, equals(0));
      expect(await bufferedRes.readAsString(), contains('Buffered'));

      // HEAD bypasses slot reservation completely.
      final headRes = await bufferedHandler(
        Request('HEAD', Uri.parse('http://localhost/')),
      );
      expect(headRes.statusCode, equals(200));
      expect(limiter.activeStreams, equals(0));

      // Non-200 releases slot immediately.
      final missingRes = await bufferedHandler(
        Request('GET', Uri.parse('http://localhost/missing')),
      );
      expect(missingRes.statusCode, equals(404));
      expect(limiter.activeStreams, equals(0));

      // Thrown handler exception releases slot immediately.
      await expectLater(
        () =>
            bufferedHandler(Request('GET', Uri.parse('http://localhost/boom'))),
        throwsStateError,
      );
      expect(limiter.activeStreams, equals(0));
    });

    test('reclaims unsubscribed reservation after expiry and fails closed on late listen', () async {
      final renderer = FakeWebUIRenderer();
      final delivery = createWebUIDeliveryForTesting(
        renderer,
        sessionOpener: renderer.sessionOpener,
      );
      final limiter = WebUIStreamLimiter(
        maxConcurrentStreams: 1,
        unsubscribedReservationExpiry: const Duration(milliseconds: 40),
      );

      final handler = const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              onBoundary: (_) =>
                  const BoundaryResolution.inline(RenderState.empty()),
            ),
          );

      final abandonedResponse = await handler(
        Request('GET', Uri.parse('http://localhost/stream')),
      );
      expect(limiter.activeStreams, equals(1));
      expect(renderer.openStreamCalls, equals(0));

      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(limiter.activeStreams, equals(0));
      expect(renderer.openStreamCalls, equals(0));

      // Late subscriber after reservation expiry must fail closed with 0 upstream listens.
      final lateBody = await abandonedResponse.readAsString();
      expect(lateBody, isEmpty);
      expect(renderer.openStreamCalls, equals(0));
      expect(limiter.activeStreams, equals(0));
    });
  });
}
