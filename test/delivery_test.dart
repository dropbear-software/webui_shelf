import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/webui_shelf.dart';

import 'support/fake_renderer.dart';

void main() {
  group('WebUIDelivery buffered SSR & partial negotiation', () {
    late FakeWebUIRenderer renderer;
    late WebUIDelivery delivery;

    setUp(() {
      renderer = FakeWebUIRenderer();
      delivery = WebUIDelivery(renderer);
    });

    test('re-exports consumer value types, v3.6.0 SDK version, and BoundaryResolution subtypes from webui_shelf.dart', () {
      expect(delivery.renderer, same(renderer));
      expect(webuiSdkVersion, equals('3.6.0'));
      expect(
        webuiDeliveryRequestHeaders,
        equals(const <String>[
          'X-WebUI-Inventory',
          'X-WebUI-Style-Inventory',
          'X-WebUI-Build',
        ]),
      );
      expect(
        const HydrationPlugin.webui(),
        equals(const HydrationPlugin.webui()),
      );
      expect(const NoBoundaryKey(), isA<BoundaryKey>());
      expect(const StringBoundaryKey('k'), isA<BoundaryKey>());
      expect(const NumberBoundaryKey(1), isA<BoundaryKey>());

      const descriptor = BoundaryDescriptor(
        instanceId: 7,
        declarationId: 2,
        owner: 'index.html',
        name: 'slow-report',
        key: NoBoundaryKey(),
        deferrable: true,
      );
      expect(descriptor.deferrable, isTrue);

      final deferredFuture = Future<RenderState>.value(
        const RenderState.empty(),
      );
      final readyFuture = Future<void>.value();
      const emptyUpdates = Stream<RenderState>.empty();

      final variants = <BoundaryResolution>[
        const BoundaryResolution.inline(RenderState.empty()),
        const BoundaryResolution.inlineCurrent(),
        BoundaryResolution.defer(deferredFuture),
        BoundaryResolution.deferCurrent(readyFuture),
        const BoundaryResolution.updatable(
          RenderState.empty(),
          updates: emptyUpdates,
        ),
        BoundaryResolution.updatableCurrent(
          updates: emptyUpdates,
          ready: readyFuture,
        ),
      ];

      final labels = <String>[
        for (final resolution in variants)
          switch (resolution) {
            InlineBoundaryResolution(:final state) =>
              'inline:${state is RenderState}',
            InlineCurrentBoundaryResolution() => 'inlineCurrent',
            DeferBoundaryResolution(:final state) =>
              'defer:${identical(state, deferredFuture)}',
            DeferCurrentBoundaryResolution(:final ready) =>
              'deferCurrent:${identical(ready, readyFuture)}',
            UpdatableBoundaryResolution(
              :final initialState,
              :final updates,
              :final defer,
            ) =>
              'updatable:${initialState is RenderState}:${identical(updates, emptyUpdates)}:$defer',
            UpdatableCurrentBoundaryResolution(
              :final updates,
              :final ready,
              :final defer,
            ) =>
              'updatableCurrent:${identical(updates, emptyUpdates)}:${identical(ready, readyFuture)}:$defer',
          },
      ];

      expect(
        labels,
        equals(const <String>[
          'inline:true',
          'inlineCurrent',
          'defer:true',
          'deferCurrent:true',
          'updatable:true:true:true',
          'updatableCurrent:true:true:true',
        ]),
      );
    });

    test('validates constructor parameters synchronously', () {
      expect(
        () => WebUIDelivery(renderer, defaultEntryId: ''),
        throwsArgumentError,
      );
      expect(
        () => WebUIDelivery(renderer, basePath: '/trailing/'),
        throwsArgumentError,
      );
      expect(
        () => WebUIDelivery(renderer, defaultCacheControl: 'bad\r\nvalue'),
        throwsArgumentError,
      );
      expect(
        () => WebUIDelivery(renderer, maxInventoryHexLength: 3),
        throwsArgumentError,
      );
      expect(
        () => WebUIDelivery(renderer, maxTemplateTags: 0),
        throwsArgumentError,
      );
      expect(
        () => WebUIDelivery(renderer, defaultMaxPauseDuration: Duration.zero),
        throwsArgumentError,
      );
    });

    test(
      'renders 200 HTML with synchronized CSP3 nonce and Vary headers',
      () async {
        final handler = const Pipeline()
            .addMiddleware(webuiCspMiddleware())
            .addHandler(
              (req) => delivery.render(
                req,
                state: RenderState.fromUtf8(
                  Uint8List.fromList(utf8.encode('{"title":"Home"}')),
                ),
              ),
            );

        final res = await handler(
          Request(
            'GET',
            Uri.parse('http://localhost/users/42'),
            headers: const <String, String>{
              'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
            },
          ),
        );

        expect(res.statusCode, equals(200));
        expect(res.headers['Content-Type'], equals(webuiHtmlContentType));
        expect(res.headers['Cache-Control'], equals(webuiNoStoreCacheControl));
        expect(res.headers['X-Content-Type-Options'], equals('nosniff'));
        expect(res.headers['Vary'], equals('Accept, X-WebUI-Inventory'));

        final csp = res.headers['Content-Security-Policy']!;
        final body = await res.readAsString();
        final recordedNonce = renderer.renderCalls.single.options.nonce;
        expect(recordedNonce, isNotNull);
        expect(csp, contains("'nonce-$recordedNonce'"));
        expect(body, contains('nonce="$recordedNonce"'));
        expect(body, contains('data-path="/users/42"'));
      },
    );

    test('negotiates 200 partial JSON, skips htmlShellState, and omits injection', () async {
      var shellCalls = 0;
      var partialCalls = 0;

      final handler = const Pipeline()
          .addMiddleware(webuiCspMiddleware())
          .addHandler(
            (req) => delivery.renderRoute(
              req,
              htmlShellState: () async {
                shellCalls++;
                return <String, Object?>{'shellTitle': 'App'};
              },
              partialState: () async {
                partialCalls++;
                return <String, Object?>{'userId': '42'};
              },
              injection: const WebUIDocumentInjection(
                headEnd: '<meta name="shell-only">',
              ),
            ),
          );

      // 1. Partial navigation request: skips htmlShellState & omits injection.
      final partialRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/users/42'),
          headers: const <String, String>{
            'Accept': 'application/json',
            'X-WebUI-Inventory': '0a',
          },
        ),
      );
      expect(partialRes.statusCode, equals(200));
      expect(partialRes.headers['Content-Type'], equals(webuiJsonContentType));
      expect(partialRes.headers['Vary'], equals('Accept, X-WebUI-Inventory'));
      expect(
        partialRes.headers.containsKey('Content-Security-Policy'),
        isFalse,
      );
      expect(shellCalls, equals(0));
      expect(partialCalls, equals(1));

      final partialJson =
          jsonDecode(await partialRes.readAsString()) as Map<String, Object?>;
      expect(partialJson['path'], equals('/users/42'));
      expect(partialJson['inventory'], equals('0a'));
      expect(
        partialJson['state'],
        equals(const <String, Object?>{'userId': '42'}),
      );

      // 2. Full HTML navigation request: runs shell then partial sequentially with injection.
      final order = <String>[];
      final fullRes = await delivery.renderRoute(
        Request(
          'GET',
          Uri.parse('http://localhost/users/42'),
          headers: const <String, String>{'Accept': 'text/html'},
        ),
        htmlShellState: () async {
          order.add('shell');
          return <String, Object?>{'nav': 'main', 'shared': 'from-shell'};
        },
        partialState: () async {
          order.add('partial');
          return <String, Object?>{'userId': '42', 'shared': 'from-partial'};
        },
        injection: const WebUIDocumentInjection(
          headEnd: '<link rel="preconnect" href="https://cdn.example.com">',
        ),
      );
      expect(order, equals(const <String>['shell', 'partial']));
      expect(fullRes.statusCode, equals(200));
      final renderedMap = jsonDecode(
        renderer.renderCalls.single.stateJson,
      ) as Map<String, Object?>;
      expect(renderedMap['nav'], equals('main'));
      expect(renderedMap['userId'], equals('42'));
      expect(renderedMap['shared'], equals('from-partial'));
      expect(renderedMap.containsKey(r'$webui'), isTrue);
    });

    test(
      'short-circuits non-200 partial requests to {} with zero FFI calls',
      () async {
        var callbackInvocations = 0;

        final partial404 = await delivery.renderRoute(
          Request(
            'GET',
            Uri.parse('http://localhost/users/999'),
            headers: const <String, String>{'Accept': 'application/json'},
          ),
          statusCode: 404,
          htmlShellState: () {
            callbackInvocations++;
            return <String, Object?>{};
          },
          partialState: () {
            callbackInvocations++;
            return <String, Object?>{};
          },
        );

        expect(partial404.statusCode, equals(404));
        expect(
          partial404.headers['Content-Type'],
          equals(webuiJsonContentType),
        );
        expect(partial404.headers['Content-Length'], equals('2'));
        expect(partial404.headers['Vary'], equals('Accept, X-WebUI-Inventory'));
        expect(await partial404.readAsString(), equals('{}'));
        expect(callbackInvocations, equals(0));
        expect(renderer.renderCalls, isEmpty);
        expect(renderer.partialCalls, isEmpty);

        // Browser HTML 404 and POST 422 still render full SSR HTML.
        final html404 = await delivery.renderRoute(
          Request(
            'GET',
            Uri.parse('http://localhost/users/999'),
            headers: const <String, String>{'Accept': 'text/html'},
          ),
          statusCode: 404,
          partialState: () => const <String, Object?>{'error': 'Not Found'},
        );
        expect(html404.statusCode, equals(404));
        expect(html404.headers['Content-Type'], equals(webuiHtmlContentType));
        expect(await html404.readAsString(), contains('Not Found'));

        final post422 = delivery.render(
          Request(
            'POST',
            Uri.parse('http://localhost/users'),
            headers: const <String, String>{'Accept': 'application/json'},
          ),
          statusCode: 422,
          state: RenderState.fromMap(const <String, Object?>{
            'field': 'invalid',
          }),
        );
        expect(post422.statusCode, equals(422));
        expect(post422.headers['Content-Type'], equals(webuiHtmlContentType));
      },
    );

    test(
      'preserves HEAD Content-Length with empty body and rejects bad inventory',
      () async {
        final getRes = delivery.render(
          Request('GET', Uri.parse('http://localhost/')),
          state: RenderState.fromMap(const <String, Object?>{'k': 'value'}),
        );
        final expectedLen = getRes.headers['Content-Length'];
        expect(int.parse(expectedLen!), greaterThan(20));

        final headRes = delivery.render(
          Request('HEAD', Uri.parse('http://localhost/')),
          state: RenderState.fromMap(const <String, Object?>{'k': 'value'}),
        );
        expect(headRes.headers['Content-Length'], equals(expectedLen));
        expect(await headRes.readAsString(), isEmpty);

        final badInvRes = delivery.render(
          Request(
            'GET',
            Uri.parse('http://localhost/'),
            headers: const <String, String>{
              'Accept': 'application/json',
              'X-WebUI-Inventory': 'not-hex',
            },
          ),
        );
        expect(badInvRes.statusCode, equals(400));
        expect(badInvRes.headers['Content-Type'], equals(webuiJsonContentType));
        expect(badInvRes.headers['Vary'], equals('Accept, X-WebUI-Inventory'));
        expect(
          await badInvRes.readAsString(),
          contains('invalid X-WebUI-Inventory'),
        );
      },
    );

    test(
      'strips basePath on segment boundaries and short-circuits mismatches',
      () async {
        final scoped = WebUIDelivery(renderer, basePath: '/dashboard');

        final rootRes = scoped.render(
          Request('GET', Uri.parse('http://localhost/dashboard')),
        );
        expect(rootRes.statusCode, equals(200));
        expect(renderer.renderCalls.last.options.requestPath, equals('/'));

        final subRes = scoped.render(
          Request('GET', Uri.parse('http://localhost/dashboard/users/42')),
        );
        expect(subRes.statusCode, equals(200));
        expect(
          renderer.renderCalls.last.options.requestPath,
          equals('/users/42'),
        );

        final mismatchRes = await scoped.renderRoute(
          Request('GET', Uri.parse('http://localhost/other')),
        );
        expect(mismatchRes.statusCode, equals(404));
        expect(await mismatchRes.readAsString(), isEmpty);

        final htmlMismatch = scoped.renderHtml(
          Request('GET', Uri.parse('http://localhost/dashboard-v2')),
        );
        expect(htmlMismatch.statusCode, equals(404));
      },
    );

    test('renderHtml omits partial Vary, merges caller headers, and guards closed/conflicting state', () async {
      final htmlOnly = delivery.renderHtml(
        Request(
          'GET',
          Uri.parse('http://localhost/static-page'),
          headers: const <String, String>{'Accept': 'application/json'},
        ),
        headers: const <String, String>{
          'cache-control': 'public, max-age=120',
          'Vary': 'Accept-Encoding',
        },
      );
      expect(htmlOnly.statusCode, equals(200));
      expect(htmlOnly.headers['Content-Type'], equals(webuiHtmlContentType));
      expect(htmlOnly.headers['Cache-Control'], equals('public, max-age=120'));
      expect(htmlOnly.headers['Vary'], equals('Accept-Encoding'));

      final starVary = delivery.render(
        Request('GET', Uri.parse('http://localhost/')),
        headers: const <String, String>{'vary': '*'},
      );
      expect(starVary.headers['Vary'], equals('*'));

      // Conflicting explicit nonce vs active middleware nonce throws ArgumentError.
      final seededReq = withWebUICspNonce(
        Request('GET', Uri.parse('http://localhost/')),
        'MiddlewareNonceValue12345',
      );
      expect(
        () => delivery.render(seededReq, nonce: 'DifferentExplicitNonce123'),
        throwsArgumentError,
      );

      renderer.close();
      expect(
        () => delivery.render(Request('GET', Uri.parse('http://localhost/'))),
        throwsStateError,
      );
    });
  });
}
