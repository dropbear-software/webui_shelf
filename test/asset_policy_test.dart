import 'package:test/test.dart';
import 'package:webui_shelf/src/asset_policy.dart';

void main() {
  group('isImmutableWebUIAsset', () {
    test('matches content-addressed packs, component chunks, and hashed stylesheets', () {
      expect(
        isImmutableWebUIAsset('_webui/packs/home-page.0123456789abcdef.json'),
        isTrue,
      );
      expect(
        isImmutableWebUIAsset('/_webui/packs/shared.0123456789abcdef.json'),
        isTrue,
      );
      expect(
        isImmutableWebUIAsset(
          '/nested/_webui/packs/shell.fedcba9876543210.json?v=1#top',
        ),
        isTrue,
      );
      expect(
        isImmutableWebUIAsset('components/user-card.00000042a1b2c3d4.webui.js'),
        isTrue,
      );
      expect(
        isImmutableWebUIAsset(
          './sub/components/shared.0123456789abcdef.webui.js',
        ),
        isTrue,
      );
      expect(isImmutableWebUIAsset('app.1a2b3c4d.webui.css'), isTrue);
      expect(isImmutableWebUIAsset('/styles/main.deadbeef.webui.css'), isTrue);
    });

    test(
      'normalizes custom immutableAssets entries across slashes and queries',
      () {
        const custom = <String>{'./vendor/runtime.js', r'\fonts\inter.woff2'};
        expect(
          isImmutableWebUIAsset(
            '/vendor/runtime.js?cache=1',
            immutableAssets: custom,
          ),
          isTrue,
        );
        expect(
          isImmutableWebUIAsset(
            r'fonts\inter.woff2#hash',
            immutableAssets: custom,
          ),
          isTrue,
        );
        final preNormalized = normalizeImmutableAssetSet(custom);
        expect(normalizeImmutableAssetSet(const <String>{}), isEmpty);
        expect(isBuiltInImmutableNormalizedAsset(''), isFalse);
        expect(
          isPreNormalizedImmutableWebUIAsset(
            'vendor/runtime.js',
            preNormalizedImmutableAssets: preNormalized,
          ),
          isTrue,
        );
      },
    );

    test('rejects unhashed entrypoints, wrong hash lengths, uppercase hex, dotfiles, and traversal', () {
      for (final mutableOrInvalid in <String>[
        '',
        '/',
        '//components/user-card.00000042a1b2c3d4.webui.js',
        'components//user-card.00000042a1b2c3d4.webui.js',
        'user-card.webui.js',
        'user-card.00000042a1b2c3d4.webui.js', // missing components/ parent
        'other/user-card.00000042a1b2c3d4.webui.js',
        'packs/home-page.0123456789abcdef.json', // missing _webui/ grandparent
        '/_webui/packs/shared.json', // unhashed shared pack
        '/_webui/packs/shared.0123456789abcde.json', // 15 hex chars
        '/_webui/packs/shared.0123456789abcdef0.json', // 17 hex chars
        '/_webui/packs/shared.0123456789ABCDEF.json', // uppercase hex
        'lazy.webui.js',
        'index.js',
        'protocol.bin',
        'components/user-card.00000042A1B2C3D4.webui.js', // uppercase hex
        'components/user-card.00000042a1b2c3d.webui.js', // 15 hex chars
        'app.1a2b3c4.webui.css', // 7 hex chars
        'app.1A2B3C4D.webui.css', // uppercase hex
        '.1a2b3c4d.webui.css', // empty <name> prefix
        '.hidden.1a2b3c4d.webui.css', // dotfile
        '../app.1a2b3c4d.webui.css',
        'components/../app.1a2b3c4d.webui.css',
        'components/./user-card.00000042a1b2c3d4.webui.js',
        'app.1a2b3c4d.webui.css\x00',
        '?only-query',
      ]) {
        expect(
          isImmutableWebUIAsset(mutableOrInvalid),
          isFalse,
          reason: 'Expected false for $mutableOrInvalid',
        );
      }
    });
  });
}
