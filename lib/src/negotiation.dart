/// Evaluates an RFC 9110 HTTP `Accept` header and returns `true` when the
/// client accepts a buffered WebUI JSON partial response (`application/json`)
/// with quality weight greater than `0.0` and at least as high as HTML.
///
/// Mirrors `partialContentType(accept, { streaming: false })` in upstream
/// `@microsoft/webui` (`packages/webui/src/http.ts`) and `webui-cli`
/// (`crates/webui/src/server.rs`):
/// - Returns `false` when [acceptHeader] is `null` or whitespace-only.
/// - Honors double-quoted media-type parameter strings containing `,`, `;`, or
///   `\"` escapes.
/// - Reads the first `q=` parameter per media range, falling back to `1.0` for
///   out-of-range (`< 0.0` or `> 1.0`), non-finite (`NaN`, `Infinity`), empty,
///   or non-numeric values.
/// - Compares `application/json` against `application/xhtml+xml` and the most
///   specific HTML match across `text/html`, `text/*`, and `*/*`.
bool acceptsWebUIPartial(String? acceptHeader) {
  if (acceptHeader == null || acceptHeader.trim().isEmpty) {
    return false;
  }

  var textHtmlSeen = false;
  var textHtmlQ = 0.0;
  var xhtmlQ = 0.0;
  var textStarSeen = false;
  var textStarQ = 0.0;
  var anyStarSeen = false;
  var anyStarQ = 0.0;
  var jsonQ = 0.0;

  final hasQuotes = acceptHeader.contains('"');
  var start = 0;
  while (start <= acceptHeader.length) {
    final comma = hasQuotes
        ? _findUnquotedChar(acceptHeader, 0x2C, start, acceptHeader.length)
        : acceptHeader.indexOf(',', start);
    final end = comma == -1 ? acceptHeader.length : comma;
    final semi = hasQuotes
        ? _findUnquotedChar(acceptHeader, 0x3B, start, end)
        : _indexOfCharInRange(acceptHeader, 0x3B, start, end);
    final mediaEnd = semi == -1 ? end : semi;
    final q = semi == -1
        ? 1.0
        : _parseAcceptQ(acceptHeader, semi + 1, end, hasQuotes);

    final media = acceptHeader.substring(start, mediaEnd).trim().toLowerCase();
    switch (media) {
      case 'text/html':
        if (!textHtmlSeen || q > textHtmlQ) {
          textHtmlQ = q;
        }
        textHtmlSeen = true;
      case 'application/xhtml+xml':
        if (q > xhtmlQ) {
          xhtmlQ = q;
        }
      case 'text/*':
        if (!textStarSeen || q > textStarQ) {
          textStarQ = q;
        }
        textStarSeen = true;
      case '*/*':
        if (!anyStarSeen || q > anyStarQ) {
          anyStarQ = q;
        }
        anyStarSeen = true;
      case 'application/json':
        if (q > jsonQ) {
          jsonQ = q;
        }
    }

    if (comma == -1) {
      break;
    }
    start = comma + 1;
  }

  final effectiveTextHtmlQ = textHtmlSeen
      ? textHtmlQ
      : textStarSeen
      ? textStarQ
      : anyStarSeen
      ? anyStarQ
      : 0.0;
  final effectiveHtmlQ = effectiveTextHtmlQ > xhtmlQ
      ? effectiveTextHtmlQ
      : xhtmlQ;

  return jsonQ > 0.0 && jsonQ >= effectiveHtmlQ;
}

int _findUnquotedChar(String input, int targetCodeUnit, int start, int end) {
  var inQuotes = false;
  for (var i = start; i < end; i++) {
    final cu = input.codeUnitAt(i);
    if (inQuotes) {
      if (cu == 0x5C) {
        // Skip escaped character inside quoted-string.
        i++;
      } else if (cu == 0x22) {
        inQuotes = false;
      }
    } else if (cu == 0x22) {
      inQuotes = true;
    } else if (cu == targetCodeUnit) {
      return i;
    }
  }
  return -1;
}

int _indexOfCharInRange(String input, int targetCodeUnit, int start, int end) {
  for (var i = start; i < end; i++) {
    if (input.codeUnitAt(i) == targetCodeUnit) {
      return i;
    }
  }
  return -1;
}

double _parseAcceptQ(String input, int start, int end, bool hasQuotes) {
  var paramStart = start;
  while (paramStart <= end) {
    final semi = hasQuotes
        ? _findUnquotedChar(input, 0x3B, paramStart, end)
        : _indexOfCharInRange(input, 0x3B, paramStart, end);
    final paramEnd = semi == -1 ? end : semi;
    final eq = hasQuotes
        ? _findUnquotedChar(input, 0x3D, paramStart, paramEnd)
        : _indexOfCharInRange(input, 0x3D, paramStart, paramEnd);
    if (eq != -1) {
      final name = input.substring(paramStart, eq).trim().toLowerCase();
      if (name == 'q') {
        final rawValue = input.substring(eq + 1, paramEnd).trim();
        if (rawValue.isEmpty) {
          return 1.0;
        }
        final parsed = double.tryParse(rawValue);
        if (parsed != null &&
            parsed.isFinite &&
            parsed >= 0.0 &&
            parsed <= 1.0) {
          return parsed;
        }
        return 1.0;
      }
    }
    if (semi == -1) {
      break;
    }
    paramStart = semi + 1;
  }
  return 1.0;
}
