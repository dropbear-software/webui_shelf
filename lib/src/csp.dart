import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

/// Request `context` key storing the active lazy or pre-populated CSP3 nonce.
const String cspNonceContextKey = 'webui_shelf.csp_nonce';

const Set<String> _reservedManagedDirectives = <String>{
  'base-uri',
  'object-src',
  'script-src',
  'style-src',
  'style-src-elem',
  'style-src-attr',
  'connect-src',
  'require-trusted-types-for',
  'trusted-types',
};

final Random _defaultSecureRandom = Random.secure();

/// Configuration for [webuiCspMiddleware] governing Content Security Policy
/// Level 3 header generation.
final class WebUICspConfig {
  /// Creates an immutable [WebUICspConfig] for [webuiCspMiddleware].
  const WebUICspConfig({
    this.reportOnly = false,
    this.htmlOnly = true,
    this.allowCssModuleDataUris = false,
    this.trustedTypes = false,
    this.trustedTypesPolicyName = 'webui',
    this.extraTrustedTypesPolicies = const <String>[],
    this.scriptSrc = const <String>["'self'"],
    this.styleSrcElem = const <String>["'self'"],
    this.connectSrc = const <String>[],
    this.additionalDirectives = const <String, List<String>>{},
  });

  /// Whether to emit `Content-Security-Policy-Report-Only` instead of
  /// enforcing `Content-Security-Policy`.
  final bool reportOnly;

  /// Whether to attach CSP headers strictly to `text/html` and
  /// `application/xhtml+xml` responses, avoiding CSPRNG reads on JSON and
  /// static asset routes.
  final bool htmlOnly;

  /// Whether to append `data:` to `style-src-elem` for
  /// `webui build --css module` or per-component `*.module.css` import-map
  /// stylesheets.
  final bool allowCssModuleDataUris;

  /// Whether to append `require-trusted-types-for 'script'` and
  /// `trusted-types <trustedTypesPolicyName>` (plus
  /// [extraTrustedTypesPolicies]).
  final bool trustedTypes;

  /// Primary Trusted Types policy name emitted first in `trusted-types` when
  /// [trustedTypes] is `true`.
  ///
  /// Defaults to `'webui'`, which `@microsoft/webui-framework` creates lazily
  /// with zero client setup. When overriding this to a custom policy name, pair
  /// it on the client with `trustedTypes: trustedTypesPolicy('<name>')` in
  /// `startRuntime(...)` (and `startStreaming(...)` on streamed pages).
  final String trustedTypesPolicyName;

  /// Additional Trusted Types policy names appended after
  /// [trustedTypesPolicyName] when [trustedTypes] is `true` (for example
  /// `['default']` for FAST `<f-template>` string templates).
  final List<String> extraTrustedTypesPolicies;

  /// Source expressions included in `script-src` alongside `'nonce-<N>'`.
  final List<String> scriptSrc;

  /// Source expressions included in `style-src-elem` alongside `'nonce-<N>'`.
  final List<String> styleSrcElem;

  /// Optional source expressions emitted in `connect-src` when non-empty.
  final List<String> connectSrc;

  /// Extra CSP directives (or a custom `default-src` override) appended to the
  /// policy.
  ///
  /// Keys managed directly by [WebUICspConfig] (`base-uri`, `object-src`,
  /// `script-src`, `style-src`, `style-src-elem`, `style-src-attr`,
  /// `connect-src`, `require-trusted-types-for`, `trusted-types`) are rejected
  /// by [webuiCspMiddleware] with an [ArgumentError].
  final Map<String, List<String>> additionalDirectives;
}

/// Validates [nonce] against W3C CSP3 `base64-value` syntax with a minimum
/// 128-bit entropy floor (`^[A-Za-z0-9+/_-]{22,128}={0,2}$`).
///
/// Throws an [ArgumentError] synchronously if [nonce] is shorter than 22
/// characters, exceeds 130 characters, or contains quotes, `<`, `>`, `;`, `,`,
/// whitespace, NUL, or CR/LF characters.
void validateWebUICspNonce(String nonce) {
  if (!_isValidBase64Nonce(nonce)) {
    throw ArgumentError.value(
      nonce,
      'nonce',
      'Must match W3C CSP3 base64-value syntax '
          '(^[A-Za-z0-9+/_-]{22,128}={0,2}\$).',
    );
  }
}

/// Generates a 128-bit (16-byte) unpadded `base64Url` cryptographic CSP3 nonce
/// (22 characters) using [secureRandom] or an isolate-local `Random.secure()`.
String generateWebUICspNonce([Random? secureRandom]) {
  final rng = secureRandom ?? _defaultSecureRandom;
  final bytes = Uint8List(16);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  final unpadded = base64UrlEncode(bytes).substring(0, 22);
  validateWebUICspNonce(unpadded);
  return unpadded;
}

/// Reads and memoizes the active CSP3 nonce for [request], or returns `null` if
/// [webuiCspMiddleware] and [withWebUICspNonce] are not active on [request].
String? webuiCspNonceOf(Request request) {
  final entry = request.context[cspNonceContextKey];
  if (entry == null) {
    return null;
  }
  if (entry is _LazyCspNonceHolder) {
    return entry.value;
  }
  if (entry is String) {
    validateWebUICspNonce(entry);
    return entry;
  }
  throw ArgumentError.value(
    entry,
    cspNonceContextKey,
    'Expected a CSP nonce holder or valid base64 String in request.context.',
  );
}

/// Returns a copy of [request] pre-populated with validated CSP3 [nonce].
///
/// Throws an [ArgumentError] synchronously if [nonce] fails
/// [validateWebUICspNonce].
Request withWebUICspNonce(Request request, String nonce) {
  validateWebUICspNonce(nonce);
  return request.change(
    context: <String, Object?>{
      cspNonceContextKey: _LazyCspNonceHolder.prevalidated(nonce),
    },
  );
}

/// Whether [request] currently carries an active CSP3 nonce holder or value in
/// `request.context`.
bool hasWebUICspNonceContext(Request request) =>
    request.context[cspNonceContextKey] != null;

/// Creates a Shelf [Middleware] that provides lazy per-request 128-bit CSP3
/// nonces via [webuiCspNonceOf] and attaches a CSP3 header matching [config].
///
/// Validates all directive names, source expressions, and Trusted Types policy
/// identifiers in [config] once at middleware creation time, throwing an
/// [ArgumentError] on malformed tokens or reserved directive overrides.
Middleware webuiCspMiddleware({
  WebUICspConfig config = const WebUICspConfig(),
  Random? secureRandom,
}) {
  final compiled = _CompiledCspTemplate.compile(config);

  return (Handler innerHandler) {
    return (Request request) async {
      final existing = request.context[cspNonceContextKey];
      final _LazyCspNonceHolder holder;
      final Request forwardedRequest;

      if (existing is _LazyCspNonceHolder) {
        holder = existing;
        forwardedRequest = request;
      } else if (existing is String) {
        validateWebUICspNonce(existing);
        holder = _LazyCspNonceHolder.prevalidated(existing);
        forwardedRequest = request.change(
          context: <String, Object?>{cspNonceContextKey: holder},
        );
      } else if (existing != null) {
        throw ArgumentError.value(
          existing,
          cspNonceContextKey,
          'Expected a CSP nonce holder or valid base64 String in '
          'request.context.',
        );
      } else {
        holder = _LazyCspNonceHolder(secureRandom);
        forwardedRequest = request.change(
          context: <String, Object?>{cspNonceContextKey: holder},
        );
      }

      final response = await innerHandler(forwardedRequest);

      if (_hasHeaderCaseInsensitive(response.headers, compiled.headerName)) {
        return response;
      }
      if (config.htmlOnly && !_isHtmlLikeContentType(response.headers)) {
        return response;
      }

      final nonce = holder.value;
      final policyValue = compiled.format(nonce);
      return response.change(
        headers: <String, String>{compiled.headerName: policyValue},
      );
    };
  };
}

final class _LazyCspNonceHolder {
  _LazyCspNonceHolder(this._random);

  _LazyCspNonceHolder.prevalidated(String nonce)
    : _random = null,
      _materialized = nonce;

  final Random? _random;
  String? _materialized;

  String get value => _materialized ??= generateWebUICspNonce(_random);
}

final class _CompiledCspTemplate {
  const _CompiledCspTemplate({
    required this.headerName,
    required this.defaultSrcDirective,
    required this.scriptSrcPrefix,
    required this.styleSrcElemPrefix,
    required this.appendCssModuleDataUri,
    required this.connectSrcDirective,
    required this.extraDirectives,
    required this.trustedTypesSuffix,
  });

  factory _CompiledCspTemplate.compile(WebUICspConfig config) {
    _validateSourceTokens(config.scriptSrc, 'config.scriptSrc');
    _validateSourceTokens(config.styleSrcElem, 'config.styleSrcElem');
    _validateSourceTokens(config.connectSrc, 'config.connectSrc');

    if (!_isValidTrustedTypesPolicyName(config.trustedTypesPolicyName)) {
      throw ArgumentError.value(
        config.trustedTypesPolicyName,
        'config.trustedTypesPolicyName',
        'Must match anchored Trusted Types policy syntax '
            r'(^[A-Za-z0-9#=_/@.%-]+$).',
      );
    }

    for (var i = 0; i < config.extraTrustedTypesPolicies.length; i++) {
      final policy = config.extraTrustedTypesPolicies[i];
      if (!_isValidTrustedTypesPolicyName(policy)) {
        throw ArgumentError.value(
          policy,
          'config.extraTrustedTypesPolicies[$i]',
          'Must match anchored Trusted Types policy syntax '
              r'(^[A-Za-z0-9#=_/@.%-]+$).',
        );
      }
    }

    String? customDefaultSrcDirective;
    final seenAdditionalKeys = <String>{};
    final extraDirectives = <String>[];

    for (final entry in config.additionalDirectives.entries) {
      final rawKey = entry.key;
      if (!_isValidDirectiveName(rawKey)) {
        throw ArgumentError.value(
          rawKey,
          'config.additionalDirectives',
          r'Directive names must match ^[A-Za-z0-9-]+$.',
        );
      }
      final lowerKey = rawKey.toLowerCase();
      if (_reservedManagedDirectives.contains(lowerKey)) {
        throw ArgumentError.value(
          rawKey,
          'config.additionalDirectives',
          'Directive "$lowerKey" is managed directly by WebUICspConfig.',
        );
      }
      if (!seenAdditionalKeys.add(lowerKey)) {
        throw ArgumentError.value(
          rawKey,
          'config.additionalDirectives',
          'Duplicate case-insensitive directive "$lowerKey".',
        );
      }
      _validateSourceTokens(
        entry.value,
        'config.additionalDirectives[$rawKey]',
      );
      final formatted = entry.value.isEmpty
          ? lowerKey
          : '$lowerKey ${entry.value.join(' ')}';
      if (lowerKey == 'default-src') {
        customDefaultSrcDirective = formatted;
      } else {
        extraDirectives.add(formatted);
      }
    }

    final scriptSrcPrefix = config.scriptSrc.isEmpty
        ? 'script-src'
        : 'script-src ${config.scriptSrc.join(' ')}';
    final styleSrcElemPrefix = config.styleSrcElem.isEmpty
        ? 'style-src-elem'
        : 'style-src-elem ${config.styleSrcElem.join(' ')}';
    final appendData =
        config.allowCssModuleDataUris &&
        !config.styleSrcElem.any((token) => token.toLowerCase() == 'data:');
    final connectSrcDirective = config.connectSrc.isEmpty
        ? null
        : 'connect-src ${config.connectSrc.join(' ')}';

    String? trustedTypesSuffix;
    if (config.trustedTypes) {
      final policies = <String>[config.trustedTypesPolicyName];
      for (final extra in config.extraTrustedTypesPolicies) {
        if (!policies.contains(extra)) {
          policies.add(extra);
        }
      }
      trustedTypesSuffix =
          "require-trusted-types-for 'script'; "
          'trusted-types ${policies.join(' ')}';
    }

    return _CompiledCspTemplate(
      headerName: config.reportOnly
          ? 'Content-Security-Policy-Report-Only'
          : 'Content-Security-Policy',
      defaultSrcDirective: customDefaultSrcDirective ?? "default-src 'self'",
      scriptSrcPrefix: scriptSrcPrefix,
      styleSrcElemPrefix: styleSrcElemPrefix,
      appendCssModuleDataUri: appendData,
      connectSrcDirective: connectSrcDirective,
      extraDirectives: extraDirectives,
      trustedTypesSuffix: trustedTypesSuffix,
    );
  }

  final String headerName;
  final String defaultSrcDirective;
  final String scriptSrcPrefix;
  final String styleSrcElemPrefix;
  final bool appendCssModuleDataUri;
  final String? connectSrcDirective;
  final List<String> extraDirectives;
  final String? trustedTypesSuffix;

  String format(String nonce) {
    final styleElem = appendCssModuleDataUri
        ? "$styleSrcElemPrefix 'nonce-$nonce' data:"
        : "$styleSrcElemPrefix 'nonce-$nonce'";
    final parts = <String>[
      defaultSrcDirective,
      "base-uri 'self'",
      "object-src 'none'",
      "$scriptSrcPrefix 'nonce-$nonce'",
      styleElem,
      "style-src-attr 'unsafe-inline'",
      ?connectSrcDirective,
      ...extraDirectives,
      ?trustedTypesSuffix,
    ];
    return parts.join('; ');
  }
}

bool _isValidBase64Nonce(String value) {
  if (value.length < 22 || value.length > 130) {
    return false;
  }
  var paddingCount = 0;
  var bodyCount = 0;
  for (var i = 0; i < value.length; i++) {
    final cu = value.codeUnitAt(i);
    if (cu == 0x3D) {
      // '=' padding allowed only at the end (max 2).
      paddingCount++;
      if (paddingCount > 2) {
        return false;
      }
      continue;
    }
    if (paddingCount > 0) {
      // Non-padding character after '=' padding is invalid.
      return false;
    }
    final isAlphaNum =
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A) ||
        (cu >= 0x30 && cu <= 0x39);
    final isBase64Punct =
        cu == 0x2B || // +
        cu == 0x2F || // /
        cu == 0x5F || // _
        cu == 0x2D; // -
    if (!isAlphaNum && !isBase64Punct) {
      return false;
    }
    bodyCount++;
  }
  return bodyCount >= 22 && bodyCount <= 128;
}

void _validateSourceTokens(List<String> tokens, String argumentName) {
  for (var i = 0; i < tokens.length; i++) {
    final token = tokens[i];
    if (token.isEmpty) {
      throw ArgumentError.value(
        token,
        '$argumentName[$i]',
        'CSP source token must not be empty.',
      );
    }
    for (var j = 0; j < token.length; j++) {
      final cu = token.codeUnitAt(j);
      if (cu <= 0x20 || cu == 0x7F || cu == 0x3B || cu == 0x2C) {
        throw ArgumentError.value(
          token,
          '$argumentName[$i]',
          'CSP source token must not contain whitespace, control characters, '
              '";", or ",".',
        );
      }
    }
  }
}

bool _isValidTrustedTypesPolicyName(String value) {
  if (value.isEmpty) {
    return false;
  }
  for (var i = 0; i < value.length; i++) {
    final cu = value.codeUnitAt(i);
    final isAlphaNum =
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A) ||
        (cu >= 0x30 && cu <= 0x39);
    final isAllowedPunct =
        cu == 0x23 || // #
        cu == 0x3D || // =
        cu == 0x5F || // _
        cu == 0x2F || // /
        cu == 0x40 || // @
        cu == 0x2E || // .
        cu == 0x25 || // %
        cu == 0x2D; // -
    if (!isAlphaNum && !isAllowedPunct) {
      return false;
    }
  }
  return true;
}

bool _isValidDirectiveName(String value) {
  if (value.isEmpty) {
    return false;
  }
  for (var i = 0; i < value.length; i++) {
    final cu = value.codeUnitAt(i);
    final isAlphaNum =
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A) ||
        (cu >= 0x30 && cu <= 0x39);
    if (!isAlphaNum && cu != 0x2D) {
      return false;
    }
  }
  return true;
}

bool _hasHeaderCaseInsensitive(Map<String, String> headers, String target) {
  final lowerTarget = target.toLowerCase();
  for (final key in headers.keys) {
    if (key.toLowerCase() == lowerTarget) {
      return true;
    }
  }
  return false;
}

bool _isHtmlLikeContentType(Map<String, String> headers) {
  String? rawContentType;
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == 'content-type') {
      rawContentType = entry.value;
      break;
    }
  }
  if (rawContentType == null) {
    return false;
  }
  final semi = rawContentType.indexOf(';');
  final mediaType =
      (semi == -1 ? rawContentType : rawContentType.substring(0, semi))
          .trim()
          .toLowerCase();
  return mediaType == 'text/html' || mediaType == 'application/xhtml+xml';
}
