import 'dart:math';

import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/src/csp.dart';

final class _CountingRandom implements Random {
  int nextIntCalls = 0;
  int _counter = 1;

  @override
  int nextInt(int max) {
    nextIntCalls++;
    final value = _counter;
    _counter = (_counter + 17) % max;
    return value % max;
  }

  @override
  double nextDouble() => 0.5;

  @override
  bool nextBool() => false;
}

void main() {
  group('validateWebUICspNonce & generateWebUICspNonce', () {
    test('generates 22-character base64url nonces passing validation', () {
      final rng = _CountingRandom();
      final nonce = generateWebUICspNonce(rng);
      expect(nonce.length, equals(22));
      expect(rng.nextIntCalls, equals(16));
      expect(() => validateWebUICspNonce(nonce), returnsNormally);
      expect(() => validateWebUICspNonce('${'A' * 22}=='), returnsNormally);
    });

    test(
      'rejects <22 chars, >128 body chars, XSS quotes/tags, CRLF, and NUL',
      () {
        for (final invalid in <String>[
          '',
          'shortNonce12345',
          'A' * 21,
          '${'A' * 21}==',
          'A' * 129,
          '${'A' * 22}===',
          '${'A' * 12}=AAAA1234567890',
          'bad"nonce123456789012345',
          '<script>1234567890123456',
          'validPrefix123456789012\r\nSet-Cookie: x=1',
          'validPrefix123456789012\x00tail',
          'validPrefix 123456789012',
          'validPrefix;123456789012',
        ]) {
          expect(
            () => validateWebUICspNonce(invalid),
            throwsArgumentError,
            reason: 'Expected nonce rejection for: $invalid',
          );
        }
      },
    );
  });

  group('webuiCspMiddleware', () {
    test('performs zero random-byte reads on application/json when htmlOnly is true', () async {
      final rng = _CountingRandom();
      final handler = const Pipeline()
          .addMiddleware(webuiCspMiddleware(secureRandom: rng))
          .addHandler(
            (_) => Response.ok(
              '{"ok":true}',
              headers: const <String, String>{
                'Content-Type': 'application/json',
              },
            ),
          );

      final response = await handler(
        Request('GET', Uri.parse('http://localhost/api/data')),
      );
      expect(response.statusCode, equals(200));
      expect(rng.nextIntCalls, equals(0));
      expect(response.headers.containsKey('Content-Security-Policy'), isFalse);
    });

    test(
      'synchronizes webuiCspNonceOf with CSP3 header on text/html and xhtml',
      () async {
        final rng = _CountingRandom();
        String? seenNonce;
        final handler = const Pipeline()
            .addMiddleware(webuiCspMiddleware(secureRandom: rng))
            .addHandler((request) {
              seenNonce = webuiCspNonceOf(request);
              // Second read must return identical memoized nonce.
              expect(webuiCspNonceOf(request), equals(seenNonce));
              final ct = request.url.path == 'xhtml'
                  ? 'application/xhtml+xml; charset=utf-8'
                  : 'text/html; charset=utf-8';
              return Response.ok(
                '<html/>',
                headers: <String, String>{'Content-Type': ct},
              );
            });

        final htmlRes = await handler(
          Request('GET', Uri.parse('http://localhost/')),
        );
        expect(seenNonce, isNotNull);
        expect(rng.nextIntCalls, equals(16));
        final csp = htmlRes.headers['Content-Security-Policy']!;
        expect(
          csp,
          equals(
            "default-src 'self'; "
            "base-uri 'self'; "
            "object-src 'none'; "
            "script-src 'self' 'nonce-$seenNonce'; "
            "style-src-elem 'self' 'nonce-$seenNonce'; "
            "style-src-attr 'unsafe-inline'",
          ),
        );

        final xhtmlRes = await handler(
          Request('GET', Uri.parse('http://localhost/xhtml')),
        );
        expect(
          xhtmlRes.headers['Content-Security-Policy'],
          contains("'nonce-$seenNonce'"),
        );
      },
    );

    test(
      'preserves withWebUICspNonce and existing downstream CSP headers',
      () async {
        const preNonce = 'PrePopulatedNonceValue1234';
        final rng = _CountingRandom();
        String? handlerNonce;
        final pipeline = const Pipeline()
            .addMiddleware(webuiCspMiddleware(secureRandom: rng))
            .addHandler((request) {
              handlerNonce = webuiCspNonceOf(request);
              if (request.url.path == 'custom-csp') {
                return Response.ok(
                  '<html/>',
                  headers: const <String, String>{
                    'Content-Type': 'text/html',
                    'content-security-policy': "default-src 'none'",
                  },
                );
              }
              return Response.ok(
                '<html/>',
                headers: const <String, String>{'Content-Type': 'text/html'},
              );
            });

        final seededReq = withWebUICspNonce(
          Request('GET', Uri.parse('http://localhost/')),
          preNonce,
        );
        final res = await pipeline(seededReq);
        expect(handlerNonce, equals(preNonce));
        expect(rng.nextIntCalls, equals(0));
        expect(
          res.headers['Content-Security-Policy'],
          contains("'nonce-$preNonce'"),
        );

        final customRes = await pipeline(
          Request('GET', Uri.parse('http://localhost/custom-csp')),
        );
        expect(
          customRes.headers['content-security-policy'],
          equals("default-src 'none'"),
        );
      },
    );

    test('supports allowCssModuleDataUris, trustedTypes, default-src override, and reportOnly', () async {
      final handler = const Pipeline()
          .addMiddleware(
            webuiCspMiddleware(
              config: const WebUICspConfig(
                reportOnly: true,
                htmlOnly: false,
                allowCssModuleDataUris: true,
                trustedTypes: true,
                extraTrustedTypesPolicies: <String>['default', 'webui'],
                connectSrc: <String>["'self'", 'https://api.example.com'],
                additionalDirectives: <String, List<String>>{
                  'default-src': <String>["'none'"],
                  'img-src': <String>["'self'", 'https://cdn.example.com'],
                  'upgrade-insecure-requests': <String>[],
                },
              ),
            ),
          )
          .addHandler(
            (_) => Response.ok(
              '{}',
              headers: const <String, String>{
                'Content-Type': 'application/json',
              },
            ),
          );

      final res = await handler(
        Request('GET', Uri.parse('http://localhost/any')),
      );
      expect(res.headers.containsKey('Content-Security-Policy'), isFalse);
      final reportOnly = res.headers['Content-Security-Policy-Report-Only']!;
      expect(reportOnly, startsWith("default-src 'none'; base-uri 'self';"));
      expect(reportOnly, isNot(contains("script-src 'self' data:")));
      expect(
        reportOnly,
        matches(
          RegExp(
            r"script-src 'self' 'nonce-[A-Za-z0-9_-]{22}'; "
            r"style-src-elem 'self' 'nonce-[A-Za-z0-9_-]{22}' data:; "
            r"style-src-attr 'unsafe-inline'; "
            r"connect-src 'self' https://api\.example\.com; "
            r"img-src 'self' https://cdn\.example\.com; "
            r"upgrade-insecure-requests; "
            r"require-trusted-types-for 'script'; "
            r"trusted-types webui default$",
          ),
        ),
      );
    });

    test('supports custom trustedTypesPolicyName with deduplication and omits default webui unless explicitly added', () async {
      final customOnlyHandler = const Pipeline()
          .addMiddleware(
            webuiCspMiddleware(
              config: const WebUICspConfig(
                trustedTypes: true,
                trustedTypesPolicyName: 'corp-webui',
                extraTrustedTypesPolicies: <String>['default', 'corp-webui'],
              ),
            ),
          )
          .addHandler(
            (_) => Response.ok(
              '<html/>',
              headers: const <String, String>{'Content-Type': 'text/html'},
            ),
          );

      final customRes = await customOnlyHandler(
        Request('GET', Uri.parse('http://localhost/')),
      );
      expect(
        customRes.headers['Content-Security-Policy'],
        endsWith(
          "require-trusted-types-for 'script'; "
          'trusted-types corp-webui default',
        ),
      );

      final withWebuiExtraHandler = const Pipeline()
          .addMiddleware(
            webuiCspMiddleware(
              config: const WebUICspConfig(
                trustedTypes: true,
                trustedTypesPolicyName: 'corp-webui',
                extraTrustedTypesPolicies: <String>['webui'],
              ),
            ),
          )
          .addHandler(
            (_) => Response.ok(
              '<html/>',
              headers: const <String, String>{'Content-Type': 'text/html'},
            ),
          );

      final withWebuiRes = await withWebuiExtraHandler(
        Request('GET', Uri.parse('http://localhost/')),
      );
      expect(
        withWebuiRes.headers['Content-Security-Policy'],
        endsWith(
          "require-trusted-types-for 'script'; "
          'trusted-types corp-webui webui',
        ),
      );
    });

    test('validates directive tokens, Trusted Types policies, and reserved keys at startup', () {
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(trustedTypesPolicyName: ''),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(trustedTypesPolicyName: 'bad policy'),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            trustedTypes: true,
            trustedTypesPolicyName: 'my-policy; script-src *',
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(scriptSrc: <String>["'self' https://x"]),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(styleSrcElem: <String>['https://a;b']),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(connectSrc: <String>['https://a,b']),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(connectSrc: <String>['']),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            trustedTypes: true,
            extraTrustedTypesPolicies: <String>[''],
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            additionalDirectives: <String, List<String>>{
              '': <String>["'self'"],
            },
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            trustedTypes: true,
            extraTrustedTypesPolicies: <String>['my-policy; script-src *'],
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            additionalDirectives: <String, List<String>>{
              'script-src': <String>["'self'"],
            },
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            additionalDirectives: <String, List<String>>{
              'style-src-elem': <String>["'self'"],
            },
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            additionalDirectives: <String, List<String>>{
              'bad directive': <String>["'self'"],
            },
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => webuiCspMiddleware(
          config: const WebUICspConfig(
            additionalDirectives: <String, List<String>>{
              'img-src': <String>["'self'"],
              'IMG-SRC': <String>["'none'"],
            },
          ),
        ),
        throwsArgumentError,
      );
    });

    test('handles raw String or invalid type in request.context', () async {
      const validRaw = 'RawContextNonceValue12345';
      final reqWithString = Request(
        'GET',
        Uri.parse('http://localhost/'),
        context: const <String, Object>{cspNonceContextKey: validRaw},
      );
      expect(webuiCspNonceOf(reqWithString), equals(validRaw));
      expect(
        webuiCspNonceOf(Request('GET', Uri.parse('http://localhost/'))),
        isNull,
      );

      final reqWithBadType = Request(
        'GET',
        Uri.parse('http://localhost/'),
        context: const <String, Object>{cspNonceContextKey: 12345},
      );
      expect(() => webuiCspNonceOf(reqWithBadType), throwsArgumentError);

      final mw = webuiCspMiddleware()(
        (_) => Response.ok('<html/>', headers: const <String, String>{}),
      );
      // Response without Content-Type is skipped when htmlOnly: true.
      final noCtRes = await mw(reqWithString);
      expect(noCtRes.headers.containsKey('Content-Security-Policy'), isFalse);
      await expectLater(() => mw(reqWithBadType), throwsArgumentError);
    });
  });
}
