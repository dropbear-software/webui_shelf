import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:webui_shelf/src/headers.dart';

void main() {
  group('mergeVaryHeader', () {
    test('creates canonical Vary header when existing is null or empty', () {
      expect(
        mergeVaryHeader(null, const <String>['Accept', 'X-WebUI-Inventory']),
        equals('Accept, X-WebUI-Inventory'),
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
            'X-WebUI-Inventory',
          ]),
          equals('Accept-Encoding, accept, Origin, X-WebUI-Inventory'),
        );
      },
    );

    test('preserves Vary: * untouched per RFC 9110 §12.5.5', () {
      expect(
        mergeVaryHeader('*', const <String>['Accept', 'X-WebUI-Inventory']),
        equals('*'),
      );
      expect(
        mergeVaryHeader('Accept-Encoding, *', const <String>['Accept']),
        equals('*'),
      );
      expect(mergeVaryHeader('Accept', const <String>['*']), equals('*'));
      expect(
        mergeVaryHeader('Accept', const <String>['', 'X-WebUI-Inventory']),
        equals('Accept, X-WebUI-Inventory'),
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
          requiredVaryTokens: const <String>['Accept', 'X-WebUI-Inventory'],
        );

        expect(merged['Content-Type'], equals(webuiHtmlContentType));
        expect(merged['Content-Length'], equals('128'));
        expect(merged['X-Content-Type-Options'], equals('nosniff'));
        expect(merged['Cache-Control'], equals('private, max-age=30'));
        expect(
          merged['Vary'],
          equals('Accept-Encoding, accept, X-WebUI-Inventory'),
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

  group('validateInventoryHex', () {
    test('accepts empty string and valid even-length mixed-case ASCII hex', () {
      expect(validateInventoryHex(''), isTrue);
      expect(validateInventoryHex('00'), isTrue);
      expect(validateInventoryHex('0123456789abcdefABCDEF'), isTrue);
      expect(validateInventoryHex('ff' * 2048, maxLength: 4096), isTrue);
    });

    test('rejects odd length, non-hex chars, and lengths above maxLength', () {
      expect(validateInventoryHex('0'), isFalse);
      expect(validateInventoryHex('abc'), isFalse);
      expect(validateInventoryHex('0g'), isFalse);
      expect(validateInventoryHex('0G'), isFalse);
      expect(validateInventoryHex('0/'), isFalse);
      expect(validateInventoryHex('0:'), isFalse);
      expect(validateInventoryHex('0`'), isFalse);
      expect(validateInventoryHex('0@'), isFalse);
      expect(validateInventoryHex(' 0'), isFalse);
      expect(validateInventoryHex('ff' * 2049, maxLength: 4096), isFalse);
      expect(
        () => validateInventoryHex('00', maxLength: 0),
        throwsArgumentError,
      );
      expect(
        () => validateInventoryHex('00', maxLength: 3),
        throwsArgumentError,
      );
    });
  });

  group('parseAndValidateTemplateTags', () {
    test(
      'parses multi-param and comma-joined tags with first-seen deduplication',
      () {
        expect(
          parseAndValidateTemplateTags(const <String>[
            'user-card,metric-card',
            'user-card,nav-shell_1.v2',
          ]),
          equals(const <String>['user-card', 'metric-card', 'nav-shell_1.v2']),
        );
      },
    );

    test('enforces maxTags on raw segment count before deduplication', () {
      final sixtyFourDupes = List<String>.filled(64, 'a-b').join(',');
      expect(
        parseAndValidateTemplateTags(<String>[sixtyFourDupes], maxTags: 64),
        equals(const <String>['a-b']),
      );

      final sixtyFiveDupes = List<String>.filled(65, 'a-b').join(',');
      expect(
        parseAndValidateTemplateTags(<String>[sixtyFiveDupes], maxTags: 64),
        isNull,
      );
      expect(
        () => parseAndValidateTemplateTags(const <String>['a-b'], maxTags: 0),
        throwsArgumentError,
      );
    });

    test(
      'rejects empty, non-hyphenated, uppercase, reserved, and >128-char tags',
      () {
        expect(parseAndValidateTemplateTags(const <String>[]), isNull);
        expect(parseAndValidateTemplateTags(const <String>['']), isNull);
        expect(
          parseAndValidateTemplateTags(const <String>['a-b,,c-d']),
          isNull,
        );
        expect(parseAndValidateTemplateTags(const <String>[',a-b']), isNull);
        expect(parseAndValidateTemplateTags(const <String>['a-b,']), isNull);
        expect(parseAndValidateTemplateTags(const <String>['div']), isNull);
        expect(
          parseAndValidateTemplateTags(const <String>['User-Card']),
          isNull,
        );
        expect(parseAndValidateTemplateTags(const <String>['1-card']), isNull);
        expect(parseAndValidateTemplateTags(const <String>['-card']), isNull);

        for (final reserved in <String>[
          'annotation-xml',
          'color-profile',
          'font-face',
          'font-face-src',
          'font-face-uri',
          'font-face-format',
          'font-face-name',
          'missing-glyph',
        ]) {
          expect(
            parseAndValidateTemplateTags(<String>[reserved]),
            isNull,
            reason: 'Reserved HTML tag $reserved must be rejected',
          );
        }

        final exact128 = 'a-${'b' * 126}';
        expect(exact128.length, equals(128));
        expect(
          parseAndValidateTemplateTags(<String>[exact128]),
          equals(<String>[exact128]),
        );

        final over128 = 'a-${'b' * 127}';
        expect(over128.length, equals(129));
        expect(parseAndValidateTemplateTags(<String>[over128]), isNull);
      },
    );
  });
}
