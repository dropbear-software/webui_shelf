import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/src/headers.dart';

void main() {
  group('mergeVaryHeader', () {
    test('creates canonical Vary header when existing is null or empty', () {
      expect(
        mergeVaryHeader(null, const <String>[
          'Accept',
          'X-WebUI-Style-Inventory',
        ]),
        equals('Accept, X-WebUI-Style-Inventory'),
      );
      expect(
        mergeVaryHeader('   ', const <String>['Accept']),
        equals('Accept'),
      );
    });

    test(
      'preserves existing tokens and suppresses case-insensitive duplicates',
      () {
        expect(
          mergeVaryHeader('Accept-Encoding, accept, Origin', const <String>[
            'Accept',
            'X-WebUI-Style-Inventory',
          ]),
          equals('Accept-Encoding, accept, Origin, X-WebUI-Style-Inventory'),
        );
      },
    );

    test('preserves Vary: * untouched per RFC 9110 §12.5.5', () {
      expect(
        mergeVaryHeader('*', const <String>[
          'Accept',
          'X-WebUI-Style-Inventory',
        ]),
        equals('*'),
      );
      expect(
        mergeVaryHeader('Accept-Encoding, *', const <String>['Accept']),
        equals('*'),
      );
      expect(mergeVaryHeader('Accept', const <String>['*']), equals('*'));
      expect(
        mergeVaryHeader('Accept', const <String>[
          '',
          'X-WebUI-Style-Inventory',
        ]),
        equals('Accept, X-WebUI-Style-Inventory'),
      );
    });
  });

  group('mergeResponseHeaders', () {
    test(
      'merges caller headers case-insensitively with protocol precedence',
      () {
        final merged = mergeResponseHeaders(
          callerHeaders: const <String, String>{
            'cache-control': 'private, max-age=30',
            'vary': 'Accept-Encoding',
            'Vary': 'accept',
            'content-type': 'text/plain',
            'X-Request-Id': 'req-1',
          },
          contentType: webuiHtmlContentType,
          contentLength: 128,
          explicitCacheControl: null,
          defaultCacheControl: webuiNoStoreCacheControl,
          requiredVaryTokens: const <String>[
            'Accept',
            'X-WebUI-Style-Inventory',
          ],
        );

        expect(merged['Content-Type'], equals(webuiHtmlContentType));
        expect(merged['Content-Length'], equals('128'));
        expect(merged['X-Content-Type-Options'], equals('nosniff'));
        expect(merged['Cache-Control'], equals('private, max-age=30'));
        expect(
          merged['Vary'],
          equals('Accept-Encoding, accept, X-WebUI-Style-Inventory'),
        );
        expect(merged['X-Request-Id'], equals('req-1'));
        expect(merged.containsKey('content-type'), isFalse);
        expect(merged.containsKey('cache-control'), isFalse);
        expect(merged.containsKey('vary'), isFalse);
      },
    );

    test('explicitCacheControl overrides caller Cache-Control and strips length when null', () {
      final merged = mergeResponseHeaders(
        callerHeaders: const <String, String>{
          'Cache-Control': 'public, max-age=60',
          'Content-Length': '999',
          'Vary': 'Origin',
        },
        contentType: webuiHtmlContentType,
        contentLength: null,
        explicitCacheControl: webuiNoStoreCacheControl,
        defaultCacheControl: webuiRevalidateCacheControl,
        extraFixedHeaders: const <String, String>{'X-Accel-Buffering': 'no'},
      );

      expect(merged['Cache-Control'], equals(webuiNoStoreCacheControl));
      expect(merged.containsKey('Content-Length'), isFalse);
      expect(merged.containsKey('content-length'), isFalse);
      expect(merged['Vary'], equals('Origin'));
      expect(merged['X-Accel-Buffering'], equals('no'));
    });
  });

  group('validateEntryId & validateBasePath & resolveRequestPath', () {
    test('validates entryId invariants', () {
      expect(() => validateEntryId(''), throwsArgumentError);
      expect(() => validateEntryId('index\x00.html'), throwsArgumentError);
      expect(() => validateEntryId('index.html'), returnsNormally);
    });

    test('validates basePath syntax and rejects malformed prefixes', () {
      expect(validateBasePath(null), isNull);
      expect(validateBasePath(''), isNull);
      expect(validateBasePath('/dashboard'), equals('/dashboard'));
      expect(validateBasePath('/v1/app'), equals('/v1/app'));

      for (final invalid in <String>[
        '/',
        'dashboard',
        '/dashboard/',
        '/dash?x=1',
        '/dash#frag',
        r'/dash\sub',
        '/dash\x00',
        '/dash\r\n',
      ]) {
        expect(
          () => validateBasePath(invalid),
          throwsArgumentError,
          reason: 'Expected ArgumentError for basePath=$invalid',
        );
      }
    });

    test(
      'resolves requestPath with raw %2F preservation and basePath boundaries',
      () {
        final encodedReq = Request(
          'GET',
          Uri.parse('http://localhost/dashboard/files/a%2Fb/view'),
        );
        expect(
          resolveRequestPath(encodedReq, basePath: '/dashboard'),
          equals('/files/a%2Fb/view'),
        );

        final rootReq = Request('GET', Uri.parse('http://localhost/dashboard'));
        expect(
          resolveRequestPath(rootReq, basePath: '/dashboard'),
          equals('/'),
        );

        // Segment boundary mismatch (/app vs /application) returns null (no throw).
        final mismatchReq = Request(
          'GET',
          Uri.parse('http://localhost/application/users'),
        );
        expect(resolveRequestPath(mismatchReq, basePath: '/app'), isNull);

        final otherReq = Request('GET', Uri.parse('http://localhost/other'));
        expect(resolveRequestPath(otherReq, basePath: '/app'), isNull);

        // Explicit overridePath bypasses basePath stripping.
        expect(
          resolveRequestPath(
            otherReq,
            overridePath: '/custom/404',
            basePath: '/app',
          ),
          equals('/custom/404'),
        );

        for (final badOverride in <String>[
          '',
          'relative',
          '/path?query=1',
          '/path#hash',
          r'/path\win',
          '/path\x00',
          '/path\n',
          '/path\r',
        ]) {
          expect(
            () => resolveRequestPath(otherReq, overridePath: badOverride),
            throwsArgumentError,
            reason: 'Expected ArgumentError for overridePath=$badOverride',
          );
        }
      },
    );
  });

  group('validateStyleInventoryToken', () {
    test('accepts empty string and valid even-length mixed-case ASCII hex', () {
      expect(validateStyleInventoryToken(''), isTrue);
      expect(validateStyleInventoryToken('00'), isTrue);
      expect(validateStyleInventoryToken('0123456789abcdefABCDEF'), isTrue);
      expect(validateStyleInventoryToken('ff' * 2048, maxLength: 4096), isTrue);
    });

    test('accepts build-guarded <buildId>:<hex> tokens matching resolve_client_inventory', () {
      expect(validateStyleInventoryToken('v1:0a'), isTrue);
      expect(validateStyleInventoryToken('v1:'), isTrue);
      expect(
        validateStyleInventoryToken('sha256:0123456789abcdef:0a1B'),
        isTrue,
      );
      expect(validateStyleInventoryToken('sha256:abcd:0a'), isTrue);
      expect(
        validateStyleInventoryToken('v1b:${'ff' * 2046}', maxLength: 4096),
        isTrue,
      );
    });

    test('rejects odd/non-hex raw strings, malformed <buildId>:<hex> tokens, and lengths above maxLength', () {
      // Raw hex failures.
      expect(validateStyleInventoryToken('0'), isFalse);
      expect(validateStyleInventoryToken('abc'), isFalse);
      expect(validateStyleInventoryToken('0g'), isFalse);
      expect(validateStyleInventoryToken('0G'), isFalse);
      expect(validateStyleInventoryToken('0/'), isFalse);
      expect(validateStyleInventoryToken('0`'), isFalse);
      expect(validateStyleInventoryToken('0@'), isFalse);
      expect(validateStyleInventoryToken(' 0'), isFalse);

      // Empty <buildId> prefix failures.
      expect(validateStyleInventoryToken(':'), isFalse);
      expect(validateStyleInventoryToken(':0a'), isFalse);

      // Control, whitespace, and non-ASCII <buildId> failures.
      expect(validateStyleInventoryToken('v 1:0a'), isFalse);
      expect(validateStyleInventoryToken(' v1:0a'), isFalse);
      expect(validateStyleInventoryToken('v1\t:0a'), isFalse);
      expect(validateStyleInventoryToken('v1\x00:0a'), isFalse);
      expect(validateStyleInventoryToken('v1\r\n:0a'), isFalse);
      expect(validateStyleInventoryToken('v1\x7f:0a'), isFalse);
      expect(validateStyleInventoryToken('v1\u00e9:0a'), isFalse);

      // Odd or non-hex <hex> suffix failures.
      expect(validateStyleInventoryToken('v1:0'), isFalse);
      expect(validateStyleInventoryToken('v1:abc'), isFalse);
      expect(validateStyleInventoryToken('v1:zz'), isFalse);
      expect(validateStyleInventoryToken('v1:0g'), isFalse);
      expect(validateStyleInventoryToken('sha256:abcd:1'), isFalse);

      // maxLength boundary enforcement.
      expect(
        validateStyleInventoryToken('ff' * 2049, maxLength: 4096),
        isFalse,
      );
      expect(
        validateStyleInventoryToken('v1bc:${'ff' * 2046}', maxLength: 4096),
        isFalse,
      );
      expect(
        () => validateStyleInventoryToken('00', maxLength: 0),
        throwsArgumentError,
      );
      expect(
        () => validateStyleInventoryToken('00', maxLength: 3),
        throwsArgumentError,
      );
    });
  });
}
