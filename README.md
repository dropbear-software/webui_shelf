# package:webui_shelf

`package:shelf` HTTP delivery, client-router partial JSON negotiation, CSP3
nonce middleware, progressive `<boundary>` HTML streaming, and hardened static
asset serving for [Microsoft WebUI](https://github.com/microsoft/webui), built
on `package:microsoft_webui` (`Dart ^3.14.0`).

## Library Split & Re-Exports

`package:webui_shelf` exposes two public Dart libraries:

1. `package:webui_shelf/webui_shelf.dart` — Pure-Shelf HTTP delivery
   (`WebUIDelivery`, `/_webui/templates`, `streamHtml`, `streamSession`,
   `WebUIStreamLimiter`, `webuiCspMiddleware`, `acceptsWebUIPartial`,
   `isImmutableWebUIAsset`, and `WebUIStreamDiagnostic`) with zero `dart:io`
   filesystem dependencies. Re-exports `WebUIRenderer`, `HydrationPlugin`,
   `RenderState`, `WebUIDocumentInjection`, `BoundaryDescriptor`, `BoundaryKey`
   (`NoBoundaryKey`, `StringBoundaryKey`, `NumberBoundaryKey`),
   `BoundaryResolver`, `WebUIException`, and `webuiSdkVersion` so downstream
   applications only declare `webui_shelf` in `pubspec.yaml`.
2. `package:webui_shelf/io.dart` — Filesystem static-asset `Handler`
   (`createWebUIStaticHandler`) built on `package:shelf_static`, enforcing
   server-artifact containment and WebUI immutable vs. revalidating cache
   headers.

## Installation & Native SDK Setup

### 1. Stage `.webui/sdk` Offline

`package:microsoft_webui`'s Native Assets build hook verifies and bundles
`libwebui_ffi` from `<workspace_root>/.webui/sdk/` with zero network calls:

```sh
mkdir -p .webui/sdk
tar -xzmf webui-sdk-<version>-<os>-<arch>.tar.gz -C .webui/sdk
```

Contributors working against a local `microsoft/webui` Rust checkout
(`cargo build --release -p microsoft-webui-cli -p microsoft-webui-ffi`) can
stage `.webui/sdk/` cross-platform without triggering `hooks_runner`:

```sh
dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui
```

### 2. Add `webui_shelf`

- **Git dependency (pre-`pub.dev` release):**
  Depend on `webui_shelf` via a single `git:` block in your application's
  `pubspec.yaml` (`package:microsoft_webui` resolves transitively from upstream
  `microsoft/webui` with zero `dependency_overrides` or duplicate `microsoft_webui`
  entries needed):
  ```yaml
  dependencies:
    shelf: ^1.4.2
    webui_shelf:
      git:
        url: https://github.com/dropbear-software/webui_shelf.git
        ref: main
  ```
- **Once published to `pub.dev`:**
  ```yaml
  dependencies:
    shelf: ^1.4.2
    webui_shelf: ^0.1.0
  ```

### 3. Install Bundled AI Agent Skills (Optional)

`package:webui_shelf` ships four modular [Agent Skills](https://dart.dev/ai/package-skills)
under `skills/` so coding agents (Antigravity, Gemini CLI, Claude Code, Cursor,
Codex, Copilot) know canonical Microsoft WebUI HTML-first authoring, offline
`webui reference --path` lookup, CSP3 nonces, and Shelf streaming invariants out
of the box:

```sh
dart run skills@ get -p webui_shelf --all
```

*(Or install directly from Git via `dart run skills@ add https://github.com/dropbear-software/webui_shelf.git --all`.)*

- **`webui-shelf-setup`** — Project layout, offline `.webui/sdk` setup, two-step `webui build` + code-split browser bundling, `dart build cli` AOT binaries, and multi-isolate `shared: true` scaling.
- **`webui-shelf-ui-authoring`** — Canonical WebUI `.html` / `.css` / `.ts` rules, `webui reference --path` offline reference loading, scriptless vs. `WebUIElement` islands, Light vs. Shadow DOM, and `webui --format json build` diagnostics.
- **`webui-shelf-routing-and-csp`** — Per-route `WebUIDelivery`, `shelf_router` `HEAD`-before-`GET`, `Cascade(statusCodes: const [404])`, partial JSON navigation, `webuiCspMiddleware`, and `createWebUIStaticHandler`.
- **`webui-shelf-streaming`** — Tier 1 `streamHtml` and Tier 2 `streamSession` (`slot.update`), top-level boundary-spanning route rules, `WebUIRouter` `excludePaths`, `WebUIStreamLimiter`, and `WebUIStreamDiagnostic`.

## Quick Start (`shelf_router` + `shelf_io`)

Application routers retain full ownership of URL matching, `:param` extraction,
authentication, data loading, and HTTP status codes (`200`, `404`, `422`):

- Mount static assets and your fallback `404` page in `Router(notFoundHandler: Cascade(statusCodes: const <int>[404])...)` so intentional domain `404`s (such as `/users/999`) and `405` responses are never discarded by `Cascade`'s default `[404, 405]` filter.
- Register explicit `router.head(...)` before `router.get(...)` on buffered SSR routes so `shelf_router` preserves `HEAD` `Content-Length`, and use `router.all(...)` on `/_webui/templates` and streaming endpoints.

```dart
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/webui_shelf.dart';

Future<void> main() async {
  final renderer = WebUIRenderer.fromFileSync('dist/protocol.bin');
  final delivery = WebUIDelivery(renderer); // Optional: basePath: '/my-app'
  final limiter = WebUIStreamLimiter(maxConcurrentStreams: 64);

  Map<String, Object?> shellState(Request req) => <String, Object?>{
    'cspNonce': webuiCspNonceOf(req) ?? '',
    'navTitle': 'My App',
  };

  Future<Response> home(Request req) async => delivery.renderRoute(
    req,
    htmlShellState: () => shellState(req),
    partialState: () => const <String, Object?>{'title': 'Home'},
  );

  final notFound = Cascade(statusCodes: const <int>[404])
      .add(createWebUIStaticHandler('dist/public'))
      .add(
        (req) => delivery.renderRoute(
          req,
          requestPath: '/',
          statusCode: 404,
          htmlShellState: () => shellState(req),
          partialState: () => const <String, Object?>{'title': 'Not Found'},
        ),
      )
      .handler;

  final router = Router(notFoundHandler: notFound)
    ..all('/_webui/templates', delivery.templatesHandler)
    ..head('/', home)
    ..get('/', home)
    ..all(
      '/stream',
      const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              initialState: RenderState.fromMap(shellState(req)),
              resolveTimeout: const Duration(seconds: 2),
              onBoundary: (boundary) async =>
                  RenderState.fromMap(<String, Object?>{'slot': boundary.name}),
            ),
          ),
    );

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(webuiCspMiddleware())
      .addHandler(router.call);

  await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 8080);
}
```

## CSP3 Nonce Middleware (`webuiCspMiddleware`)

`webuiCspMiddleware` generates 128-bit cryptographic `base64Url` nonces lazily
(performing `0` CSPRNG reads on JSON partial and static responses when
`htmlOnly: true`), validates every nonce against W3C CSP3 `base64-value` syntax
before FFI, and splits CSP3 style directives so `<style nonce="...">` blocks are
gated while `<webui-route style="display: none">` transitions remain permitted:

- **`--css module` builds:** Set `allowCssModuleDataUris: true` on
  `WebUICspConfig` to append `data:` strictly to `style-src-elem`.
- **External CDN `assetBase`:** Extend `scriptSrc` and `styleSrcElem` (for
  example `["'self'", 'https://cdn.example.com']`).
- **Trusted Types:** Set `trustedTypes: true` (`trusted-types webui`); add
  `'default'` to `extraTrustedTypesPolicies` when rendering FAST `<f-template>`
  string templates.
- **Authored inline scripts:** Read `webuiCspNonceOf(request)` in your shell
  state and bind `<script type="module" nonce="{{cspNonce}}">`.

## Progressive `<boundary>` HTML Streaming

- **Tier 1 (`delivery.streamHtml`):** Resolves `<boundary>` slots in final mode
  with `Zone.current` propagation, `resolveTimeout` + `onBoundaryFallback`,
  `shelf.io.buffer_output: false`, `X-Accel-Buffering: no`, and 30-second
  `maxPauseDuration` slow-loris eviction.
- **Tier 2 (`delivery.streamSession`):** Exposes a single-driver
  `WebUIShelfStreamController` (`resumeUpdatable`, `slot.update`, `advance`, and
  `resumeFinal`) for live out-of-band `<boundary>` updates, automatically
  downgrading the 129th updatable boundary to final mode.
- **Concurrency & Diagnostics:** Wrap streaming routes with
  `WebUIStreamLimiter.middleware` (`activeStreams`, `peakActiveStreams`,
  `rejected503Count`) and observe post-header outcomes via
  `WebUIDelivery(renderer, onStreamDiagnostic: ...)`.

## Static Asset Security (`package:webui_shelf/io.dart`)

Keep `protocol.bin` and bundler intermediate outputs outside your public asset
directory (`dist/public`). As defense in depth, `createWebUIStaticHandler`
blocks `protocol.bin`, `sdk.json`, native libraries (`*.so`, `*.so.*`, `*.a`,
`*.dylib`, `*.dll`, `*.lib`, `*.pdb`), `lazy.webui.js`, `*.d.ts`, disabled
`*.map`, dotfiles (unless `allowWellKnown: true`), percent-encoded path tricks,
Windows NTFS 8.3 short-name aliases, and inner symlinks with `404 Not Found`.

Content-addressed `_webui/packs/<owner>.<16-hex>.json`,
`components/<stem>.<16-hex>.webui.js`, and `<name>.<8-hex>.webui.css` files
receive `Cache-Control: public, max-age=31536000, immutable`, while mutable
assets receive `Cache-Control: no-cache` with `ETag` / `304 Not Modified`
support.

## Multi-Isolate Production Scaling

`WebUIRenderer`, `WebUIDelivery`, and `WebUIStreamLimiter` are single-isolate
and hold zero global locks. Scale across CPU cores by spawning worker isolates
bound with `shared: true`:

```dart
import 'dart:io';
import 'dart:isolate';

import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:webui_shelf/webui_shelf.dart';

Future<void> serveWorker(int _) async {
  final renderer = WebUIRenderer.fromFileSync('dist/protocol.bin');
  final delivery = WebUIDelivery(renderer);
  final limiter = WebUIStreamLimiter(maxConcurrentStreams: 64);
  // Build your isolate-local Router + Pipeline...
  final server = await HttpServer.bind(
    InternetAddress.anyIPv4,
    8080,
    shared: true,
  );
  shelf_io.serveRequests(server, (req) => delivery.render(req));
}

Future<void> main() async {
  final workers = Platform.numberOfProcessors;
  await Future.wait(
    List<Future<Isolate>>.generate(
      workers - 1,
      (i) => Isolate.spawn(serveWorker, i + 1),
    ),
  );
  await serveWorker(0);
}
```
