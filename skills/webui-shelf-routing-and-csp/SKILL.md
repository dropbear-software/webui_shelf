---
name: webui-shelf-routing-and-csp
description: >-
  Use when wiring package:shelf routes, shelf_router parameters, client-router
  partial JSON navigation (X-WebUI-Style-Inventory), progressive streamHtml
  routes, 404/422 error responses, Content-Security-Policy (CSP3) nonces and
  Trusted Types policies, or static asset serving with package:webui_shelf on
  WebUI v3.7.0.
---

# Shelf Routing, Partial JSON Navigation, CSP3 Nonces, and Static Assets

## Core Routing Rule: Explicit Per-Route Handlers Only

- **Never mount `WebUIDelivery.render` or `renderRoute` as a catch-all wildcard route.** `libwebui_ffi` does not reject unknown URLs over C FFI and returns `200 OK` HTML or JSON bytes even when no `<route>` matched, turning unknown paths into soft `200`s and hijacking `/api/*` JSON routes.
- Keep URL matching, `<param>` extraction, authentication, database loading, and HTTP status codes (`200`, `404`, `422`) inside explicit `shelf_router` handlers.

## Choosing the Right `WebUIDelivery` Method

| Method | Content Negotiation | Best Use Case |
| --- | --- | --- |
| `delivery.renderRoute(...)` | Negotiates `Accept: application/json` (`PartialResponse` JSON) vs. full HTML | Standard `WebUIRouter` routes with separate `htmlShellState` (skipped on `200` partials) and `partialState` |
| `delivery.render(...)` | Negotiates partial JSON vs. full HTML from one `RenderState` | Routes using pre-encoded `const RenderState.fromUtf8(...)` or `RenderState.fromJson(...)` |
| `delivery.renderHtml(...)` | Always renders full HTML (ignores `Accept: application/json`) | `POST` `422` form validation re-renders, non-router pages, or standalone error documents |
| `delivery.streamHtml(...)` | Progressive UTF-8 HTML `<boundary>` stream via `BoundaryResolution` (short-circuits partial `Accept` to empty `200` `text/html`) | In-order, out-of-order DPU (`<template for="wb...">`), and live `Stream<RenderState>` updatable streaming routes (list in `WebUIRouter` `excludePaths`) |

- **Partial style-inventory negotiation (`X-WebUI-Style-Inventory`):** Negotiated routes emit `Vary: Accept, X-WebUI-Style-Inventory` and validate `X-WebUI-Style-Inventory` (accepting raw even-length hex or build-guarded `<buildId>:<hex>` tokens, and rejecting malformed headers with `400` `{"error":"invalid X-WebUI-Style-Inventory"}` before FFI) so `libwebui_ffi` omits already-loaded `componentStyles.resources` on repeat navigations. For cross-origin CORS allowlists, `webuiDeliveryRequestHeaders` lists `['X-WebUI-Style-Inventory', 'X-WebUI-Build', 'X-WebUI-Prefetch']`.
- **Non-`200` partial short-circuit:** When `statusCode != 200` (for example `statusCode: 404` on `/users/999`), `render` and `renderRoute` automatically return `{}` JSON with `0` state-callback or FFI work when `acceptsWebUIPartial` is `true` (allowing `WebUIRouter` to mount the route's `error="route-error"` boundary), while rendering the full SSR `404` HTML page on direct browser document requests (`Accept: text/html`).
- **Reserved `"$webui"` injection channel:** Never place `"$webui"` in a `Map` passed to `RenderState.fromMap` or `renderRoute` (throws `ArgumentError`). Pass trusted build-time markup or `assetBase` via `WebUIDocumentInjection` (`injection:` parameter).

## Three Mandatory `shelf_router` & `Cascade` Rules

1. **Register `router.head(...)` immediately before `router.get(...)` on buffered SSR routes:**
   `shelf_router`'s automatic `HEAD` fallback strips the body and overwrites `Content-Length` with `0`. Registering `..head('/path', handler)` before `..get('/path', handler)` lets `WebUIDelivery` preserve the exact `GET` byte `Content-Length` on `HEAD` responses (including `400` partial validation errors).
2. **Place `Cascade(statusCodes: const <int>[404])` inside `Router(notFoundHandler: ...)`:**
   - Never wrap the entire `Router` inside a default `Cascade()`! Shelf's default `Cascade()` intercepts both `404` and `405`, which discards intentional domain `404` responses from matched routes (like `/users/999`) and overwrites `405 Method Not Allowed` (`Allow: GET, HEAD`) from streaming endpoints.
   - Always pass `statusCodes: const <int>[404]` to the `notFoundHandler` `Cascade` chaining `createWebUIStaticHandler('dist/public')` into your fallback `404` HTML handler.
3. **Mount streaming endpoints with `router.all`:**
   Use `..all('/stream', streamHandler)` so `GET` and `HEAD` succeed while `POST`/`PUT`/`DELETE` receive `405` with `Allow: GET, HEAD`.

## CSP3 Nonce Middleware (`webuiCspMiddleware`)

- Add `webuiCspMiddleware()` in the outer Shelf `Pipeline` before `router.call`.
- `WebUIDelivery` automatically reads `webuiCspNonceOf(request)` and passes it to `libwebui_ffi` (stamping `<meta name="webui-nonce">`, `#webui-data`, compiler-emitted `<style>` tags, and hoisted `<link rel="preload">` tags).
- Expose `'cspNonce': webuiCspNonceOf(request) ?? ''` in `htmlShellState` so authored `<script type="module" ... nonce="{{cspNonce}}">` tags in `index.html` receive the identical nonce. Never pass a conflicting explicit `nonce:` argument to `WebUIDelivery` when middleware is active (throws `ArgumentError`).
- **Same-origin `esbuild --splitting` chunks:** Under `--splitting`, `@microsoft/webui-framework`'s dynamic `import('./streaming-dpu-fallback.js')`, `import('@microsoft/webui-framework/static-hosts.js')`, and per-route AOT client chunks (`#webui/aot/routes.client.mjs`) emit same-origin ES module chunks in `dist/public/` covered by `script-src 'self' 'nonce-<N>'` without weakening CSP3 directives.
- **Lazy CSPRNG optimization:** With default `htmlOnly: true`, JSON partials and static assets perform `0` `Random.secure()` reads and emit no redundant CSP header.
- **CSP3 style split:** `webuiCspMiddleware` emits `style-src-elem 'self' 'nonce-<N>'` (gating `<style>` tags and `<link>` stylesheets without `'unsafe-inline'`) alongside `style-src-attr 'unsafe-inline'` (required because `<webui-route>` toggles inactive routes with `style="display: none"`).
- **CSS strategy & Trusted Types options (`WebUICspConfig`):**
  - `--css module` builds or `*.module.css` per-component overrides: set `allowCssModuleDataUris: true` (adds `data:` strictly to `style-src-elem`).
  - External CDN `assetBase`: extend `scriptSrc: ["'self'", 'https://cdn.example.com']` and `styleSrcElem: ["'self'", 'https://cdn.example.com']`.
  - Trusted Types: set `trustedTypes: true`. Default `trustedTypesPolicyName: 'webui'` emits `trusted-types webui` and works automatically with zero client setup. If overriding `trustedTypesPolicyName` to a custom policy name (validated at startup), pair it on the client with `trustedTypes: trustedTypesPolicy('<name>')` (`trustedTypesPolicy` from `@microsoft/webui-framework/runtime.js` for `startRuntime(...)` and `@microsoft/webui-framework/streaming-runtime.js` for `startStreaming(...)`, also re-exported from `@microsoft/webui-framework`). Add `'default'` to `extraTrustedTypesPolicies` only when rendering FAST `<f-template>` strings.

## Hardened Static Serving (`createWebUIStaticHandler`)

- Import `package:webui_shelf/io.dart` and pass `dist/public` (never the package root containing `pubspec.yaml`, which throws `ArgumentError`).
- Automatically blocks `protocol.bin`, `sdk.json`, `webui.toml`, `projection.json`, `webui-projection.json`, native libraries (`*.so`, `*.so.*`, `*.a`, `*.dylib`, `*.dll`, `*.lib`, `*.pdb`), bundler lazy sidecars (`lazy.webui.js` and owner-split `lazy.*.webui.js`, while allowing `<lazy-*>` component bundles like `lazy-card.webui.js`), `--emit-js-ssr` server modules (`*.ssr.mjs`), TypeScript declarations (`*.d.ts`, `*.d.mts`, `*.d.cts`), disabled `*.map`, dotfiles (unless `allowWellKnown: true`), inner symlinks, percent-encoded path tricks, and Windows NTFS 8.3 aliases with `404 Not Found` (while keeping legitimate `*.client.mjs` browser chunks and opt-in Service Worker WASM shards `shards.json`, `shell.*.bin`, and `shard.*.bin` servable).
- Automatically sets `Cache-Control: public, max-age=31536000, immutable` on `_webui/packs/<owner>.<16-lower-hex>.json` (including deduplicated `_webui/packs/shared.<16-lower-hex>.json` packs), `components/<stem>.<16-lower-hex>.webui.js`, and `<name>.<8-lower-hex>.webui.css`, and `Cache-Control: no-cache` (with `ETag` / `304`) on mutable assets.

## Complete `shelf_router` + CSP3 + Static Wiring Example

```dart
import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/webui_shelf.dart';

Handler buildAppHandler({
  required WebUIDelivery delivery,
  required String publicDir,
}) {
  Map<String, Object?> shellState(Request request) => <String, Object?>{
    'cspNonce': webuiCspNonceOf(request) ?? '',
  };

  FutureOr<Response> homeHandler(Request request) => delivery.renderRoute(
    request,
    htmlShellState: () => shellState(request),
    partialState: () => const <String, Object?>{
      'title': 'Home',
      'headline': 'Welcome',
      'count': 1,
    },
  );

  FutureOr<Response> userHandler(Request request, String id) async {
    final user = await findUser(id);
    if (user == null) {
      return delivery.renderRoute(
        request,
        statusCode: 404,
        htmlShellState: () => shellState(request),
        partialState: () => <String, Object?>{
          'title': 'User Not Found',
          'userId': id,
          'userName': 'Unknown User',
        },
      );
    }
    return delivery.renderRoute(
      request,
      htmlShellState: () => shellState(request),
      partialState: () => <String, Object?>{
        'title': user.name,
        'userId': id,
        'userName': user.name,
      },
    );
  }

  final notFound = Cascade(statusCodes: const <int>[404])
      .add(createWebUIStaticHandler(publicDir))
      .add(
        (Request request) => delivery.renderRoute(
          request,
          requestPath: '/',
          statusCode: 404,
          htmlShellState: () => shellState(request),
          partialState: () => const <String, Object?>{
            'title': '404 Not Found',
            'headline': 'Page Not Found',
            'count': 0,
          },
        ),
      )
      .handler;

  final router = Router(notFoundHandler: notFound)
    ..head('/', homeHandler)
    ..get('/', homeHandler)
    ..head('/users/<id>', userHandler)
    ..get('/users/<id>', userHandler);

  return const Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(webuiCspMiddleware())
      .addHandler(router.call);
}

Future<({String name})?> findUser(String id) async =>
    id == '42' ? (name: 'Ada Lovelace') : null;

Future<void> main() async {
  final renderer = WebUIRenderer.fromFileSync('dist/protocol.bin');
  final delivery = WebUIDelivery(renderer);
  final server = await shelf_io.serve(
    buildAppHandler(delivery: delivery, publicDir: 'dist/public'),
    InternetAddress.loopbackIPv4,
    8080,
  );
  stdout.writeln('Listening on http://127.0.0.1:${server.port}');
}
```
