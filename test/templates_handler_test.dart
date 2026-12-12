import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/webui_shelf.dart';

import 'support/fake_renderer.dart';

/// Minimal [Request] fake bypassing `Request.new` query normalization so
/// `templatesHandler`'s `try / on FormatException` path is exercised directly.
final class _MalformedQueryRequest implements Request {
  _MalformedQueryRequest(this.requestedUri);

  @override
  final Uri requestedUri;

  @override
  String get method => 'GET';

  @override
  Map<String, String> get headers => const <String, String>{};

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('WebUIDelivery.templatesHandler', () {
    late FakeWebUIRenderer renderer;
    late Handler handler;

    setUp(() {
      renderer = FakeWebUIRenderer();
      handler = WebUIDelivery(renderer).templatesHandler;
    });

    test(
      'serves 200 JSON on GET and preserves Content-Length on HEAD',
      () async {
        final getRes = await handler(
          Request(
            'GET',
            Uri.parse(
              'http://localhost/_webui/templates?t=user-card,metric-card,user-card&inv=0a',
            ),
          ),
        );

        expect(getRes.statusCode, equals(200));
        expect(getRes.headers['Content-Type'], equals(webuiJsonContentType));
        expect(
          getRes.headers['Cache-Control'],
          equals(webuiNoStoreCacheControl),
        );
        expect(getRes.headers['X-Content-Type-Options'], equals('nosniff'));
        expect(getRes.headers['Vary'], equals('X-WebUI-Inventory'));

        final bodyText = await getRes.readAsString();
        expect(
          getRes.headers['Content-Length'],
          equals('${utf8.encode(bodyText).length}'),
        );
        expect(
          renderer.templatesCalls.single.componentTags,
          equals(const <String>['user-card', 'metric-card']),
        );
        expect(renderer.templatesCalls.single.inventoryHex, equals('0a'));

        final headRes = await handler(
          Request(
            'HEAD',
            Uri.parse(
              'http://localhost/_webui/templates?t=user-card,metric-card,user-card&inv=0a',
            ),
          ),
        );
        expect(headRes.statusCode, equals(200));
        expect(
          headRes.headers['Content-Length'],
          equals(getRes.headers['Content-Length']),
        );
        expect(await headRes.readAsString(), isEmpty);
      },
    );

    test(
      'returns 405 with Allow: GET, HEAD on unsupported HTTP methods',
      () async {
        for (final verb in <String>['POST', 'PUT', 'DELETE', 'PATCH']) {
          final res = await handler(
            Request(
              verb,
              Uri.parse('http://localhost/_webui/templates?t=metric-card'),
            ),
          );
          expect(res.statusCode, equals(405));
          expect(res.headers['Allow'], equals('GET, HEAD'));
          expect(res.headers['Content-Type'], equals(webuiJsonContentType));
          expect(
            res.headers['Cache-Control'],
            equals(webuiNoStoreCacheControl),
          );
          expect(res.headers['X-Content-Type-Options'], equals('nosniff'));
        }
        expect(renderer.templatesCalls, isEmpty);
      },
    );

    test(
      'traps FormatException on malformed UTF-8 percent-encoded query (%FF)',
      () async {
        final malformedReq = _MalformedQueryRequest(
          Uri.parse('http://localhost/_webui/templates?t=%FF'),
        );
        final res = await handler(malformedReq);
        expect(res.statusCode, equals(400));
        expect(res.headers['Content-Type'], equals(webuiJsonContentType));
        expect(res.headers['Vary'], equals('X-WebUI-Inventory'));
        expect(await res.readAsString(), contains('malformed query encoding'));
        expect(renderer.templatesCalls, isEmpty);
      },
    );

    test('enforces raw query length cap, single ?inv=, dual validation, and ?inv= precedence', () async {
      final oversized = 't=a-b&pad=${'x' * 8200}';
      final oversizedRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/_webui/templates?$oversized'),
        ),
      );
      expect(oversizedRes.statusCode, equals(400));

      final duplicateInvRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/_webui/templates?t=a-b&inv=01&inv=02'),
        ),
      );
      expect(duplicateInvRes.statusCode, equals(400));

      // ?inv= takes precedence over X-WebUI-Inventory when both are valid.
      final precedenceRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/_webui/templates?t=metric-card&inv=03'),
          headers: const <String, String>{'X-WebUI-Inventory': '01'},
        ),
      );
      expect(precedenceRes.statusCode, equals(200));
      expect(renderer.templatesCalls.last.inventoryHex, equals('03'));

      // Fallback to X-WebUI-Inventory when ?inv= is absent or empty.
      final headerFallbackRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/_webui/templates?t=metric-card&inv='),
          headers: const <String, String>{'X-WebUI-Inventory': '0f'},
        ),
      );
      expect(headerFallbackRes.statusCode, equals(200));
      expect(renderer.templatesCalls.last.inventoryHex, equals('0f'));

      // Rejects when ?inv= is valid AND X-WebUI-Inventory is corrupt.
      final corruptHeaderRes = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/_webui/templates?t=metric-card&inv=03'),
          headers: const <String, String>{'X-WebUI-Inventory': 'bad'},
        ),
      );
      expect(corruptHeaderRes.statusCode, equals(400));

      // Rejects when ?inv= is corrupt AND X-WebUI-Inventory is valid (including HEAD).
      final headBadInvRes = await handler(
        Request(
          'HEAD',
          Uri.parse('http://localhost/_webui/templates?t=metric-card&inv=zz'),
          headers: const <String, String>{'X-WebUI-Inventory': '01'},
        ),
      );
      expect(headBadInvRes.statusCode, equals(400));
      expect(
        int.parse(headBadInvRes.headers['Content-Length']!),
        greaterThan(0),
      );
      expect(await headBadInvRes.readAsString(), isEmpty);
    });

    test(
      'rejects missing, invalid, reserved, oversized, and >64 tag lists',
      () async {
        final tooMany = List<String>.filled(65, 'metric-card').join(',');
        final tooLongTag = 'a-${'b' * 127}';

        for (final badQuery in <String>[
          '',
          't=',
          't=div',
          't=font-face',
          't=annotation-xml',
          't=a-b,,c-d',
          't=Upper-Case',
          't=$tooLongTag',
          't=$tooMany',
        ]) {
          final res = await handler(
            Request(
              'GET',
              Uri.parse('http://localhost/_webui/templates?$badQuery'),
            ),
          );
          expect(
            res.statusCode,
            equals(400),
            reason: 'Expected 400 for query "$badQuery"',
          );
        }
      },
    );
  });
}
