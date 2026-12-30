# package:webui_shelf

`package:shelf` HTTP delivery, client-router partial JSON negotiation, CSP3
nonce middleware, progressive `<boundary>` HTML streaming (in-order,
out-of-order Declarative Partial Updates, and live `Stream<RenderState>`
feeds), and hardened static asset serving for
[Microsoft WebUI `v3.7.0`](https://github.com/microsoft/webui/releases/tag/v3.7.0),
built on `package:microsoft_webui` (`Dart ^3.14.0`).

## Library Split & Re-Exports

`package:webui_shelf` exposes two public Dart libraries:

1. `package:webui_shelf/webui_shelf.dart` — Pure-Shelf HTTP delivery
   (`WebUIDelivery`, `streamHtml` + `BoundaryResolution` and its six
   `final class` subtypes, `WebUIBoundaryHandler`, `WebUIBoundaryFallback`,
   `WebUIStreamLimiter`, `webuiCspMiddleware`, `acceptsWebUIPartial`,
   `isImmutableWebUIAsset`, and `WebUIStreamDiagnostic`) with zero `dart:io`
   filesystem dependencies. Re-exports `WebUIRenderer`, `HydrationPlugin`,
   `RenderState`, `WebUIDocumentInjection`, `BoundaryDescriptor` (including
   `deferrable`), `BoundaryKey` (`NoBoundaryKey`, `StringBoundaryKey`,
   `NumberBoundaryKey`), `WebUIException`, and `webuiSdkVersion` (`'3.7.0'`) so
   downstream applications only declare `webui_shelf` in `pubspec.yaml`.
2. `package:webui_shelf/io.dart` — Filesystem static-asset `Handler`
   (`createWebUIStaticHandler`) built on `package:shelf_static`, enforcing
   server-artifact containment and WebUI immutable vs. revalidating cache
   headers.

## Installation & Native SDK Setup

### 1. Stage `.webui/sdk` (`3.7.0`) Offline

`package:microsoft_webui`'s Native Assets build hook verifies and bundles
`libwebui_ffi` from `<workspace_root>/.webui/sdk/` with zero network calls.
Download `webui-sdk-3.7.0-<os>-<arch>.tar.gz` from the
[WebUI `v3.7.0` release](https://github.com/microsoft/webui/releases/tag/v3.7.0),
verify its `.sha256` checksum, and extract:

```sh
rm -rf .webui/sdk && mkdir -p .webui/sdk
tar -xzmf webui-sdk-3.7.0-<os>-<arch>.tar.gz -C .webui/sdk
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
  `pubspec.yaml` (`package:microsoft_webui` `v3.7.0` resolves transitively from
  upstream `microsoft/webui` with zero `dependency_overrides` or duplicate
  `microsoft_webui` entries needed):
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
Codex, Copilot) know canonical Microsoft WebUI `v3.7.0` HTML-first authoring,
offline `webui reference --path` lookup, CSP3 nonces, and Shelf streaming
invariants out of the box:

```sh
dart run skills@ get -p webui_shelf --all
```

*(Or install directly from Git via `dart run skills@ add https://github.com/dropbear-software/webui_shelf.git --all`.)*

- **`webui-shelf-setup`** — Project layout, offline `.webui/sdk` `3.7.0` setup, `web/package.json` (`@microsoft/webui*@3.7.0`), `webui build --modules-out web/.webui` + `tsc --noEmit` + `esbuild --splitting --alias:#webui/aot=./web/.webui/aot`, `dart build cli` AOT binaries, and multi-isolate `shared: true` scaling.
- **`webui-shelf-ui-authoring`** — Canonical WebUI `.html` / `.css` / `.ts` rules, `webui reference --path` offline reference loading, `#webui/aot/*` AOT client registration, per-component `.link.css` / `.style.css` / `.module.css` overrides, opt-in `startRuntime` / `startStreaming` capabilities, `<for>` `Object.is` row updates, Light-DOM vs. Shadow-DOM `<boundary>` / `<fallback>` scope, and `webui --format json build` diagnostics.
- **`webui-shelf-routing-and-csp`** — Per-route `WebUIDelivery`, `shelf_router` `HEAD`-before-`GET`, `Cascade(statusCodes: const [404])`, partial JSON `X-WebUI-Style-Inventory` negotiation, `webuiCspMiddleware` (`trustedTypesPolicyName`), and `createWebUIStaticHandler`.
- **`webui-shelf-streaming`** — Unified `delivery.streamHtml` + `BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`), routed Light-DOM `<outlet />` out-of-order DPU `<template for="wb...">`, `WebUIRouter` streamed-chain adoption & `excludePaths`, `WebUIStreamLimiter`, and `WebUIStreamDiagnostic`.

## Quick Start (`shelf_router` + `shelf_io`)

Application routers retain full ownership of URL matching, `:param` extraction,
authentication, data loading, and HTTP status codes (`200`, `404`, `422`):

- Mount static assets and your fallback `404` page in `Router(notFoundHandler: Cascade(statusCodes: const <int>[404])...)` so intentional domain `404`s (such as `/users/999`) and `405` responses are never discarded by `Cascade`'s default `[404, 405]` filter.
- Register explicit `router.head(...)` before `router.get(...)` on buffered SSR routes so `shelf_router` preserves `HEAD` `Content-Length`, and use `router.all(...)` on streaming endpoints.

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
    ..head('/', home)
    ..get('/', home)
    ..all(
      '/stream',
      const Pipeline()
          .addMiddleware(limiter.middleware)
          .addHandler(
            (req) => delivery.streamHtml(
              req,
              initialState: RenderState.fromMap(<String, Object?>{
                ...shellState(req),
                'streaming': true,
              }),
              resolveTimeout: const Duration(seconds: 2),
              onBoundary: (boundary) => switch (boundary.name) {
                'fast-cache' => BoundaryResolution.inline(
                  RenderState.fromMap(const <String, Object?>{
                    'fastCache': 'Ready',
                  }),
                ),
                'shell-summary' => const BoundaryResolution.inlineCurrent(),
                'slow-report' => BoundaryResolution.defer(loadSlowReport()),
                _ => const BoundaryResolution.inline(RenderState.empty()),
              },
            ),
          ),
    );

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(webuiCspMiddleware())
      .addHandler(router.call);

  await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 8080);
}

Future<RenderState> loadSlowReport() async =>
    RenderState.fromMap(const <String, Object?>{'slowReport': 'Complete'});
```

## Browser Runtime & Streaming Coordinator (`v3.7.0`)

Install `@microsoft/webui@3.7.0`, `@microsoft/webui-framework@3.7.0`, and
`@microsoft/webui-delivery@3.7.0` in `web/package.json`, emit AOT client modules
with `webui build --modules-out web/.webui`, and bundle your `<head>` streaming
coordinator (`web/streaming.ts`, gated via `<if condition="streaming">` in
`web/index.html`) alongside your end-of-`<body>` application entry
(`web/index.ts`) with `esbuild --splitting --alias:#webui/aot=./web/.webui/aot`:

```ts
// web/streaming.ts — <head> async coordinator on streamed pages
import { startStreaming } from '@microsoft/webui-framework/streaming-runtime.js';
import { streamingSpans } from '@microsoft/webui-framework/streaming/spans.js';
import { streamingStaticHosts } from '@microsoft/webui-framework/streaming/static-hosts.js';
import { streamingStyles } from '@microsoft/webui-framework/streaming/styles.js';

startStreaming({
  spans: streamingSpans,
  styles: streamingStyles,
  staticHosts: streamingStaticHosts(() =>
    Promise.all([
      import('@microsoft/webui-framework/styles/style.js'),
      import('@microsoft/webui-framework/static-hosts.js'),
    ]).then(([{ inlineStyles }, { staticHosts }]) => {
      inlineStyles();
      staticHosts();
    }),
  ),
});
```

```ts
// web/index.ts — end-of-<body> runtime + client router (buffered & streamed routes)
import { startRuntime } from '@microsoft/webui-framework/runtime.js';
import { staticHosts } from '@microsoft/webui-framework/static-hosts.js';
import { inlineStyles } from '@microsoft/webui-framework/styles/style.js';
import {
  WebUIRouter,
  navigationCache,
  routeBoundaries,
  viewTransitions,
} from '@microsoft/webui-delivery/router.js';
import { registerAotClient } from '#webui/aot/entry.client.mjs';
import { loadRouteAotClient } from '#webui/aot/routes.client.mjs';
import './app-counter/app-counter.js';
import './telemetry-feed/telemetry-feed.js';

startRuntime({
  client: registerAotClient,
  aotRoutes: loadRouteAotClient,
  styles: inlineStyles,
  staticHosts,
});

new WebUIRouter().start({
  aotRoutes: loadRouteAotClient,
  boundaries: routeBoundaries,
  cache: navigationCache(),
  excludePaths: ['/stream'],
  transitions: viewTransitions,
});
```

## CSP3 Nonce Middleware (`webuiCspMiddleware`)

`webuiCspMiddleware` generates 128-bit cryptographic `base64Url` nonces lazily
(performing `0` CSPRNG reads on JSON partial and static responses when
`htmlOnly: true`), validates every nonce against W3C CSP3 `base64-value` syntax
before FFI, and splits CSP3 style directives so `<style nonce="...">` blocks are
gated while `<webui-route style="display: none">` transitions remain permitted:

- **`--css module` builds & `*.module.css` overrides:** Set
  `allowCssModuleDataUris: true` on `WebUICspConfig` to append `data:` strictly
  to `style-src-elem`.
- **External CDN `assetBase`:** Extend `scriptSrc` and `styleSrcElem` (for
  example `["'self'", 'https://cdn.example.com']`).
- **Trusted Types:** Set `trustedTypes: true` (`trustedTypesPolicyName` defaults
  to `'webui'`, which `@microsoft/webui-framework` creates lazily with zero
  client configuration; when overriding `trustedTypesPolicyName` to a custom
  policy name, pair it on the client with
  `trustedTypes: trustedTypesPolicy('<name>')` in `startRuntime` and
  `startStreaming`). Add `'default'` to `extraTrustedTypesPolicies` when
  rendering FAST `<f-template>` string templates.
- **Authored inline scripts:** Read `webuiCspNonceOf(request)` in your shell
  state and bind `<script type="module" nonce="{{cspNonce}}">`.

## Progressive `<boundary>` HTML Streaming (`BoundaryResolution`)

`WebUIDelivery.streamHtml` unifies all WebUI `v3.7.0` `<boundary>` delivery
modes through `sealed class BoundaryResolution`:

- **Inline at HTML cursor (`BoundaryResolution.inline`, `BoundaryResolution.inlineCurrent`):**
  Commits `BoundaryMode.finalMode` HTML directly in order with zero placeholder
  or `<template for>` overhead (`inlineCurrent` renders against retained session
  state via `resumeCurrent` without re-serializing JSON).
- **Out-of-order Declarative Partial Updates (`BoundaryResolution.defer`, `BoundaryResolution.deferCurrent`):**
  Flushes `<fallback>` (or `<?marker>`) and the document shell immediately on
  Document TreeScope (Light DOM) boundaries (`boundary.deferrable == true` —
  entry documents, Light-DOM components, and routed `<outlet />` descendants),
  then emits `<template for="wb{id}">` patches at `body_end` in completion order
  (automatically falling back to inline cursor resolution on ShadowRoot-enclosed
  boundaries where `!boundary.deferrable`).
- **Live reactive feeds (`BoundaryResolution.updatable`, `BoundaryResolution.updatableCurrent`):**
  Commits in `BoundaryMode.updatable` (defaulting to `defer: true` so sibling
  `Stream<RenderState>` feeds multiplex concurrently at `body_end`, and
  automatically downgrading the 129th committed updatable boundary to
  `BoundaryMode.finalMode`) and demand-paces `session.update` chunks with full
  `onPause` / `onResume` / `onCancel` propagation.
- **Timeouts, Concurrency & Diagnostics:** Enforces a single per-boundary
  pre-commit `resolveTimeout` budget (with optional `onBoundaryFallback`),
  `maxPauseDuration` slow-loris eviction (`30s` default), `Zone.current`
  propagation, fail-closed post-commit truncation, isolate-local
  `WebUIStreamLimiter.middleware` (`activeStreams`, `peakActiveStreams`,
  `rejected503Count`), and typed `WebUIStreamDiagnostic` callbacks.

## Static Asset Security (`package:webui_shelf/io.dart`)

Keep `protocol.bin` and bundler intermediate outputs outside your public asset
directory (`dist/public`). As defense in depth, `createWebUIStaticHandler`
blocks `protocol.bin`, `sdk.json`, `webui.toml`, `projection.json`,
`webui-projection.json`, native libraries (`*.so`, `*.so.*`, `*.a`, `*.dylib`,
`*.dll`, `*.lib`, `*.pdb`), bundler lazy sidecars (`lazy.webui.js` and
`lazy.*.webui.js`), `--emit-js-ssr` server modules (`*.ssr.mjs`), TypeScript
declarations (`*.d.ts`, `*.d.mts`, `*.d.cts`), disabled `*.map`, dotfiles
(unless `allowWellKnown: true`), percent-encoded path tricks, Windows NTFS 8.3
short-name aliases, and inner symlinks with `404 Not Found`.

Content-addressed `_webui/packs/<owner>.<16-hex>.json` (including deduplicated
`_webui/packs/shared.<16-hex>.json` packs),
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
