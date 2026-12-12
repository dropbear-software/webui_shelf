import 'package:test/test.dart';
import 'package:webui_shelf/src/negotiation.dart';

void main() {
  group('acceptsWebUIPartial', () {
    test('returns false when Accept header is absent or whitespace', () {
      expect(acceptsWebUIPartial(null), isFalse);
      expect(acceptsWebUIPartial(''), isFalse);
      expect(acceptsWebUIPartial('   \t '), isFalse);
    });

    test('matches upstream http.ts and server.rs quality-weight table', () {
      expect(
        acceptsWebUIPartial(
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        ),
        isFalse,
      );
      expect(acceptsWebUIPartial('application/json'), isTrue);
      expect(
        acceptsWebUIPartial('application/x-ndjson, application/json;q=0.9'),
        isTrue,
      );
      expect(acceptsWebUIPartial('*/*'), isFalse);
      expect(acceptsWebUIPartial('text/*'), isFalse);
      expect(acceptsWebUIPartial('application/json, */*;q=0.8'), isTrue);
      expect(
        acceptsWebUIPartial('application/json;q=0.8, text/*;q=0.5'),
        isTrue,
      );
      expect(
        acceptsWebUIPartial('application/json;q=0.4, text/*;q=0.5'),
        isFalse,
      );
      expect(
        acceptsWebUIPartial('application/json;q=0.5, text/html;q=0.9'),
        isFalse,
      );
      expect(
        acceptsWebUIPartial('application/json;q=0.9, text/html;q=0.9'),
        isTrue,
      );
      expect(acceptsWebUIPartial('application/json;q=0'), isFalse);
      expect(acceptsWebUIPartial('application/json;q=0.000'), isFalse);
    });

    test('accounts for application/xhtml+xml precedence', () {
      expect(
        acceptsWebUIPartial('application/xhtml+xml, application/json;q=0.9'),
        isFalse,
      );
      expect(
        acceptsWebUIPartial(
          'text/html;q=0.4, application/xhtml+xml;q=0.95, application/json;q=0.8',
        ),
        isFalse,
      );
      expect(
        acceptsWebUIPartial(
          'application/xhtml+xml;q=0.7, application/json;q=0.8',
        ),
        isTrue,
      );
    });

    test('falls back to 1.0 on out-of-range, non-finite, or malformed q=', () {
      expect(
        acceptsWebUIPartial('text/html;q=1.5, application/json;q=0.8'),
        isFalse,
      );
      expect(acceptsWebUIPartial('application/json;q=-1'), isTrue);
      expect(acceptsWebUIPartial('application/json;q=NaN'), isTrue);
      expect(acceptsWebUIPartial('application/json;q=Infinity'), isTrue);
      expect(acceptsWebUIPartial('application/json;q='), isTrue);
      expect(acceptsWebUIPartial('application/json;q=abc'), isTrue);
      // First q= parameter wins per media range.
      expect(acceptsWebUIPartial('application/json;q=0;q=1.0'), isFalse);
    });

    test('honors quoted media parameters containing commas, semicolons, and escapes', () {
      expect(
        acceptsWebUIPartial(
          r'text/html;ext="a,\"b\";q=0.1,c";q=0.4, application/json;q=0.8',
        ),
        isTrue,
      );
      expect(
        acceptsWebUIPartial(
          'text/html;ext="a,b;q=0.1";q=0.95, application/json;q=0.8',
        ),
        isFalse,
      );
      expect(
        acceptsWebUIPartial(' , ;q=0.5 , application/json;version=1 '),
        isTrue,
      );
      // Duplicate media ranges retain highest quality weight.
      expect(
        acceptsWebUIPartial(
          'text/html;q=0.2, text/html;q=0.9, application/json;q=0.5',
        ),
        isFalse,
      );
      expect(
        acceptsWebUIPartial(
          'text/*;q=0.2, text/*;q=0.8, application/json;q=0.5',
        ),
        isFalse,
      );
      expect(
        acceptsWebUIPartial('*/*;q=0.1, */*;q=0.7, application/json;q=0.5'),
        isFalse,
      );
    });
  });
}
