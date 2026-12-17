# package:webui_shelf — Shelf HTTP Delivery for Microsoft WebUI

*   **Author:** Mark
*   **Status:** Approved (Baseline `0.1.0`; streaming, static denylist, `v3.6.0` dependency pin, and standalone public-npm `example/web` updated by [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md))
*   **Date:** 2026-12-12

> [!NOTE]
> **WebUI `v3.6.0` Alignment Update ([webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md)):**
> Before initial `0.1.0` publication, `package:webui_shelf` was aligned with upstream Microsoft WebUI `v3.6.0`:
> 1. `pubspec.yaml` pins `package:microsoft_webui` to Git release tag `v3.6.0` (paired with `.webui/sdk` `3.6.0`), and `example/web/` resolves `@microsoft/webui*@3.6.0` from the public npm registry instead of ambient `.d.ts` stubs or sibling `../webui` paths.
> 2. Two-tier `streamHtml` (`BoundaryResolver`) + `streamSession` (`WebUIShelfStreamController`, `WebUIUpdatableSlot`) was replaced by unified `WebUIDelivery.streamHtml` + `sealed class BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`).
> 3. `createWebUIStaticHandler` additionally blocks `v3.6.0` non-public build outputs (`lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, `*.d.cts`), while `isImmutableWebUIAsset` covers deduplicated `_webui/packs/shared.<16-lower-hex>.json` packs.

--------------------------------------------------------------------------------

## Overview

Microsoft WebUI compiles HTML templates, CSS stylesheets, and Web Component declarations ahead of time into a binary render program (`protocol.bin`). At runtime, WebUI's Rust engine combines `protocol.bin` with per-request JSON state to produce server-rendered HTML, route-navigation JSON diffs, on-demand `<template>` payloads, and progressive `<boundary>` HTML streams without running a JavaScript runtime on the server.

Upstream `package:microsoft_webui` ([microsoft/webui#747](https://github.com/microsoft/webui/pull/747), `dart/pubspec.yaml` version `3.5.1` on the pre-merge branch and targeting Dart `3.14+` and WebUI `3.6.0+` upon first published release) binds WebUI's C Foreign Function Interface (`libwebui_ffi`) and bundles the verified native shared library via Dart Native Assets build hooks. By design, `package:microsoft_webui` owns only native protocol loading, single-isolate handle lifecycles, JSON state staging, and raw UTF-8 byte or stream generation. It excludes HTTP frameworks, headers, content negotiation, static file serving, and Content Security Policy (CSP) management.

`package:webui_shelf` provides the HTTP delivery and server-integration layer for `package:shelf` applications built on `package:microsoft_webui`. It is split into two public Dart libraries:

1.  `package:webui_shelf/webui_shelf.dart` — Core `package:shelf` HTTP delivery (`Request` -> `Response` builders, `/_webui/templates` `Handler`, progressive `<boundary>` streaming adapters, isolate-local stream concurrency `Middleware`, CSP3 nonce `Middleware`, asset cache-policy classifiers, post-header streaming diagnostics, and `show`-filtered `microsoft_webui` value-type re-exports) with zero `dart:io` filesystem or OS-process dependencies.
2.  `package:webui_shelf/io.dart` — Filesystem static-asset `Handler` built on `package:shelf_static`, enforcing server-artifact blocking, symlink and short-name containment, and WebUI immutable vs. revalidating cache headers.

## The Problem

### Current Practice and Its Limits

Applications integrating `package:microsoft_webui` with `package:shelf` and `shelf_io` must currently implement six protocol and security layers manually:

1.  **Client-router partial negotiation and cache-header safety:** WebUI's optional browser router (`@microsoft/webui-delivery`) intercepts link clicks and fetches the target URL with `Accept: application/json` (or `Accept: application/x-ndjson, application/json`) plus an `X-WebUI-Inventory` hex bitmask describing templates and styles the browser already holds. Application authors must parse RFC 9110 `Accept` quality weights (including quoted parameters and wildcards), validate untrusted `X-WebUI-Inventory` strings before C FFI (where malformed hex throws `WebUIException`), merge `Vary: Accept, X-WebUI-Inventory` tokens without overwriting upstream `Vary` headers, separate document-shell state from route-scoped partial state, strip `<base href>` mount prefixes, and skip unnecessary FFI rendering on non-`200` partial responses that `WebUIRouter` aborts unread.
2.  **On-demand component template endpoint (`/_webui/templates`):** When browser code calls `router.ensureLoaded(tag)`, `@microsoft/webui-delivery` sends `GET /_webui/templates?t=<tags>&inv=<hex>`, while custom clients and documentation examples may supply `X-WebUI-Inventory` in request headers. Unhardened handlers fail with unhandled `FormatException` (`500 Internal Server Error`) on invalid percent-encoded query bytes (`?t=%FF`), pass unbounded or malformed tag lists across FFI, or omit `Cache-Control: no-store` and trigger client `buildId` mismatch errors across deployments.
3.  **Progressive `<boundary>` streaming over `shelf_io`:** `shelf_io` enables `HttpResponse.bufferOutput` by default, holding small initial HTML shells in user-space buffers while async `<boundary>` slots resolve. Opening a native `WebUIStreamingSession` *before* returning `shelf.Response(200)` leaks native memory or concurrency slots whenever an outer Shelf middleware (CORS, auth, conditional headers, rate limiting) discards an unsubscribed `Response`. Deferring execution to `StreamController.onListen` avoids leaks, but runs outside the Shelf middleware call stack (losing Dart `Zone` distributed-tracing context and recording post-header failures as `HTTP 200 OK` in access logs), requires ~30-second slow-loris pause deadlines when clients stall TCP receive windows, and must handle WebUI's 128-updatable-boundary cap without truncating active pages.
4.  **CSP3 unescaped-nonce XSS vector and `<webui-route>` inline-style conflict:** In upstream `libwebui_ffi`, buffered `#webui-data` serialization ([crates/webui-handler/src/lib.rs](https://github.com/microsoft/webui/blob/main/crates/webui-handler/src/lib.rs#L2568-L2574)) and CSS-module import maps ([crates/webui-handler/src/css_module.rs](https://github.com/microsoft/webui/blob/main/crates/webui-handler/src/css_module.rs#L41-L45)) write `nonce` verbatim into `<script ... nonce="VALUE">` without HTML entity escaping, while `package:microsoft_webui` checks `nonce` only for interior NUL bytes. An unvalidated custom nonce breaks out of the `<script>` attribute and injects HTML or HTTP headers. Even with a valid cryptographic nonce, WebUI stamps `nonce` onto inline `<style>` tags while `<webui-route>` hides inactive routes using inline `style="display: none"` attributes — which browsers block if a nonce is placed in a single `style-src` directive instead of splitting CSP3 `style-src-elem` from `style-src-attr 'unsafe-inline'`, or if `data:` is omitted from `style-src-elem` when serving `--css module` builds.
5.  **Static build-artifact leakage and cache misconfiguration:** Pointing a generic static handler at `webui build` output risks serving `protocol.bin`, `sdk.json`, native shared libraries, bundler-only `lazy.webui.js` and `*.d.ts` modules, source maps, dotfiles, or symlinks (including uppercase `/PROTOCOL.BIN`, percent-encoded `/%70rotocol.bin`, or Windows 8.3 short-name aliases on case-insensitive volumes). Conversely, serving content-addressed `_webui/packs/<owner>.<16-hex>.json`, `components/<stem>.<16-hex>.webui.js`, and `<name>.<8-hex>.webui.css` without `Cache-Control: public, max-age=31536000, immutable` forfeits immutable browser caching, while omitting `no-cache` revalidation on unhashed `index.js` causes stale client bundles after deploys.
6.  **Pre-`pub.dev` dependency skew and cross-platform SDK staging:** Until `package:microsoft_webui` is published to `pub.dev`, downstream apps consuming `webui_shelf` via Git fail `dart pub get` if forced to declare a second `microsoft_webui` Git block whose ref or URL spelling differs. Contributors developing against a local `microsoft/webui` checkout also need a cross-platform tool to stage `.webui/sdk/` without triggering `hooks_runner` before `.webui/sdk/` exists.

### Proposed Approach and Impact

`package:webui_shelf` addresses these gaps as a stateless Shelf integration package rather than a routing framework. Application handlers and routers (such as `package:shelf_router`) remain authoritative for URL matching, `:param` extraction, authentication, route-scoped data loading, and HTTP status selection (`200`, `404`, `422`). Inside matched routes, developers call `webui_shelf` delivery methods that handle `Accept` negotiation, input validation, `HEAD` semantics, CSP3 nonce synchronization, and progressive `<boundary>` streaming, paired with composable CSP3 and stream-concurrency middleware and a `shelf_static`-backed static-asset handler.

## Goals

*   **Single-root Dart `^3.14.0` package and three-stage Pub lifecycle:** Ship `package:webui_shelf` at the repository root (`dependencies: [microsoft_webui, mime, path, shelf, shelf_static]`) with a runnable `example/main.dart` and cross-platform `tool/stage_local_sdk.dart`. Use `package:microsoft_webui`'s default Tier 3 `<workspace_root>/.webui/sdk/` Native Assets discovery (rather than machine-specific Tier 1 `lib_path` or Tier 2 `sdk_dir` `hooks.user_defines` entries in `pubspec.yaml`), supporting local overrides -> pinned `git:` -> `pub.dev` with zero directory restructuring.
*   **Filtered re-export boundary:** Re-export consumer-facing `package:microsoft_webui` value types from `package:webui_shelf/webui_shelf.dart` via `show` while omitting `RenderOptions`, `WebUIStreamingSession`, `WebUIStreamingStep`, and `BoundaryMode` and encapsulating streaming sessions behind `WebUIShelfStreamController`. Downstream applications declare only `webui_shelf` without a duplicate `microsoft_webui` dependency entry.
*   **Per-route buffered SSR and partial-JSON negotiation by default:** Negotiate RFC 9110 `Accept` headers between full UTF-8 HTML (`text/html; charset=utf-8`) and single-record buffered partials (`application/json` on `200` `GET`/`HEAD`), with lazy shell vs. partial state callbacks and `basePath` mount-prefix stripping. Preserve `Content-Length` on `HEAD`, merge `Vary: Accept, X-WebUI-Inventory` tokens case-insensitively, and short-circuit non-`200` partial requests to `{}` with zero FFI calls.
*   **Hardened `/_webui/templates` Shelf `Handler`:** Enforce `GET`/`HEAD` (`405` otherwise), trap malformed UTF-8 query `FormatException` (`400 Bad Request`), validate `?inv=` and `X-WebUI-Inventory` hex bitmasks (`?inv=` taking precedence), and validate comma-separated custom-element tag names in `?t=`. Emit `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and merged `Vary: X-WebUI-Inventory`.
*   **Two-tier progressive `<boundary>` streaming and concurrency `Middleware`:**
    *   Provide `streamHtml` (`BoundaryMode.finalMode` with `resolveTimeout` and `onBoundaryFallback`) and single-driver `streamSession` (`BoundaryMode.updatable` via `WebUIShelfStreamController` with 30s `maxPauseDuration` slow-loris eviction and automatic 129th-updatable downgrade to `BoundaryMode.finalMode`), holding zero native handles before `onListen`, preserving `Zone.current`, disabling `shelf_io` output buffering, short-circuiting `HEAD` and partial-`Accept` preflights, and reporting typed post-header stream diagnostics.
    *   Provide an isolate-local `WebUIStreamLimiter` Shelf `Middleware` shedding excess concurrent streams with `503 Service Unavailable` and live concurrency gauges while passing buffered responses through untouched.
*   **Strict CSP3 nonce middleware and context reader:** Generate lazy 128-bit cryptographic base64url nonces on demand, validate every generated and caller-supplied nonce against W3C CSP3 `base64-value` syntax before FFI or header serialization, and expose `webuiCspNonceOf(Request)` for authored `<script nonce="{{cspNonce}}">` templates. Split `style-src-elem` from `style-src-attr 'unsafe-inline'`, with opt-in `allowCssModuleDataUris`, custom source origins, Trusted Types (`webui`), and Report-Only mode.
*   **`shelf_static`-backed static asset security (`package:webui_shelf/io.dart`):** Reject `protocol.bin`, `sdk.json`, native libraries, `lazy.webui.js`, `*.d.ts`, disabled `*.map`, dotfiles (unless `allowWellKnown: true`), percent-encoded path tricks, Windows NTFS 8.3 short-name aliases, and inner symlinks with `404 Not Found` responses compatible with `shelf.Cascade`. Apply `Cache-Control: public, max-age=31536000, immutable` to content-addressed WebUI packs/chunks/stylesheets and `Cache-Control: no-cache` to mutable assets on `200`/`206`/`304` responses.
*   **Measurable verification and resource bounds:** Pass `dart analyze --fatal-infos`, `dart format --output=none --set-exit-if-changed .`, unit and `shelf_io` integration suites (`>= 90%` line coverage, `100%` branch coverage on security validators), and an `@Tags(['aot'])` `dart build cli` temporary-consumer test while retaining `package:microsoft_webui`'s ~2.5–4 MiB per-isolate baseline RSS and zero CSPRNG syscalls on non-HTML responses.

## Non-Goals

*   **Catch-all URL routing or path-parameter extraction:** `package:webui_shelf` will not ship a catch-all page handler, parse `:param` route patterns, or turn unmatched URLs into `200 OK` soft-`404` responses.
*   **Multi-record streaming `application/x-ndjson` route partials:** `webui_ffi` only exposes single-record `webui_protocol_render_partial`; streaming NDJSON route partials are out of scope unless upstream C FFI adds multi-record partial streaming.
*   **Concurrent background `<boundary>` patch multiplexing:** Multiplexing background boundary patch streams while advancing subsequent `<boundary>` slots in parallel is out of scope for v0.1; applications use `streamHtml` (`finalMode`) or single-driver `streamSession` (`updatable`).
*   **In-process `protocol.bin` file-watching reloaders and `_WEBUI_APP_CONTROL=stdin-v1` helpers in `lib/`:** Excluded from v0.1 library exports (`webui app dev` uses full host-process restarts via its internal `_WEBUI_APP_CONTROL=stdin-v1` stdin control variable, and `webui.toml` does not yet define a `dart` server target); `example/main.dart` demonstrates standard `SIGINT` / `!Platform.isWindows`-guarded `SIGTERM` server and renderer draining.
*   **Template compilation, JS bundler integration, SDK network downloads, browser live-reload injection, or multi-isolate worker pools in `lib/`:** Compiling templates belongs to the `webui` CLI, SDK acquisition remains offline, `/__webui/livereload` belongs to `webui serve`, and multi-isolate `HttpServer.bind(..., shared: true)` scaling is documented in `README.md`.

## Open Questions

*   None — all scope, streaming-tier, static-policy, CSP3, and packaging decisions are resolved in this specification.

## Critical User Journeys (CUJs)

### CUJ 1: Full-Document SSR and Soft Client-Router Navigation on a Shelf Route

*   **Given**: A `shelf_router` application running an isolate-local `WebUIDelivery` instance loaded with `dist/protocol.bin`, serving a nested `<route>` app (`app-shell` -> `user-detail`) at `/users/<id>`.
*   **When**:
    1.  A browser requests `GET /users/42` with `Accept: text/html,application/xhtml+xml,*/*;q=0.8`.
    2.  From the hydrated page, `WebUIRouter` navigates to `/users/43` by sending `GET /users/43` with `Accept: application/json` and `X-WebUI-Inventory: 03`.
    3.  `WebUIRouter` navigates to a missing record `/users/999` where the Shelf route handler selects `statusCode: 404`.
*   **Then**:
    1.  Request 1 awaits `htmlShellState` and `partialState` sequentially, calls `renderer.renderBytes` with `requestPath: '/users/42'`, and returns `200 OK` with `Content-Type: text/html; charset=utf-8`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`, and `Vary: Accept, X-WebUI-Inventory`.
    2.  Request 2 skips `htmlShellState`, validates `03` as even-length ASCII hex, calls `renderer.renderPartialBytes` with `inventoryHex: '03'`, and returns `200 OK` `Content-Type: application/json` with delta templates/styles, `Cache-Control: no-store`, and `Vary: Accept, X-WebUI-Inventory`.
    3.  Request 3 skips both state builders and FFI rendering, returning `404 Not Found` with body `{}`, `Content-Type: application/json`, and `Vary: Accept, X-WebUI-Inventory` (whereas a direct browser `Accept: text/html` request to `/users/999` renders the full SSR `404` HTML document).

### CUJ 2: Progressive `<boundary>` HTML Streaming Under Timeouts, Live Updates, Backpressure, and Load Shedding

*   **Given**: A Shelf pipeline wrapping streaming routes with `WebUIStreamLimiter` (`maxConcurrentStreams: 64`) and serving `<boundary>` templates over `shelf_io`.
*   **When**:
    1.  A client requests `GET /stream` (`streamHtml`): one `<boundary>` resolves within 40 ms, and a second `<boundary>` exceeds `resolveTimeout` (500 ms) with `onBoundaryFallback` configured.
    2.  A client requests `GET /stream/live` (`streamSession`): the driver commits an updatable `<boundary>`, pushes live `slot.update(patch)` chunks, and calls `controller.advance()`.
    3.  A slow-loris client reads the initial HTML shell on an active stream and stalls its TCP receive window for longer than `maxPauseDuration` (30 s).
    4.  A 65th concurrent streaming `GET` request arrives while 64 streams are active on that isolate.
*   **Then**:
    1.  On `GET /stream`, initial shell bytes flush immediately (`shelf.io.buffer_output: false`, `X-Accel-Buffering: no`, `Cache-Control: no-store`, `Vary: Accept`), `onBoundary` runs inside the caller's captured `Zone`, `onBoundaryFallback` commits fallback state in `BoundaryMode.finalMode` (emitting `WebUIBoundaryFallbackDiagnostic`), and the stream finishes with WebUI's terminal record.
    2.  On `GET /stream/live`, each `slot.update(patch)` flushes an incremental patch chunk returning `true`, and `controller.advance()` emits the closing document tail and terminal record while deactivating open slots (`slot.isActive == false`).
    3.  After 30 seconds of paused backpressure, the driver aborts the stalled stream, closes the native streaming session, releases the `WebUIStreamLimiter` active-stream slot immediately without waiting for TCP keepalive expiry, and emits `WebUIWriteStallTimeoutDiagnostic`.
    4.  The 65th request is rejected before opening any native session with `503 Service Unavailable` and increments `WebUIStreamLimiter.rejected503Count`.

### CUJ 3: Nonce-Enforced CSP3 Delivery Across `<webui-route>`, Authored Scripts, and `--css module`

*   **Given**: A Shelf pipeline configured with `webuiCspMiddleware` (`trustedTypes: true`, and `allowCssModuleDataUris: true` for a `--css module` build) and an authored `index.html` containing `<script type="module" nonce="{{cspNonce}}">`.
*   **When**:
    1.  A browser requests `GET /` (`Accept: text/html`).
    2.  A browser requests `GET /_webui/templates?t=metric-card&inv=01` (`Accept: application/json`).
    3.  Application code passes an invalid custom `nonce: 'bad"nonce'` to a render call.
*   **Then**:
    1.  On `GET /`, the route handler binds `webuiCspNonceOf(request)` into `cspNonce`, the renderer stamps that 128-bit base64url nonce onto `#webui-data`, `<meta name="webui-nonce">`, `<script type="importmap">`, and `<style>` tags, and the middleware attaches `Content-Security-Policy` containing `script-src 'self' 'nonce-<N>'`, `style-src-elem 'self' 'nonce-<N>' data:`, `style-src-attr 'unsafe-inline'`, `base-uri 'self'`, `object-src 'none'`, and `require-trusted-types-for 'script'; trusted-types webui`.
    2.  On `GET /_webui/templates`, the lazy nonce generator is never invoked (`0` `Random.secure()` calls) and no `Content-Security-Policy` header is attached to the JSON response.
    3.  Passing `nonce: 'bad"nonce'` throws an `ArgumentError` synchronously in Dart before crossing into `libwebui_ffi`.

### CUJ 4: Hardened Static Asset Serving and Server-Artifact Blocking

*   **Given**: A `Router` `notFoundHandler` `Cascade(statusCodes: [404])` mounting `createWebUIStaticHandler('dist')` (where `dist/` contains `protocol.bin`, `lazy.webui.js`, `lazy.webui.d.ts`, `index.js`, `index.js.map`, `dialog-box.webui.js`, `components/dialog-box.00000042a1b2c3d4.webui.js`, and `_webui/packs/app-shell.0123456789abcdef.json`).
*   **When**:
    1.  Clients request `/_webui/packs/app-shell.0123456789abcdef.json` and `/components/dialog-box.00000042a1b2c3d4.webui.js`.
    2.  Clients request `/dialog-box.webui.js` and `/index.js` (followed by conditional `If-None-Match` revalidation).
    3.  Clients request `/PROTOCOL.BIN`, `/%70rotocol.bin`, `/components%2f..%2fprotocol.bin`, `/lazy.webui.js`, `/index.js.map`, and `/.env`.
*   **Then**:
    1.  The lazy pack and hashed `components/*.webui.js` chunk return `200 OK` with `X-Content-Type-Options: nosniff` and `Cache-Control: public, max-age=31536000, immutable`.
    2.  `/dialog-box.webui.js` and `/index.js` return `200 OK` with `Cache-Control: no-cache`, `X-Content-Type-Options: nosniff`, and `shelf_static` `ETag` / `Last-Modified` headers (returning `304 Not Modified` on matching `If-None-Match`).
    3.  `/PROTOCOL.BIN`, `/%70rotocol.bin`, `/components%2f..%2fprotocol.bin`, `/lazy.webui.js`, `/index.js.map`, and `/.env` return `404 Not Found` without `immutable` headers so `shelf.Cascade` falls through without leaking file existence.

### CUJ 5: Cross-Platform Local SDK Staging and Standalone AOT Build

*   **Given**: A developer or CI runner with Dart `3.14+` and a locally built `microsoft/webui` checkout (`cargo build --release -p microsoft-webui-cli -p microsoft-webui-ffi`, with no pre-existing `.webui/sdk/`).
*   **When**:
    1.  They run `dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui` and copy `pubspec_overrides.yaml.example` to `pubspec_overrides.yaml` (Stage 1 pre-merge setup).
    2.  They build `example/web` via `dart --packages=tool/empty_package_config.json tool/build_example.dart` (compiling `example/dist/protocol.bin` and code-split `example/dist/public/` entries) and run `WEBUI_SHELF_TEST_PROTOCOL=example/dist/protocol.bin dart test`.
    3.  They run `WEBUI_SHELF_TEST_PROTOCOL=example/dist/protocol.bin dart test --run-skipped -t aot`.
*   **Then**:
    1.  `stage_local_sdk.dart` runs without triggering `hooks_runner`, reads `webuiSdkVersion` from `../webui/dart/lib/src/version.dart`, copies all required platform SDK regular files into `.webui/sdk/`, and writes a schema-1 `sdk.json` with OS-computed lowercase SHA-256 digests.
    2.  `dart test` passes all pure-Shelf unit tests and real-FFI `shelf_io` integration tests against `libwebui_ffi`.
    3.  The `@Tags(['aot'])` test propagates `.webui/sdk` and active Stage 1 `pubspec_overrides.yaml` into a temporary external consumer package, runs `dart pub get` and `dart build cli`, and verifies SSR, partial JSON, progressive streaming, and `404` `/protocol.bin` blocking against the standalone native binary over loopback HTTP.

## Technical Plan (Architecture)

### 1. System Data Flow and Two-Library Module DAG

`package:webui_shelf` separates pure HTTP delivery from `dart:io` filesystem serving so core Shelf handlers, unit tests, and custom asset pipelines never depend on `dart:io` filesystem APIs. Every runtime component is isolate-local with zero module-level mutable state.

```mermaid
flowchart TD
    Client["Browser / WebUIRouter / Reverse Proxy"] --> ShelfIO["shelf_io HttpServer"]
    ShelfIO --> CSP["webuiCspMiddleware (lazy 128-bit nonce + CSP3 headers)"]
    CSP --> Router["Application shelf_router (notFoundHandler: Cascade [404])"]

    Router -->|"router.all /_webui/templates"| Templates["WebUIDelivery.templatesHandler"]
    Router -->|"Matched Buffered Page Route"| Render["WebUIDelivery.render / renderRoute / renderHtml"]
    Router -->|"Matched Streaming Page Route"| Limiter["WebUIStreamLimiter.middleware (503 cap)"]
    Limiter --> Stream["WebUIDelivery.streamHtml / streamSession"]
    Router -->|"Unmatched URL (Cascade [404])"| StaticGate["createWebUIStaticHandler (io.dart)"]

    StaticGate -->|"Decoded-segment denylist + lstat + canonical gate"| ShelfStatic["package:shelf_static (ETag / 304 / Range)"]
    Templates --> FFI["package:microsoft_webui (WebUIRenderer / libwebui_ffi)"]
    Render --> FFI
    Stream -->|"Deferred onListen inside captured Zone"| FFI
```

Internal libraries under `lib/src/` form a strict one-way Directed Acyclic Graph (DAG):

```text
package:webui_shelf/webui_shelf.dart
  ├── src/headers.dart            (HTTP constants, case-insensitive header & Vary merging, path/inventory/tag validators)
  ├── src/negotiation.dart        (RFC 9110 Accept quality-weight parser: acceptsWebUIPartial)
  ├── src/csp.dart                (base64-value nonce validator, lazy request.context nonce, webuiCspMiddleware)
  ├── src/asset_policy.dart       (pure isImmutableWebUIAsset URL/relative-path classifier matching upstream http.ts)
  ├── src/diagnostics.dart        (sealed WebUIStreamDiagnostic hierarchy for post-header streaming outcomes)
  ├── src/concurrency.dart        (WebUIStreamLimiter isolate-local 503 concurrency Middleware + gauges)
  ├── src/streaming.dart          (two-phase preflight, Zone-preserving finalMode & WebUIShelfStreamController drivers)
  └── src/delivery.dart           (WebUIDelivery controller: render, renderRoute, renderHtml, templatesHandler, streamHtml, streamSession)

package:webui_shelf/io.dart
  └── src/io/static_handler.dart  (startup root canonicalization, decoded-segment & canonical denylist, lstat gate, shelf_static decorator)
```

### 2. Public Export Surface and Re-Export Boundary

`package:webui_shelf/webui_shelf.dart` re-exports the consumer-facing value types of `package:microsoft_webui` using an explicit `show` clause:

*   **Re-exported from `package:microsoft_webui`:** `WebUIRenderer`, `HydrationPlugin`, `RenderState`, `WebUIDocumentInjection`, `BoundaryDescriptor`, `BoundaryKey`, `NoBoundaryKey`, `StringBoundaryKey`, `NumberBoundaryKey`, `BoundaryResolver`, `WebUIException`, `webuiSdkVersion`. *(Superseded in `v3.6.0` by [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md): `BoundaryResolver` is omitted in favor of `BoundaryResolution` and `WebUIBoundaryHandler`, and `BoundaryDescriptor` adds `deferrable`.)*
*   **Intentionally omitted from `webui_shelf.dart`:**
    *   `RenderOptions` — omitted so Shelf route helpers never accept a struct whose non-nullable `requestPath = '/'` default masks the incoming `shelf.Request` path or desynchronizes CSP nonces. (`WebUIDelivery` constructs upstream `RenderOptions` internally.)
    *   `WebUIStreamingSession`, `WebUIStreamingStep`, `BoundaryMode` — omitted so callers never hold raw native session pointers or invoke `resume()` / `advance()` / `update()` out of order.

Canonical HTTP constants exported by `webui_shelf.dart`:

*   `webuiHtmlContentType = 'text/html; charset=utf-8'`
*   `webuiJsonContentType = 'application/json'`
*   `webuiImmutableCacheControl = 'public, max-age=31536000, immutable'`
*   `webuiRevalidateCacheControl = 'no-cache'`
*   `webuiNoStoreCacheControl = 'no-store'`
*   `webuiInventoryHeader = 'X-WebUI-Inventory'`
*   `webuiStyleInventoryHeader = 'X-WebUI-Style-Inventory'`
*   `webuiBuildHeader = 'X-WebUI-Build'`
*   `webuiDeliveryRequestHeaders = <String>['X-WebUI-Inventory', 'X-WebUI-Style-Inventory', 'X-WebUI-Build']` — exported for Shelf CORS `Access-Control-Allow-Headers` setup. `@microsoft/webui-delivery` sends `X-WebUI-Style-Inventory` (known component style bitmask) and `X-WebUI-Build` (client build identity) on browser `fetch()` requests alongside `X-WebUI-Inventory`; `libwebui_ffi` consumes only `X-WebUI-Inventory`, so `WebUIDelivery` neither parses the other two headers nor adds them to `Vary`.

### 3. Per-Route Buffered SSR and Partial Negotiation (`WebUIDelivery`)

`WebUIDelivery` is an isolate-local controller wrapping one `WebUIRenderer` instance along with shared route-delivery settings and the optional post-header streaming diagnostic callback:

```dart
// Public API declarations
final class WebUIDelivery {
  WebUIDelivery(
    WebUIRenderer renderer, {
    String defaultEntryId = 'index.html',
    String? basePath,
    String defaultCacheControl = webuiNoStoreCacheControl,
    int maxInventoryHexLength = 4096,
    int maxTemplateTags = 64,
    Duration defaultMaxPauseDuration = const Duration(seconds: 30),
    WebUIStreamDiagnosticCallback? onStreamDiagnostic,
  });

  WebUIRenderer get renderer;
  Handler get templatesHandler;

  Response render(
    Request request, {
    RenderState state = const RenderState.empty(),
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  });

  FutureOr<Response> renderRoute(
    Request request, {
    FutureOr<Map<String, Object?>> Function()? partialState,
    FutureOr<Map<String, Object?>> Function()? htmlShellState,
    WebUIDocumentInjection? injection,
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  });

  Response renderHtml(
    Request request, {
    RenderState state = const RenderState.empty(),
    int statusCode = 200,
    String? entryId,
    String? requestPath,
    String? nonce,
    String? cacheControl,
    Map<String, String>? headers,
  });
}
```

1.  **Synchronous renderer, `entryId`, and `requestPath` / `basePath` preflight:**
    *   Every `WebUIDelivery` method checks `!renderer.isClosed` synchronously (throwing `StateError` if closed) and validates `effectiveEntryId = entryId ?? defaultEntryId` (throwing `ArgumentError` if empty or containing `'\x00'`).
    *   `basePath` is validated at `WebUIDelivery` construction: `null` or `''` disables prefix stripping; any other value must start with `'/'`, must not equal `'/'` or end with `'/'`, and must contain no `'?'`, `'#'`, `'\\'`, `'\x00'`, CR, or LF (throwing `ArgumentError` otherwise).
    *   When `requestPath != null`, it bypasses `basePath` stripping and must start with `'/'` with no `'?'`, `'#'`, `'\\'`, `'\x00'`, CR, or LF (throwing `ArgumentError` synchronously otherwise).
    *   When `requestPath == null`, `WebUIDelivery` reads `request.requestedUri.path` (preserving raw percent-encoding such as `%2F` inside path parameters). If `basePath` is active, it strips `basePath` on an exact segment boundary (`'/my-app'` -> `'/'`; `'/my-app/users/42'` -> `'/users/42'`); if `request.requestedUri.path` does not fall under `basePath`, `render`, `renderRoute`, `renderHtml`, `streamHtml`, and `streamSession` short-circuit immediately without FFI to an empty `Response(statusCode == 200 ? 404 : statusCode)` with `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.
2.  **RFC 9110 `Accept` negotiation (`acceptsWebUIPartial`):**
    *   Ports `partialContentType(accept, { streaming: false })` from [packages/webui/src/http.ts](https://github.com/microsoft/webui/blob/main/packages/webui/src/http.ts#L78-L153) and [crates/webui/src/server.rs](https://github.com/microsoft/webui/blob/main/crates/webui/src/server.rs#L70-L256):
        *   Returns `false` when `Accept` is `null` or whitespace-only.
        *   Splits comma-delimited media ranges and semicolon-delimited parameters outside double-quoted strings (`\"` escapes honored).
        *   Reads the first `q=` parameter per media range: finite numbers in `[0.0, 1.0]` use their parsed weight; out-of-range (`< 0.0` or `> 1.0`), non-finite (`NaN`, `Infinity`), empty, or non-numeric `q=` values fall back to `1.0`.
        *   Computes `effectiveHtmlQ = max(xhtmlQ, textHtmlSeen ? textHtmlQ : textStarSeen ? textStarQ : anyStarSeen ? anyStarQ : 0.0)` across `application/xhtml+xml`, `text/html`, `text/*`, and `*/*`.
        *   Returns `true` if and only if `jsonQ > 0.0 && jsonQ >= effectiveHtmlQ`.
3.  **Status-code and method branching on `render` and `renderRoute`:**
    *   **`200 OK` partial branch (`statusCode == 200`, `GET` or `HEAD`, `acceptsWebUIPartial == true`):**
        *   Validates `X-WebUI-Inventory`: `''` when absent or empty; otherwise requires even length `<= maxInventoryHexLength` and ASCII `[0-9a-fA-F]`. On failure, returns `400 Bad Request` JSON `{"error":"invalid X-WebUI-Inventory"}` with `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and merged `Vary: Accept, X-WebUI-Inventory` (zero FFI calls).
        *   On `renderRoute`, awaits `partialState` only (skipping `htmlShellState` and omitting document-level `injection`), calls `renderer.renderPartialBytes(...)`, and returns `200 OK` with `Content-Type: application/json`, `X-Content-Type-Options: nosniff`, `Cache-Control: cacheControl ?? callerCacheControl ?? defaultCacheControl`, and merged `Vary: Accept, X-WebUI-Inventory`.
    *   **Non-`200` partial short-circuit (`statusCode != 200`, `GET` or `HEAD`, `acceptsWebUIPartial == true`):**
        *   Because `WebUIRouter` aborts `!response.ok` responses unread ([packages/webui-delivery/src/router-core.ts](https://github.com/microsoft/webui/blob/main/packages/webui-delivery/src/router-core.ts#L769-L772)), skips all state callbacks and FFI calls and returns `Response(statusCode)` with body `{}` (`Content-Length: 2`, empty bytes on `HEAD`), `Content-Type: application/json`, `X-Content-Type-Options: nosniff`, `Cache-Control: cacheControl ?? callerCacheControl ?? defaultCacheControl`, and merged `Vary: Accept, X-WebUI-Inventory`.
    *   **Full-HTML branch (all other requests on `render`/`renderRoute`, and all requests on `renderHtml`):**
        *   On `renderRoute`, awaits `htmlShellState` then `partialState` sequentially and merges `{...?shell, ...partial}` into `RenderState.fromMap(..., injection: injection)` (callers using pre-encoded `const RenderState.fromUtf8` call `render` or `renderHtml`).
        *   Resolves and validates the effective CSP nonce, calls `renderer.renderBytes(...)`, and returns `Response(statusCode)` with `Content-Type: text/html; charset=utf-8`, `X-Content-Type-Options: nosniff`, `Cache-Control: cacheControl ?? callerCacheControl ?? defaultCacheControl`, and (on `render`/`renderRoute` only) merged `Vary: Accept, X-WebUI-Inventory`.
4.  **`HEAD`, case-insensitive caller `headers`, and `Vary` invariants:**
    *   All buffered responses set `Content-Length: '${bytes.length}'` and substitute an empty `Uint8List(0)` body when `request.method == 'HEAD'`.
    *   Caller `Map<String, String>? headers` entries are merged case-insensitively: caller `Cache-Control` is preserved when `cacheControl == null`, while `WebUIDelivery`-computed `Content-Type`, `Content-Length`, `X-Content-Type-Options: nosniff`, explicit `cacheControl`, and merged `Vary` replace case-insensitive duplicates cleanly.
    *   `mergeVaryHeader` preserves `Vary: *` untouched per RFC 9110 §12.5.5; otherwise it deduplicates existing tokens case-insensitively and appends missing required tokens (`Accept`, `X-WebUI-Inventory`) in canonical casing without overwriting existing tokens such as `Accept-Encoding` or `Origin`.

### 4. On-Demand Component Templates Handler (`WebUIDelivery.templatesHandler`)

`WebUIDelivery.templatesHandler` implements the `GET /_webui/templates` endpoint consumed by `router.ensureLoaded(...)` in [packages/webui-delivery/src/templates.ts](https://github.com/microsoft/webui/blob/main/packages/webui-delivery/src/templates.ts#L290-L317):

1.  **Method enforcement:** Allows `GET` and `HEAD` only; any other method returns `405 Method Not Allowed` with `Allow: GET, HEAD`, `Content-Type: application/json`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and body `{"error":"method not allowed"}`.
2.  **Defensive query parsing:** Rejects raw query strings exceeding the 8,192-character protocol sanity cap with `400 Bad Request`. Wraps `request.requestedUri.queryParametersAll` in `try` / `on FormatException` so malformed UTF-8 percent-encoding (`?t=%FF`) returns `400 Bad Request` rather than throwing `500`.
3.  **Dual inventory validation and `?inv=` precedence:** Rejects duplicate `?inv=` parameters (`invValues.length > 1`) with `400 Bad Request`. Validates both `?inv=` (when non-empty) and `X-WebUI-Inventory` (when non-empty) against even-length ASCII `[0-9a-fA-F]` `<= maxInventoryHexLength`, returning `400 Bad Request` if either is malformed. Selects `?inv=` when non-empty, otherwise `X-WebUI-Inventory`, otherwise `''`.
4.  **Custom-element tag validation (`?t=`):** Scans comma-separated segments across `?t=` parameters, returning `400 Bad Request` if any of the following holds:
    *   `?t=` is absent or empty, or any comma-delimited segment is empty (`a-b,,c-d`).
    *   Raw scanned segment count exceeds `maxTemplateTags` (`64` default, enforced during scanning before regex matching).
    *   Any tag exceeds 128 characters, fails custom-element ASCII syntax `^[a-z][a-z0-9._-]*-[a-z0-9._-]*$`, or matches an HTML reserved hyphenated name (`annotation-xml`, `color-profile`, `font-face`, `font-face-src`, `font-face-uri`, `font-face-format`, `font-face-name`, `missing-glyph`).
    Valid tags are deduplicated in first-seen order.
5.  **Unified `400` and `200` response headers:** Every `400 Bad Request` branch returns JSON `{"error":"<reason>"}` with `Content-Type: application/json`, `Content-Length`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and merged `Vary: X-WebUI-Inventory` (empty body on `HEAD`). Valid requests call `renderer.renderComponentTemplatesBytes(tags, inventoryHex: effectiveInv)` and return `200 OK` with those same headers (empty body on `HEAD`).

### 5. Two-Tier Progressive `<boundary>` Streaming and Concurrency Middleware

> **Superseded in `v3.6.0`:** Two-tier `streamHtml` + `streamSession` (`WebUIShelfStreamController`, `WebUIUpdatableSlot`) below was unified into `WebUIDelivery.streamHtml` + `sealed class BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`); see [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md) §2–§3.

Progressive HTML streaming separates isolate-level admission control (`WebUIStreamLimiter`) from `WebUIDelivery`'s two streaming tiers (`streamHtml` for `BoundaryMode.finalMode` and `streamSession` for `BoundaryMode.updatable`) and reports post-header outcomes through `WebUIStreamDiagnostic`:

```dart
final class WebUIStreamLimiter {
  WebUIStreamLimiter({
    int maxConcurrentStreams = 64,
    Duration unsubscribedReservationExpiry = const Duration(seconds: 5),
    int? retryAfterSeconds,
  });

  int get maxConcurrentStreams;
  int get activeStreams;
  int get peakActiveStreams;
  int get rejected503Count;
  Middleware get middleware;
}

// On WebUIDelivery:
Response streamHtml(
  Request request, {
  RenderState initialState = const RenderState.empty(),
  required BoundaryResolver onBoundary,
  Duration? resolveTimeout,
  WebUIBoundaryFallback? onBoundaryFallback,
  Duration? maxPauseDuration,
  String? entryId,
  String? requestPath,
  String? nonce,
  String? cacheControl,
  Map<String, String>? headers,
});

Response streamSession(
  Request request, {
  RenderState initialState = const RenderState.empty(),
  required Future<void> Function(WebUIShelfStreamController controller) drive,
  Duration? maxPauseDuration,
  String? entryId,
  String? requestPath,
  String? nonce,
  String? cacheControl,
  Map<String, String>? headers,
});

typedef WebUIBoundaryFallback = RenderState Function(
  BoundaryDescriptor boundary,
  Object error,
  StackTrace stackTrace,
);

final class WebUIShelfStreamController {
  Request get request;
  bool get isCancelled;
  Future<void> get cancelled;
  bool get isDone;
  BoundaryDescriptor? get pendingBoundary;
  int get committedUpdatableCount;

  // Commits pendingBoundary in BoundaryMode.finalMode, flushes, and advances to next boundary or done.
  Future<BoundaryDescriptor?> resumeFinal(RenderState state);

  // Commits pendingBoundary in BoundaryMode.updatable (or auto-downgrades to finalMode at the 128
  // protocol cap, emitting WebUIUpdatableCapDowngradedDiagnostic and returning null).
  // Never calls advance() internally; caller always invokes advance() next.
  Future<WebUIUpdatableSlot?> resumeUpdatable(RenderState initialState);

  // Advances after resumeUpdatable() to next pendingBoundary or terminal done.
  Future<BoundaryDescriptor?> advance();
}

final class WebUIUpdatableSlot {
  BoundaryDescriptor get descriptor;
  bool get isActive;

  // Returns false (safe no-op, zero FFI) when !isActive, isDone, or isCancelled;
  // returns true once the patch chunk is committed and flushed.
  Future<bool> update(RenderState patch);
}

typedef WebUIStreamDiagnosticCallback = void Function(
  WebUIStreamDiagnostic diagnostic,
);

sealed class WebUIStreamDiagnostic {
  const WebUIStreamDiagnostic({
    required this.entryId,
    required this.requestPath,
  });
  final String entryId;
  final String requestPath;
}

final class WebUIBoundaryFallbackDiagnostic extends WebUIStreamDiagnostic {
  const WebUIBoundaryFallbackDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.boundary,
    required this.error,
    required this.stackTrace,
  });
  final BoundaryDescriptor boundary;
  final Object error;
  final StackTrace stackTrace;
}

final class WebUIUpdatableCapDowngradedDiagnostic extends WebUIStreamDiagnostic {
  const WebUIUpdatableCapDowngradedDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.boundary,
    this.cap = 128,
  });
  final BoundaryDescriptor boundary;
  final int cap;
}

final class WebUIWriteStallTimeoutDiagnostic extends WebUIStreamDiagnostic {
  const WebUIWriteStallTimeoutDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.maxPauseDuration,
  });
  final Duration maxPauseDuration;
}

final class WebUIClientDisconnectedDiagnostic extends WebUIStreamDiagnostic {
  const WebUIClientDisconnectedDiagnostic({
    required super.entryId,
    required super.requestPath,
  });
}

final class WebUIFatalTruncationDiagnostic extends WebUIStreamDiagnostic {
  const WebUIFatalTruncationDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.error,
    required this.stackTrace,
  });
  final Object error;
  final StackTrace stackTrace;
}
```

1.  **`WebUIStreamLimiter` admission, passthrough, and slot release:**
    *   **Admission and `503` shedding:** Non-`GET` requests (`HEAD`, `POST`, etc.) bypass slot reservation. On `GET`, if `activeStreams >= maxConcurrentStreams`, increments `rejected503Count` and returns `503 Service Unavailable` (`Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, optional `Retry-After`, JSON `{"error":"service unavailable"}` when `acceptsWebUIPartial`, else `Content-Type: text/plain; charset=utf-8` with body `'Service Unavailable'`). Otherwise increments `activeStreams` synchronously before awaiting the downstream handler (updating `peakActiveStreams`) so same-tick bursts cannot exceed the cap.
    *   **Buffered response passthrough:** Releases the reserved slot immediately and returns `response` unwrapped whenever the downstream handler throws, `response.statusCode != 200`, `response.contentLength != null`, or `response.context['shelf.io.buffer_output'] != false` (keeping buffered SSR, partial JSON, and static responses untouched with their `Content-Length` preserved).
    *   **Deferred forwarding and fail-closed reservation expiry:** Wraps unbuffered `200 OK` streaming responses via `response.change(body: ...)` (preserving response headers and `shelf.io.buffer_output: false`) while deferring upstream stream subscription until the outer HTTP adapter listens. If an outer middleware discards the `Response` without listening within `unsubscribedReservationExpiry` (`5s`, holding zero native handles), the reservation marks itself expired and decrements `activeStreams`; any late listener after expiry closes immediately without subscribing upstream.
    *   **Immediate slot release on completion, disconnect, or pause-stall abort:** Releases the active slot idempotently on stream completion, client cancellation, or driver pause-stall termination (even if the downstream socket consumer remains paused).
2.  **Synchronous preflight on `streamHtml` and `streamSession` (before `Response(200)`):**
    *   Verifies `!renderer.isClosed` (`StateError`), validates `entryId` and `requestPath` / `basePath` (short-circuiting untrusted `basePath` mismatches per Section 3 Rule 1), and validates positive `resolveTimeout` / `maxPauseDuration` arguments (`ArgumentError`).
    *   Enforces `GET` or `HEAD` (`405` + `Allow: GET, HEAD` otherwise).
    *   **Client-router partial-`Accept` short-circuit:** When `acceptsWebUIPartial(request.headers['accept'])` is `true`, returns an empty buffered `200 OK` (`Uint8List(0)`, `Content-Length: 0`) before CSP nonce generation and stream opening, with `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `X-Accel-Buffering: no`, and merged `Vary: Accept`. `WebUIRouter` detects `text/html` ([packages/webui-delivery/src/router-core.ts](https://github.com/microsoft/webui/blob/main/packages/webui-delivery/src/router-core.ts#L769-L778)) and performs a single document navigation on click (or no-ops on hover preload) without double-running boundary workloads.
    *   **CSP nonce synchronization and `HEAD`/`GET` header parity:** Validates/materializes the effective CSP nonce, assembles headers (`Content-Type: text/html; charset=utf-8`, `Cache-Control: cacheControl ?? callerCacheControl ?? defaultCacheControl`, `X-Content-Type-Options: nosniff`, `X-Accel-Buffering: no`, case-insensitively merged caller `headers`, and merged `Vary: Accept`), short-circuits `HEAD` with an empty stream omitting `Content-Length` per RFC 9110 §9.3.2, and on `GET` captures `Zone.current` and returns `Response.ok(..., context: {'shelf.io.buffer_output': false})` with zero native handles allocated prior to `onListen`.
3.  **Deferred `onListen` execution inside the captured `Zone`:**
    *   **Tier 1 (`streamHtml`):** Subscribes to `renderer.streamBytes(...)` inside the captured `Zone`. On `resolveTimeout` expiry or `onBoundary` exception, suppresses late errors on any abandoned `Future` and invokes `onBoundaryFallback(boundary, error, stackTrace)` when provided (emitting `WebUIBoundaryFallbackDiagnostic`); if no fallback is configured or fallback throws, aborts the stream and emits `WebUIFatalTruncationDiagnostic`.
    *   **Tier 2 (`streamSession`):** Opens the native streaming session in `try / finally` (`session.close()`), flushes initial shell bytes, and invokes `drive(controller)` inside the captured `Zone`:
        *   All `resumeFinal`, `resumeUpdatable`, `slot.update`, and `advance` calls serialize through a single turn guard so concurrent `slot.update` calls never interleave.
        *   When `committedUpdatableCount >= 128` (matching `MAX_UPDATABLE_OCCURRENCES` in [crates/webui-handler/src/streaming/session.rs](https://github.com/microsoft/webui/blob/main/crates/webui-handler/src/streaming/session.rs#L33-L39) and pre-mutation refusal at [session.rs#L262-L265](https://github.com/microsoft/webui/blob/main/crates/webui-handler/src/streaming/session.rs#L262-L265)), `resumeUpdatable` commits in `BoundaryMode.finalMode`, emits `WebUIUpdatableCapDowngradedDiagnostic`, returns `null`, and holds `advance()` so `await controller.advance()` remains uniform across all boundaries.
        *   When any step reaches `step.done == true`, all issued `WebUIUpdatableSlot` instances set `isActive = false` synchronously before awaiting chunk flush; subsequent `slot.update` calls return `false` without invoking FFI.
        *   If `drive(controller)` returns normally while `!controller.isDone && !controller.isCancelled`, `streamSession` closes the session, emits `WebUIFatalTruncationDiagnostic`, and closes the HTTP stream.
    *   **Slow-loris pause deadline and EOF truncation:** When `shelf_io` pauses the stream, a `maxPauseDuration ?? defaultMaxPauseDuration` (`30s`) deadline starts (cancelled on resume or disconnect); on expiry, the driver closes the native session, signals `WebUIStreamLimiter` to release its active slot immediately, emits `WebUIWriteStallTimeoutDiagnostic`, and closes the stream. On any post-header FFI error, the driver closes the session, emits `WebUIFatalTruncationDiagnostic`, and closes the HTTP stream at the last semantic flush without `addError` or trailing HTML comments (matching [crates/webui-cli/src/commands/serve/streaming_api.rs](https://github.com/microsoft/webui/blob/main/crates/webui-cli/src/commands/serve/streaming_api.rs#L537-L541)). Client disconnects emit `WebUIClientDisconnectedDiagnostic`.

### 6. CSP3 Nonce Middleware and Validation (`webuiCspMiddleware`)

`webuiCspMiddleware` generates per-request 128-bit nonces lazily on demand and attaches a CSP3 header compatible with WebUI's hydration scripts, `<webui-route>` inline attributes, and CSS delivery modes:

```dart
void validateWebUICspNonce(String nonce);
String generateWebUICspNonce([Random? secureRandom]);
String? webuiCspNonceOf(Request request);
Request withWebUICspNonce(Request request, String nonce);

Middleware webuiCspMiddleware({
  WebUICspConfig config = const WebUICspConfig(),
});

final class WebUICspConfig {
  const WebUICspConfig({
    this.reportOnly = false,
    this.htmlOnly = true,
    this.allowCssModuleDataUris = false,
    this.trustedTypes = false,
    this.extraTrustedTypesPolicies = const <String>[],
    this.scriptSrc = const <String>["'self'"],
    this.styleSrcElem = const <String>["'self'"],
    this.connectSrc = const <String>[],
    this.additionalDirectives = const <String, List<String>>{},
  });

  final bool reportOnly;
  final bool htmlOnly;
  final bool allowCssModuleDataUris;
  final bool trustedTypes;
  final List<String> extraTrustedTypesPolicies;
  final List<String> scriptSrc;
  final List<String> styleSrcElem;
  final List<String> connectSrc;
  final Map<String, List<String>> additionalDirectives;
}
```

1.  **Strict W3C CSP3 `base64-value` nonce validation:** Because upstream `write_webui_data_block` and `css_module.rs` write `nonce` without HTML entity escaping, `validateWebUICspNonce` enforces `^[A-Za-z0-9+/_-]{22,128}={0,2}$` synchronously on every generated, `withWebUICspNonce`-supplied, and explicitly passed `nonce`, throwing `ArgumentError` on `< 22` characters (< 128 bits entropy), quotes, `<`, `>`, `;`, `,`, whitespace, NUL, or CR/LF.
2.  **Middleware-instantiation directive validation:** `WebUICspConfig` remains a pure `const` configuration class while `webuiCspMiddleware(...)` validates all configured tokens once when creating the `Middleware`:
    *   Rejects empty source tokens, interior whitespace in individual source tokens, `;`, `,`, CR, LF, or NUL with `ArgumentError`.
    *   Validates `extraTrustedTypesPolicies` entries against `^[A-Za-z0-9#=_/@.%-]+$`.
    *   Validates `additionalDirectives` keys against `^[A-Za-z0-9-]+$` (ASCII-lowercased), permitting override of `default-src` and addition of custom or valueless directives (such as `img-src`, `frame-ancestors`, or `upgrade-insecure-requests: []`) while throwing `ArgumentError` if `additionalDirectives` specifies any directive managed directly by `WebUICspConfig` (`base-uri`, `object-src`, `script-src`, `style-src`, `style-src-elem`, `style-src-attr`, `connect-src`, `require-trusted-types-for`, `trusted-types`).
3.  **Lazy nonce materialization, upstream preservation, and conflict detection:** If `request.context` already carries a nonce injected via `withWebUICspNonce`, `webuiCspMiddleware` validates and preserves it; otherwise it attaches a lazy memoizing holder backed by an isolate-local `Random.secure()` (16 random bytes -> 22-character unpadded `base64Url`). When `htmlOnly: true`, responses whose `Content-Type` is neither `text/html` nor `application/xhtml+xml` never materialize the nonce (`0` `Random.secure()` calls) and receive no CSP header. Existing `Content-Security-Policy` (or `Content-Security-Policy-Report-Only`) headers set by downstream handlers are preserved untouched. Passing an explicit `nonce` to `WebUIDelivery` that differs from an active middleware nonce on `request.context` throws `ArgumentError` synchronously before FFI so HTML attributes and HTTP headers cannot diverge.
4.  **Default CSP3 directive template:**
    *   `default-src 'self'` (unless overridden in `additionalDirectives`)
    *   `base-uri 'self'`
    *   `object-src 'none'`
    *   `script-src <...scriptSrc> 'nonce-<N>'`
    *   `style-src-elem <...styleSrcElem> 'nonce-<N>'` (plus `data:` when `allowCssModuleDataUris == true`)
    *   `style-src-attr 'unsafe-inline'` (permits `<webui-route style="display: none">` transitions)
    *   Optional `connect-src <...connectSrc>` when non-empty
    *   Optional `<...additionalDirectives>`
    *   Optional `require-trusted-types-for 'script'; trusted-types webui <...extraTrustedTypesPolicies>` when `trustedTypes == true` (`trusted-types webui` covers `@microsoft/webui-framework`; applications rendering FAST `<f-template>` string payloads via `innerHTML` add `'default'` to `extraTrustedTypesPolicies`).

### 7. Hardened Static Asset Handler (`createWebUIStaticHandler`)

> **Updated in `v3.6.0`:** In addition to the rules below, `isAllowedWebUIStaticSegments` blocks `v3.6.0` `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` outputs; see [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md) §4.

`isImmutableWebUIAsset` in `package:webui_shelf/webui_shelf.dart` classifies content-addressed WebUI build outputs without `dart:io`, while `createWebUIStaticHandler` in `package:webui_shelf/io.dart` wraps `package:shelf_static` with server-artifact containment:

```dart
// In package:webui_shelf/webui_shelf.dart (pure URL/relative-path classifier):
bool isImmutableWebUIAsset(
  String assetPath, {
  Set<String> immutableAssets = const <String>{},
});

// In package:webui_shelf/io.dart:
Handler createWebUIStaticHandler(
  String publicRoot, {
  bool serveSourceMaps = false,
  bool allowWellKnown = false,
  Set<String> immutableAssets = const <String>{},
  String mutableCacheControl = webuiRevalidateCacheControl,
});
```

1.  **Startup canonicalization and package-root guard:** Resolves `canonicalRoot = Directory(publicRoot).resolveSymbolicLinksSync()` once at handler creation (permitting OS symlinked parent temp directories such as macOS `/var` -> `/private/var`), throwing `ArgumentError` if the directory does not exist or contains `pubspec.yaml`. Builds an inner `shelf_static.createStaticHandler(canonicalRoot, serveFilesOutsidePath: false)` with `MimeTypeResolver` overrides for `'js'` and `'mjs'` (`text/javascript; charset=utf-8`) and `'wasm'` (`application/wasm`).
2.  **Percent-decoded request gate (zero VFS syscalls on invalid or blocked paths):**
    *   Non-`GET`/`HEAD` requests, empty root paths (`request.url.path.isEmpty`), raw paths `> 1024` chars, or raw paths containing `'\x00'`, `'\\'`, or `':'` return `Response.notFound('')` for `shelf.Cascade` fallthrough.
    *   Reads `request.url.pathSegments` inside `try / on FormatException` (returning `Response.notFound('')` on invalid UTF-8 percent-encoding), rejecting empty segment lists or depth `> 32`.
    *   Validates **every percent-decoded segment** through a shared segment validator: rejects empty segments, `'/'` (`%2F`), `'\\'` (`%5C`), `':'` (`%3A`), `'\x00'`, `'.'`, `'..'`, trailing `'.'` or `' '` (Windows NTFS alias guard), dot-segments (`segment.startsWith('.')`) unless `allowWellKnown && index == 0 && segment == '.well-known'`, and ASCII-lowercased server/bundler artifacts (`protocol.bin`, `sdk.json`, `lazy.webui.js`, `projection.json`, `webui-projection.json`, `*.d.ts`, `\.so(\..+)?$`, `*.a`, `*.dylib`, `*.dll`, `*.lib`, `*.pdb`, and `*.map` when `!serveSourceMaps`).
3.  **Async inner-symlink (`followLinks: false`) and canonical NTFS 8.3 verification:** Walks each segment under `canonicalRoot` via `await FileSystemEntity.type(candidate, followLinks: false)` (requiring intermediate real directories and a leaf regular file, rejecting any inner symlink with `404`), then resolves `await File(leafCandidate).resolveSymbolicLinks()`, verifies the canonical path stays strictly inside `canonicalRoot`, and re-runs the shared segment validator on its `canonicalRoot`-relative segments (blocking Windows NTFS 8.3 short-name aliases such as `PROTOC~1.BIN` -> `protocol.bin`).
4.  **Delegation and status-gated cache decoration:** Delegates allowed regular files to `shelf_static` (inheriting `ETag`, `Last-Modified`, `If-None-Match` / `If-Modified-Since` `304`, `Range` `206`, and `HEAD` `Content-Length`). Only when `response.statusCode` is `200`, `206`, or `304`, attaches `X-Content-Type-Options: nosniff` and sets `Cache-Control: public, max-age=31536000, immutable` when `isImmutableWebUIAsset` matches (`.../_webui/packs/<owner>.<16-lower-hex>.json`, `.../components/<stem>.<16-lower-hex>.webui.js`, `<name>.<8-lower-hex>.webui.css`, or pre-normalized `immutableAssets`), or `Cache-Control: mutableCacheControl` (`no-cache`) otherwise.

## Alternatives Considered

### Alternative A: Catch-All Shelf Page Handler

*   **Pros**: Allows mounting a single `Handler` at `/` without writing explicit per-route `shelf_router` handlers.
*   **Cons**: `libwebui_ffi` does not expose `Protocol::matches_route` or URL `:param` extraction over C FFI; calling `renderBytes` or `renderPartialBytes` on an unknown URL succeeds with `200 OK` HTML or JSON bytes. A catch-all handler turns missing URLs into `200 OK` soft-`404` responses, prevents `shelf.Cascade` from falling through to static assets or application `404` handlers, cannot load route-scoped database state or return `404`/`422` domain statuses on matched patterns (such as `/users/999`), and intercepts `/api/*` endpoints whenever `Accept: application/json` is sent.
*   **Reason for Rejection**: Application routers (`shelf_router` or explicit Shelf handlers) must retain ownership of URL matching, `:param` extraction, auth, and HTTP status selection, matching upstream's Express, Go, Node, and .NET host integrations.

### Alternative B: Multi-Package Pub Workspace or Separate `example/pubspec.yaml`

*   **Pros**: Isolates `example/` dependencies (such as `shelf_router`) from root `dev_dependencies`.
*   **Cons**: `package:microsoft_webui`'s `hook/build.dart` (`deriveWorkspaceRoot` in `dart/hook/src/sdk_resolver.dart` on [microsoft/webui#747](https://github.com/microsoft/webui/pull/747)) resolves Tier 3 `.webui/sdk/` and Tier 1/2 `hooks.user_defines` relative to the active workspace root `pubspec.yaml`. Giving `example/` its own `pubspec.yaml` forces duplicating `.webui/sdk/` and `pubspec_overrides.yaml`, splits analysis and hook caches across two roots, and prevents external Stage 2 Git consumers from depending on the repository root URL without a `path:` sub-descriptor.
*   **Reason for Rejection**: A single-root package (`/pubspec.yaml` + runnable `example/main.dart`) shares one `.webui/sdk/` directory, renders natively on `pub.dev`'s Example tab, and supports Stage 1 -> Stage 2 -> Stage 3 transitions without restructuring directories.

### Alternative C: Eager `renderer.openStream()` and `session.start()` Before Returning `Response(200)`

*   **Pros**: Surfaces `entryId` lookup failures or malformed raw `RenderState.fromJson` syntax errors synchronously before returning `shelf.Response(200)`.
*   **Cons**: Any outer Shelf middleware (CORS preflight wrappers, auth guards, conditional request short-circuits, rate limiters, error boundaries) can discard or replace an inner `shelf.Response` without calling `response.read()`. Opening a native `WebUIStreamingSession` before `StreamController.onListen` leaks off-heap Rust session memory until GC finalization or requires background watchdog `Timer` callbacks whose closures pin the native session handle in memory and defeat `NativeFinalizer`.
*   **Reason for Rejection**: Zero native FFI handles may be allocated before `StreamController.onListen`. Stateless synchronous preflight checks (`renderer.isClosed`, `entryId`/`requestPath`/`nonce` invariants, partial-`Accept` and `HEAD` short-circuits) run before `Response(200)`, while `openStream()` / `streamBytes()` execute strictly inside `onListen` with deterministic `finally` cleanup.

### Alternative D: Declarative `BoundaryResolution.updatable` Sketch with `advanceConcurrently` and Embedded `maxConcurrentStreams`

*   **Pros**: An earlier declarative return-value API sketch (`BoundaryResolution.updatable` with an `advanceConcurrently` policy) allowed a boundary callback to return a background `Stream<RenderState>` patch stream while subsequent `<boundary>` elements advanced in parallel.
*   **Cons**: In [crates/webui-handler/src/streaming/session.rs](https://github.com/microsoft/webui/blob/main/crates/webui-handler/src/streaming/session.rs#L295-L305), advancing past the final `<boundary>` in a template immediately writes `</body></html>` and the terminal `[seq, 4, 0, {}]` record (`done: true`), after which `session.update()` is rejected; there is no C ABI to peek whether another `<boundary>` follows, so `advanceConcurrently` silently drops in-flight updates on single-boundary pages or the last boundary in a document. Meanwhile, embedding `maxConcurrentStreams` in a render helper creates a preflight-peek vs. `onListen` TOCTOU burst race where N concurrent requests pass `activeStreams < max` before any `onListen` increments the counter.
*   **Reason for Rejection**: Splitting streaming into Tier 1 `streamHtml` (`BoundaryMode.finalMode` via `renderer.streamBytes`), Tier 2 `streamSession(WebUIShelfStreamController)` (explicit `resumeUpdatable` -> `slot.update` -> `advance` ordering for `BoundaryMode.updatable`), and a standalone `WebUIStreamLimiter` Shelf `Middleware` eliminates silent update drops and prevents burst-admission races.

### Alternative E: In-Process `protocol.bin` File Watcher and `_WEBUI_APP_CONTROL=stdin-v1` in `lib/`

*   **Pros**: Reloads `protocol.bin` inside a running Dart VM without restarting the OS process during `webui build --watch`.
*   **Cons**: `webui build` writes `protocol.bin` via non-atomic truncate-and-write (`fs::write`) before or while updating hashed CSS/JS assets under `dist/`, creating transient protocol/asset version skew if reloaded mid-build. `Directory.watch` semantics also differ across Linux `inotify`, macOS `FSEvents`, and Windows `ReadDirectoryChangesW`, while upstream `webui app dev` uses full host-process restarts (`_WEBUI_APP_CONTROL=stdin-v1` is an undocumented internal CLI environment variable and `webui.toml` does not yet define a `dart` target).
*   **Reason for Rejection**: Excluded from `lib/` in v0.1 to keep the runtime surface minimal and cross-platform predictable; `example/main.dart` demonstrates standard `SIGINT` and `!Platform.isWindows`-guarded `SIGTERM` server and renderer draining.

### Alternative F: Bash `tool/stage_local_sdk.sh` or Custom Pure-Dart SHA-256 Implementation

*   **Pros**: A `.sh` script avoids invoking `dart` at all; a custom pure-Dart SHA-256 function avoids spawning an OS hash subprocess.
*   **Cons**: A Bash script fails on native Windows environments without MSYS2/Git Bash/WSL and often omits Windows's fourth required SDK file (`lib/webui_ffi.dll.lib`). Conversely, maintaining ~120 lines of bitwise SHA-256 arithmetic in `tool/` adds custom cryptographic code to audit when every supported OS ships a verified system SHA-256 utility, while plain `dart run tool/...` triggers `hooks_runner` and fails before `.webui/sdk/` exists.
*   **Reason for Rejection**: Invoking a pure-stdlib Dart script via `dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart <webui_repo>` bypasses `hooks_runner` across Linux, macOS, and Windows while delegating SHA-256 digest calculation to `sha256sum`, `shasum -a 256`, or `certutil -hashfile ... SHA256`.

### Alternative G: Custom `dart:io` Static File Server

*   **Pros**: Removes `package:shelf_static` from `dependencies` (leaving `microsoft_webui`, `mime`, `path`, and `shelf`).
*   **Cons**: Re-implementing conditional `ETag` / `If-None-Match` / `If-Modified-Since` (`304 Not Modified`), byte-range serving (`206 Partial Content`), `HEAD` `Content-Length` calculation, directory traversal normalization, and MIME detection from scratch duplicates RFC 9110 conditional and byte-range logic already maintained and tested in `package:shelf_static`.
*   **Reason for Rejection**: Wrapping `package:shelf_static` inside `package:webui_shelf/io.dart` behind a percent-decoded and canonical-path artifact gate, `followLinks: false` inner-symlink check, and status-gated WebUI cache-header decorator retains standard conditional/range HTTP support without reinventing filesystem serving.

### Alternative H: Unconditional `404` Blocking on All Unhashed `*.webui.js` Files

*   **Pros**: Simple suffix rule blocking every unhashed `.webui.js` file when a developer points the static handler at `dist/`.
*   **Cons**: Under `webui build --emit-component-assets`, unhashed `<tag>.webui.js` files are self-contained browser ESM entrypoints that import `./components/<dep>.<16-lower-hex>.webui.js`, whereas only `lazy.webui.js` and `*.d.ts` are bundler-only inputs. Blocking `<tag>.webui.js` breaks unbundled component-asset deployments, while treating `<tag>.webui.js` as immutable breaks post-deploy cache invalidation.
*   **Reason for Rejection**: Decoupling the static artifact denylist (blocking `lazy.webui.js` and `*.d.ts`) from the immutable cache matcher (marking `components/<stem>.<16-lower-hex>.webui.js`, `_webui/packs/<owner>.<16-lower-hex>.json`, and `<name>.<8-lower-hex>.webui.css` immutable while serving `<tag>.webui.js` with `Cache-Control: no-cache`) preserves both unbundled ESM compatibility and cache safety.

### Alternative I: Accepting Upstream `RenderOptions` Directly in `shelf.Request` Helpers

*   **Pros**: Reuses upstream `package:microsoft_webui`'s `RenderOptions` parameter object directly on `WebUIDelivery` methods.
*   **Cons**: Upstream `RenderOptions({this.entryId = 'index.html', this.requestPath = '/', this.nonce})` defines `requestPath` as non-nullable with default `'/'`. Passing `RenderOptions()` to a `Request`-based helper makes it impossible to distinguish an omitted path (which must derive `request.requestedUri.path`) from an explicit `'/'` override, and encourages callers to populate `RenderOptions(nonce: ...)` independently of `webuiCspMiddleware`.
*   **Reason for Rejection**: `WebUIDelivery` omits `RenderOptions` from `webui_shelf.dart`'s re-exports and accepts nullable `entryId`, `requestPath`, and `nonce` overrides directly, deriving `request.requestedUri.path` and `webuiCspNonceOf(request)` automatically when omitted.

### Alternative J: Single `style-src 'self' 'nonce-<N>'` CSP Directive

*   **Pros**: Shorter `Content-Security-Policy` header string matching CSP2 policy configurations.
*   **Cons**: Under CSP3, placing `'nonce-<N>'` in `style-src` governs both `<style>` elements and inline `style="..."` HTML attributes (and causes browsers to ignore `'unsafe-inline'` if added to the same `style-src` directive). Because WebUI's `<webui-route>` custom element toggles route visibility via inline `style="display: none"`, a combined `style-src` nonce directive breaks client-side route hiding and transitions.
*   **Reason for Rejection**: Splitting CSP3 style enforcement into `style-src-elem 'self' 'nonce-<N>'` (plus opt-in `data:` when `allowCssModuleDataUris: true`) and `style-src-attr 'unsafe-inline'` enforces cryptographic nonces on `<style>` blocks and stylesheets while permitting `<webui-route>` attribute updates.

### Alternative K: Appending `<!-- webui: render error -->` on Mid-Stream FFI Failures

*   **Pros**: Leaves a human-readable HTML comment marker at the end of a failed curl response body.
*   **Cons**: Appending arbitrary HTML bytes after an arbitrary FFI interruption can inject comment syntax inside an unclosed tag or `<script>` context, diverges from upstream [crates/webui-cli/src/commands/serve/streaming_api.rs](https://github.com/microsoft/webui/blob/main/crates/webui-cli/src/commands/serve/streaming_api.rs#L537-L541) ([specs/streaming.md](https://github.com/microsoft/webui/blob/main/specs/streaming.md)), and offers no signal to `@microsoft/webui-framework/streaming.js` beyond normal EOF-before-terminal truncation detection.
*   **Reason for Rejection**: Closing the Shelf response stream at the last semantic flush (while reporting full structured context out-of-band via `onStreamDiagnostic`) keeps already-flushed islands interactive and matches upstream WebUI's truncation contract.

--------------------------------------------------------------------------------

## Non-Functional Requirements

### Security & Privacy

*   **FFI unescaped-nonce XSS & header-injection prevention:** `validateWebUICspNonce` rejects any nonce outside `^[A-Za-z0-9+/_-]{22,128}={0,2}$` synchronously in Dart before `libwebui_ffi` writes `nonce` into `<script id="webui-data" nonce="...">` or `<script type="importmap" nonce="...">`, and before `webuiCspMiddleware` serializes `Content-Security-Policy`. `webuiCspMiddleware` validates all configured directive tokens at middleware creation time, and explicit per-call `nonce` overrides that conflict with an active middleware nonce on `request.context` fail closed (`ArgumentError`).
*   **Untrusted header and query bounds before FFI:** `X-WebUI-Inventory`, `?inv=`, `?t=`, and raw `/_webui/templates` query strings are length-capped and syntax-checked in Dart (`maxInventoryHexLength = 4096`, `maxTemplateTags = 64`, fixed 128-char tag cap, and fixed 8,192-char raw query cap) with `FormatException` trapping on malformed UTF-8 percent-encoding, preventing malformed client requests from allocating unbounded buffers or surfacing `500` FFI errors.
*   **Static artifact containment (`package:webui_shelf/io.dart`):** `createWebUIStaticHandler` prevents server-artifact disclosure across case-sensitive (Linux ext4) and case-insensitive (macOS APFS, Windows NTFS) filesystems by enforcing startup root canonicalization (`pubspec.yaml` rejected), `FormatException`-safe percent-decoding, ASCII-lowercased filename/extension blocking (`protocol.bin`, `sdk.json`, `lazy.webui.js`, `projection.json`, `webui-projection.json`, `*.d.ts`, `*.so` / `*.so.*`, `*.a`, `*.dylib`, `*.dll`, `*.lib`, `*.pdb`, and disabled `*.map`), dot-segment and Windows trailing-dot/space rejection, per-segment `FileSystemEntity.type(..., followLinks: false)` symlink checks, and canonical `resolveSymbolicLinks()` segment verification against NTFS 8.3 short-name aliases. All `200`/`206`/`304` static responses and all `WebUIDelivery` responses emit `X-Content-Type-Options: nosniff`.

### Performance, Memory & Resource Cost

*   **Zero global locks and isolate-local horizontal scaling:** `WebUIDelivery`, `WebUIStreamLimiter`, and `webuiCspMiddleware` hold zero static mutable globals. Multi-core deployments spawn N worker isolates bound via `HttpServer.bind(..., shared: true)`, each owning an independent `WebUIRenderer` and bounded `4 KiB`–`64 KiB` `NativeScratchBuffer` (~2.5–4 MiB steady-state RSS overhead per isolate for a typical 512 KiB `protocol.bin`, adding zero extra FFI calls per buffered render).
*   **Single-isolate synchronous FFI execution ceiling (Risks & Limits):** Both `JsonUtf8Encoder` and `libwebui_ffi` execute synchronously on the calling Dart isolate's mutator thread (spilling out of `NativeScratchBuffer`'s 64 KiB reusable cap into transient native `malloc` buffers on larger state payloads). Multi-megabyte per-request JSON states block concurrent timers and active streams on that isolate for the duration of serialization and Rust rendering; production services mitigate head-of-line blocking by keeping route state bounded to template-projected fields and scaling horizontally across worker isolates.
*   **Buffered and streaming allocation bounds:**
    *   Buffered renders allocate `2S + 2H` transient bytes (`S` = UTF-8 state JSON bytes, `H` = rendered HTML/JSON bytes), dropping to `S + 2H` when callers pass pre-encoded `const RenderState.fromUtf8(...)` to `render` or `renderHtml`.
    *   Non-`200` partial requests and streaming partial-`Accept` preflights allocate static empty/`{}` responses (`0` state-builder calls, `0` FFI calls).
    *   Lazy CSP nonce generation performs `0` `Random.secure()` CSPRNG syscalls on JSON partials, `/_webui/templates`, and static asset responses.
    *   Streaming concurrency is bounded by `WebUIStreamLimiter` (default `64` active streams per isolate, ~4–16 MiB concurrent session memory) and a 30-second `maxPauseDuration` write-stall deadline that releases both the native `WebUIStreamingSession` and the limiter permit immediately on slow-loris receivers.

### Observability & Distributed Tracing

*   **`Zone` propagation across deferred `onListen`:** `streamHtml` and `streamSession` capture `Zone.current` synchronously during handler execution and run `onListen`, `onBoundary`, `drive(controller)`, and `onStreamDiagnostic` callbacks inside that captured `Zone`, preserving request-scoped logging, OpenTelemetry spans, and error handlers after `shelf.Response(200)` returns through outer middleware.
*   **Post-header stream diagnostics and live concurrency gauges:** Synchronous `400`, `404`, `405`, and `503` responses flow directly through standard Shelf logging/metrics middleware, while post-header streaming outcomes invisible to outer response middleware are delivered via `onStreamDiagnostic` as sealed `WebUIStreamDiagnostic` classes (`WebUIBoundaryFallbackDiagnostic`, `WebUIUpdatableCapDowngradedDiagnostic`, `WebUIWriteStallTimeoutDiagnostic`, `WebUIClientDisconnectedDiagnostic`, `WebUIFatalTruncationDiagnostic`) alongside `WebUIStreamLimiter` live gauges (`activeStreams`, `peakActiveStreams`, `rejected503Count`).

### Rollout, Dependency Lifecycle & Verification Gates

*   **Three-stage `package:microsoft_webui` lifecycle (zero structural churn):**
    1.  **Stage 1 (Local pre-merge development against [microsoft/webui#747](https://github.com/microsoft/webui/pull/747)):** `pubspec.yaml` sets `publish_to: none` and declares the canonical `microsoft/webui` (`path: dart`) `git:` dependency while local development and CI copy `pubspec_overrides.yaml.example` to gitignored `pubspec_overrides.yaml` (`path: ../webui/dart`) and run `tool/stage_local_sdk.dart ../webui` (which extracts `webuiSdkVersion` from `../webui/dart/lib/src/version.dart`).
    2.  **Stage 2 (Post-merge Git consumption, pre-`pub.dev` — active as of `v3.6.0`):** Pin `git.ref` in `pubspec.yaml` to the merged `microsoft/webui` commit SHA or release tag (`ref: v3.6.0`, keeping `publish_to: none`). Downstream Dart apps depend on `webui_shelf` via a single `git:` entry with zero consumer `dependency_overrides` and zero duplicate `microsoft_webui` declarations.
    3.  **Stage 3 (`pub.dev` publication):** Remove `publish_to: none` and replace the `git:` descriptor with the first published `microsoft_webui` version constraint (e.g., `microsoft_webui: ^3.6.0`; zero changes to `lib/`, `example/`, or `test/`).
*   **Verification gates:** As detailed in `## Detailed Implementation Plan`, the **Unit Verification Gate** requires all pure-Shelf negotiation, CSP3, `/_webui/templates`, streaming, concurrency, and static-policy unit suites to pass under `dart analyze --fatal-infos`. The **Integration and AOT Verification Gate** requires real-FFI `shelf_io` integration tests, static containment tests, the `example/main.dart` loopback smoke check, `>= 90%` line / `100%` validator branch coverage, and the `@Tags(['aot'])` temporary-consumer `dart build cli` standalone executable test (propagating `.webui/sdk` and Stage 1 `pubspec_overrides.yaml`) to pass end-to-end.

--------------------------------------------------------------------------------

### Additional Resources

*   Upstream Dart FFI binding & Native Assets hook: [microsoft/webui#747 (`dart/`)](https://github.com/microsoft/webui/pull/747)
*   Upstream WebUI platform contracts: [DESIGN.md](https://github.com/microsoft/webui/blob/main/DESIGN.md), [specs/native-sdk.md](https://github.com/microsoft/webui/blob/main/specs/native-sdk.md), [specs/client-delivery.md](https://github.com/microsoft/webui/blob/main/specs/client-delivery.md), and [specs/streaming.md](https://github.com/microsoft/webui/blob/main/specs/streaming.md)
*   Upstream HTTP & client-router reference implementations: [packages/webui/src/http.ts](https://github.com/microsoft/webui/blob/main/packages/webui/src/http.ts), [packages/webui-delivery/src/router-core.ts](https://github.com/microsoft/webui/blob/main/packages/webui-delivery/src/router-core.ts), [packages/webui-delivery/src/templates.ts](https://github.com/microsoft/webui/blob/main/packages/webui-delivery/src/templates.ts), and [crates/webui-cli/src/commands/serve/streaming_api.rs](https://github.com/microsoft/webui/blob/main/crates/webui-cli/src/commands/serve/streaming_api.rs)

### Future Improvements

*   **Streaming multi-record `application/x-ndjson` partials:** If upstream `libwebui_ffi` exposes multi-record NDJSON partial streaming alongside `webui_protocol_render_partial`, `acceptsWebUIPartial` and `WebUIDelivery.render` can opt into `application/x-ndjson` without breaking per-route call sites.
*   **`webui.toml` `dart` target integration:** Once upstream `webui-cli` adds a `dart` server target to `webui init` and `webui app`, an optional opt-in lifecycle helper for `webui app` control signals can be evaluated in a separate sub-library without coupling `webui_shelf.dart` to CLI internals.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### Target Files to Create/Modify

All target file paths below are relative to the repository root. Work is partitioned into five incremental phases, and every phase ends in a buildable, analyzable, and testable repository checkpoint.

**Phase 1 — Package Scaffolding, Analysis Configuration, and Offline Native SDK Staging**

#### 1. `pubspec.yaml` ([Create])

*   **Type / Scope**: Dart Package Manifest
*   **Rationale**: Defines the single-root Dart `^3.14.0` package metadata, three-stage `microsoft_webui` dependency descriptor, and zero-`hooks.user_defines` Tier 3 `.webui/sdk/` resolution contract.
*   **Proposed Changes**: Declare `name: webui_shelf`, `version: 0.1.0`, `description` (60–180 char `pub.dev`-compliant summary), `repository: https://github.com/<org>/webui_shelf`, `publish_to: none` (for Stage 1 and Stage 2), `environment: {sdk: ^3.14.0}`, `platforms: {linux:, macos:, windows:}`, `topics: [webui, shelf, ssr, html, web-components]`, `dependencies` (`microsoft_webui` via `git: {url: https://github.com/microsoft/webui.git, path: dart, ref: main}`, `mime: ^2.0.0`, `path: ^1.9.1`, `shelf: ^1.4.2`, `shelf_static: ^1.1.3` — listing `mime` and `path` explicitly to satisfy `depend_on_referenced_packages` under `--fatal-infos` without adding transitive dependencies), and `dev_dependencies` (`coverage: ^1.16.0`, `http: ^1.3.0`, `lints: ^6.1.0`, `shelf_router: ^1.1.4`, `test: ^1.34.0`). Include zero `hooks:` entries so `package:microsoft_webui` resolves `<workspace_root>/.webui/sdk/` uniformly.

#### 2. `pubspec_overrides.yaml.example` ([Create])

*   **Type / Scope**: Local Development Configuration Template
*   **Rationale**: Documents the Stage 1 local path override pointing `microsoft_webui` at a sibling `../webui/dart` checkout before upstream PR [microsoft/webui#747](https://github.com/microsoft/webui/pull/747) merges onto `main`, without committing machine-specific paths.
*   **Proposed Changes**: Provide a three-line YAML template (`dependency_overrides: {microsoft_webui: {path: ../webui/dart}}`) with header comments explaining copying to `pubspec_overrides.yaml` during Stage 1 development.

#### 3. `.gitignore` ([Create])

*   **Type / Scope**: Git Ignore Configuration
*   **Rationale**: Prevents machine-local Dart tool caches, staged native SDK binaries, Stage 1 path overrides, lockfiles, and compiled example outputs from being tracked in Git.
*   **Proposed Changes**: Ignore `.dart_tool/`, `.webui/`, `build/`, `coverage/`, `pubspec.lock`, `pubspec_overrides.yaml`, `example/dist/`, and `example/.webui/`.

#### 4. `analysis_options.yaml` ([Create])

*   **Type / Scope**: Dart Static Analyzer & Linter Configuration
*   **Rationale**: Enforces strict type safety, resource cleanup (`StreamSubscription` / `Sink` closing), dependency hygiene, and public API documentation across `lib/`, `example/`, `tool/`, and `test/`.
*   **Proposed Changes**: Include `package:lints/recommended.yaml`; enable `strict-casts: true`, `strict-inference: true`, and `strict-raw-types: true`; enable linter rules `cancel_subscriptions`, `close_sinks`, `depend_on_referenced_packages`, `directives_ordering`, `public_member_api_docs`, and `unawaited_futures`.

#### 5. `dart_test.yaml` ([Create])

*   **Type / Scope**: Dart Test Runner Configuration
*   **Rationale**: Separates fast unit and `shelf_io` integration tests (`dart test`) from the multi-second `dart build cli` standalone native binary compilation test (`@Tags(['aot'])`).
*   **Proposed Changes**: Register tag `aot` with `skip: "Run standalone AOT consumer build tests via: dart test --run-skipped -t aot"`.

#### 6. `LICENSE` ([Create])

*   **Type / Scope**: Package License
*   **Rationale**: Required by `dart pub publish` validation and downstream enterprise license scanners.
*   **Proposed Changes**: Add standard MIT license text matching upstream `package:microsoft_webui`.

#### 7. `CHANGELOG.md` ([Create])

*   **Type / Scope**: Release History Documentation
*   **Rationale**: Required by Pub layout conventions to track public API milestones starting at `0.1.0`.
*   **Proposed Changes**: Document `0.1.0` initial release capabilities (`WebUIDelivery`, `/_webui/templates`, `streamHtml`, `streamSession`, `WebUIStreamLimiter`, `webuiCspMiddleware`, and `package:webui_shelf/io.dart`).

#### 8. `tool/empty_package_config.json` ([Create])

*   **Type / Scope**: Dart Package Config v2 Bootstrap File
*   **Rationale**: Running plain `dart run` inside a package that depends on `package:microsoft_webui` triggers Dart's `hooks_runner` before `main()` starts, failing when `.webui/sdk/` has not been staged yet. Passing `--packages=tool/empty_package_config.json` runs stdlib-only scripts without invoking `hooks_runner`.
*   **Proposed Changes**: Define minimal valid Package Config v2 JSON (`{"configVersion": 2, "packages": []}`).

#### 9. `tool/stage_local_sdk.dart` ([Create])

*   **Type / Scope**: Pure-Stdlib Cross-Platform CLI Tool (`dart:convert`, `dart:ffi`, `dart:io`)
*   **Rationale**: Stages a locally built `microsoft/webui` Rust checkout into `<workspace_root>/.webui/sdk/` across Linux, macOS, and Windows without Bash requirements or custom cryptographic code.
*   **Proposed Changes**:
    *   Accept `<webui_repo>` positional argument plus optional `--out <dir>` (default `.webui/sdk`) and `--profile <release|debug>` (default `release`).
    *   Extract `webuiSdkVersion` dynamically via regex `const\s+String\s+webuiSdkVersion\s*=\s*'([^']+)'` from `<webui_repo>/dart/lib/src/version.dart` (required because hotfix releases use `-hotfix.N` in `version.dart`/`sdk.json` vs. `+hotfix.N` in `dart/pubspec.yaml`).
    *   Detect host OS (`Platform.operatingSystem`) and CPU architecture (`Abi.current()` in `dart:ffi`), mapping to `sdk_resolver.dart`'s `(os, arch, target, libc, dylibName)` tuple (`linux`/`darwin`/`win32`, `x64`/`arm64`, `libc: 'gnu'` on Linux and `null` on macOS/Windows).
    *   Delete `<out>` recursively if present, create `<out>/include` and `<out>/lib`, and copy regular files (`File.copySync`, verifying non-symlink sources): `crates/webui-ffi/include/webui_ffi.h` -> `include/webui_ffi.h`, `target/<profile>/<dylibName>` -> `lib/<dylibName>`, `LICENSE` -> `LICENSE`, and on Windows `target/<profile>/webui_ffi.dll.lib` -> `lib/webui_ffi.dll.lib`.
    *   Compute lowercase 64-character SHA-256 hex digests using the OS's built-in utility: `sha256sum <file>` on Linux, `shasum -a 256 <file>` on macOS, and `certutil -hashfile <file> SHA256` on Windows (filtering out header/footer lines, stripping spaces, lowercasing, and validating `^[0-9a-f]{64}$`).
    *   Write `sdk.json` (`schemaVersion: 1`, `version`, `target`, `os`, `arch`, `libc`, `files`) via `JsonEncoder.withIndent('  ')` to a sibling temp file and rename into `<out>/sdk.json`.

#### 10. `test/stage_local_sdk_test.dart` ([Create])

*   **Type / Scope**: Subprocess Unit Test
*   **Rationale**: Verifies cross-platform SDK staging schema compliance and `hooks_runner` bypass before FFI tests execute.
*   **Proposed Changes**: Create a synthetic `<webui_repo>` temp tree (`dart/lib/src/version.dart`, `crates/webui-ffi/include/webui_ffi.h`, `LICENSE`, fake `target/release/<dylibName>`, plus fake `target/release/webui_ffi.dll.lib` when `Platform.isWindows`), invoke `Platform.resolvedExecutable` with `['--packages=tool/empty_package_config.json', 'tool/stage_local_sdk.dart', tempRepo, '--out', tempSdk]`, assert exit code `0`, assert `sdk.json` fields (`schemaVersion == 1`, `version`, `target`, `os`, `arch`, `libc`, exact `files` key count `3` on POSIX / `4` on Windows, valid 64-char lowercase hex digests), and verify non-zero failure exit codes when required source files are missing.

*   **Phase 1 Checkpoint**: Stage `.webui/sdk/` from `../webui` (with Stage 1 `pubspec_overrides.yaml`), run `dart pub get`, `dart analyze --fatal-infos`, and `dart test test/stage_local_sdk_test.dart`.

**Phase 2 — Pure Protocol Foundations (`diagnostics`, `headers`, `negotiation`, `csp`, `asset_policy`)**

#### 11. `lib/src/diagnostics.dart` ([Create])

*   **Type / Scope**: Pure Dart Sealed Stream Diagnostic Model
*   **Rationale**: Provides typed sealed diagnostic classes for post-header streaming outcomes invisible to standard Shelf response middleware without semver-fragile synchronous HTTP enums.
*   **Proposed Changes**:
    *   Define `typedef WebUIStreamDiagnosticCallback = void Function(WebUIStreamDiagnostic diagnostic);`.
    *   Define `sealed class WebUIStreamDiagnostic` with `const WebUIStreamDiagnostic({required this.entryId, required this.requestPath}); final String entryId; final String requestPath;`.
    *   Define the five `final class` subtypes matching Section 5:
        *   `WebUIBoundaryFallbackDiagnostic` (`BoundaryDescriptor boundary`, `Object error`, `StackTrace stackTrace`).
        *   `WebUIUpdatableCapDowngradedDiagnostic` (`BoundaryDescriptor boundary`, `int cap = 128`).
        *   `WebUIWriteStallTimeoutDiagnostic` (`Duration maxPauseDuration`).
        *   `WebUIClientDisconnectedDiagnostic` (inherits `entryId` and `requestPath`).
        *   `WebUIFatalTruncationDiagnostic` (`Object error`, `StackTrace stackTrace`).

#### 12. `lib/src/headers.dart` ([Create])

*   **Type / Scope**: Pure Dart HTTP Header & Input Validation Helpers
*   **Rationale**: Centralizes canonical header constants, case-insensitive response-header and `Vary` merging, `basePath` / `requestPath` normalization, inventory bitmask hex checks, and custom-element tag syntax checks.
*   **Proposed Changes**:
    *   Define exported HTTP constants (`webuiHtmlContentType`, `webuiJsonContentType`, `webuiImmutableCacheControl`, `webuiRevalidateCacheControl`, `webuiNoStoreCacheControl`, `webuiInventoryHeader`, `webuiStyleInventoryHeader`, `webuiBuildHeader`, `webuiDeliveryRequestHeaders`) plus internal sanity caps (`maxTemplateTagLength = 128`, `maxTemplatesQueryLength = 8192`).
    *   Implement `mergeVaryHeader(String? existing, List<String> requiredTokens)`: preserves `'*'` untouched when any existing token equals `'*'`; otherwise deduplicates tokens case-insensitively preserving existing order and appends missing required tokens in canonical casing.
    *   Implement package-internal `mergeResponseHeaders(...)`: merges caller `Map<String, String>? headers` case-insensitively (allowing caller `Cache-Control` when `cacheControl == null`, while `WebUIDelivery`-computed `Content-Type`, `Content-Length`, `X-Content-Type-Options`, explicit `cacheControl`, and merged `Vary` replace case-insensitive duplicates).
    *   Implement `validateBasePath(String? basePath)` (`null`/`''` -> `null`; rejects `'/'`, missing leading `'/'`, trailing `'/'`, `'?'`, `'#'`, `'\\'`, `'\x00'`, CR, LF with `ArgumentError`) and `resolveRequestPath(Request request, {String? overridePath, String? basePath})` (explicit `overridePath != null` bypasses `basePath` stripping and validates leading `'/'` with no `'?'`, `'#'`, `'\\'`, `'\x00'`, CR, LF; `overridePath == null` reads `request.requestedUri.path` and returns `null` when active `basePath` does not match on a segment boundary so callers short-circuit without throwing `ArgumentError`).
    *   Implement `validateInventoryHex(String value, {required int maxLength})` (`true` for `''` or even-length `<= maxLength` ASCII `[0-9a-fA-F]`).
    *   Implement `parseAndValidateTemplateTags(List<String> rawValues, {required int maxTags})`: scans comma-separated segments enforcing `rawSegmentCount <= maxTags` *before* regex evaluation, rejecting empty segments, length `> 128`, non-matching `^[a-z][a-z0-9._-]*-[a-z0-9._-]*$`, or the 8 HTML reserved hyphenated names, and deduplicating valid tags in first-seen order.

#### 13. `lib/src/negotiation.dart` ([Create])

*   **Type / Scope**: Pure Dart RFC 9110 `Accept` Parser
*   **Rationale**: Ensures `package:webui_shelf` makes identical HTML vs. partial-JSON routing decisions as upstream `packages/webui/src/http.ts` and `crates/webui/src/server.rs`.
*   **Proposed Changes**: Implement `bool acceptsWebUIPartial(String? acceptHeader)`: return `false` on `null`/whitespace; split media ranges on `,` outside double-quoted parameter values (`\"` escapes honored); split parameters on `;` outside quotes; read the first `q=` parameter per media range via `double.tryParse(raw)` (using `parsed` when `parsed != null && parsed.isFinite && parsed >= 0.0 && parsed <= 1.0`, and falling back to `1.0` for `< 0.0`, `> 1.0`, `NaN`, `Infinity`, empty, or non-numeric strings); track max quality across `application/json`, `text/html`, `application/xhtml+xml`, `text/*`, and `*/*`; compute `effectiveHtmlQ = max(xhtmlQ, textHtmlSeen ? textHtmlQ : textStarSeen ? textStarQ : anyStarSeen ? anyStarQ : 0.0)`; return `jsonQ > 0.0 && jsonQ >= effectiveHtmlQ`.

#### 14. `lib/src/csp.dart` ([Create])

*   **Type / Scope**: Pure Shelf CSP3 Nonce Middleware & Validator
*   **Rationale**: Closes the upstream unescaped-FFI-nonce XSS/header-injection surface while generating per-request 128-bit nonces lazily and splitting `style-src-elem` from `style-src-attr` for `<webui-route>`.
*   **Proposed Changes**:
    *   Implement `validateWebUICspNonce(String nonce)` (`^[A-Za-z0-9+/_-]{22,128}={0,2}$`) and `generateWebUICspNonce([Random? secureRandom])` (16 bytes -> 22-char unpadded `base64Url`).
    *   Implement internal lazy memoizing context holder under `'webui_shelf.csp_nonce'` read by `webuiCspNonceOf(Request)` and populated explicitly by `withWebUICspNonce(Request, String)` (validating `nonce` synchronously).
    *   Implement pure `const WebUICspConfig` (with the 9 fields declared in Section 6; no `policyBuilder`).
    *   Implement `webuiCspMiddleware({WebUICspConfig config = const WebUICspConfig()})`: validate all directive/source tokens once at middleware creation (rejecting empty tokens, whitespace inside individual source tokens, `;`, `,`, CR, LF, NUL; validating `extraTrustedTypesPolicies` against anchored `^[A-Za-z0-9#=_/@.%-]+$`; validating `additionalDirectives` keys against `^[A-Za-z0-9-]+$` and rejecting reserved managed keys `base-uri`, `object-src`, `script-src`, `style-src`, `style-src-elem`, `style-src-attr`, `connect-src`, `require-trusted-types-for`, `trusted-types`). At request time, preserve and validate any pre-existing `'webui_shelf.csp_nonce'` entry on `request.context`; attach `Content-Security-Policy` or `Content-Security-Policy-Report-Only` when `!config.htmlOnly` or response `Content-Type` matches `text/html` or `application/xhtml+xml`, unless the response already carries that CSP header.

#### 15. `lib/src/asset_policy.dart` ([Create])

*   **Type / Scope**: Pure Dart WebUI Asset Cache Classifier
*   **Rationale**: Mirrors `isImmutableAssetPath` in `packages/webui/src/http.ts` without `dart:io` coupling so both `package:webui_shelf/io.dart` and custom memory/S3 asset handlers share one classifier.
*   **Proposed Changes**: Implement `bool isImmutableWebUIAsset(String assetPath, {Set<String> immutableAssets = const <String>{}})` plus a package-internal pre-normalized matcher used by `createWebUIStaticHandler`: strip `?query` and `#fragment`, normalize `\` to `/`, reject `'\x00'` and `'..'` segments, strip leading `/` and `./` prefixes on both `assetPath` and `immutableAssets` entries, reject empty paths or empty `//` segments, and return `true` when matching:
    1.  Normalized path membership in `immutableAssets`,
    2.  `(^|.*/)_webui/packs/[^/]+\.[0-9a-f]{16}\.json$`,
    3.  `(^|.*/)components/[^/]+\.[0-9a-f]{16}\.webui\.js$`, or
    4.  Basename `^[^/]+\.[0-9a-f]{8}\.webui\.css$` (requiring non-empty `<name>` prefix).

#### 16. `test/headers_validation_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Validates header merging, `basePath` stripping, hex-inventory validation, and tag parsing in isolation.
*   **Proposed Changes**:
    *   Test `mergeVaryHeader` (`null`, existing `Accept-Encoding`, case-insensitive duplicate suppression, `Vary: *` preservation) and case-insensitive `mergeResponseHeaders` precedence.
    *   Test `validateBasePath` (rejecting `'/'`, trailing `'/'`, missing leading `'/'`, `'?'`, `'#'`, `'\\'`, `'\x00'`, CRLF) and `resolveRequestPath` (`%2F` preservation, `/app` vs `/application` segment boundary returning `null` on mismatch, explicit `overridePath` bypassing `basePath` and rejecting `'\\'`/`'?'`/`'#'`/CRLF).
    *   Test `validateInventoryHex` (empty `''`, valid mixed-case hex, odd length, `'0g'`, `> 4096`).
    *   Test `parseAndValidateTemplateTags` (multi-param and comma-joined tags, first-seen deduplication, pre-deduplication `> maxTags` cap on duplicate `a-b,a-b,...` inputs, empty segments, uppercase tags, non-hyphenated tags, reserved names like `annotation-xml` and `font-face`, and `> 128`-char tags).

#### 17. `test/negotiation_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Verifies exact parity with upstream `http.ts` and `server.rs` `Accept` negotiation tables.
*   **Proposed Changes**: Test absent/empty `Accept` (`false`), browser navigation header (`false`), `application/json` (`true`), `application/x-ndjson, application/json;q=0.9` (`true`), `*/*` (`false`), `application/json, */*;q=0.8` (`true`), `application/json;q=0.5, text/html;q=0.9` (`false`), `application/json;q=0.9, text/html;q=0.9` (`true`), `application/json;q=0` (`false`), `application/xhtml+xml` precedence (`false`), out-of-range/non-finite `q=` fallback to `1.0` (`text/html;q=1.5, application/json;q=0.8` -> `false`, `application/json;q=-1` -> `true`, `application/json;q=NaN` -> `true`), and quoted media parameters containing commas and semicolons (`text/html;ext="a,b;q=0.1";q=0.4, application/json;q=0.8` -> `true`).

#### 18. `test/csp_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Verifies XSS/CRLF nonce rejection, lazy CSPRNG avoidance on JSON routes, and CSP3 directive validation and formatting.
*   **Proposed Changes**:
    *   Test `validateWebUICspNonce` against `< 22`-char strings, `bad"nonce`, `<script>`, `\r\nSet-Cookie: x=1`, interior NUL, and 22-char `generateWebUICspNonce()`.
    *   Inject a counting `Random` fake to verify `0` random-byte reads on `application/json` responses when `htmlOnly: true`.
    *   Verify identical nonce in `webuiCspNonceOf(request)` and `Content-Security-Policy` across `text/html` and `application/xhtml+xml`, preservation of pre-populated `withWebUICspNonce` values, and preservation of downstream response CSP headers.
    *   Verify `style-src-elem` vs `style-src-attr 'unsafe-inline'`, `allowCssModuleDataUris: true` adding `data:` only to `style-src-elem`, `trustedTypes: true` (`extraTrustedTypesPolicies: ['default']`), `default-src` override via `additionalDirectives`, and `reportOnly: true`.
    *   Verify `webuiCspMiddleware(config: ...)` throws `ArgumentError` on directive tokens containing `;`, `,`, interior whitespace, or newlines, unanchored Trusted Types policy injection (`'my-policy; script-src *'`), or reserved `additionalDirectives` keys (`'script-src'`, `'style-src-elem'`).

#### 19. `test/asset_policy_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Verifies content-addressed WebUI artifacts receive `immutable` classification while mutable entrypoints do not.
*   **Proposed Changes**: Assert `true` for `_webui/packs/home-page.0123456789abcdef.json`, `nested/_webui/packs/shell.fedcba9876543210.json`, `components/user-card.00000042a1b2c3d4.webui.js`, `components/shared.0123456789abcdef.webui.js`, `app.1a2b3c4d.webui.css`, and custom `immutableAssets` entries (with leading `/` or `./`, `\` separators, and `?v=1` query suffixes); assert `false` for `user-card.webui.js`, `lazy.webui.js`, `index.js`, `protocol.bin`, uppercase hex hashes, 15-hex/7-hex hashes, `..` traversal paths, and `.1a2b3c4d.webui.css`.

*   **Phase 2 Checkpoint**: Run `dart analyze --fatal-infos` and `dart test` across Phase 1–2 unit tests.

**Phase 3 — Buffered Delivery, `/_webui/templates`, Two-Tier Streaming, Concurrency Limiter, and Primary Barrel**

#### 20. `lib/src/concurrency.dart` ([Create])

*   **Type / Scope**: Pure Shelf Stream Concurrency Middleware
*   **Rationale**: Prevents native `WebUIStreamingSession` memory exhaustion under burst traffic without wrapping buffered responses or leaking slots on discarded or pause-stalled streams.
*   **Proposed Changes**: Implement `WebUIStreamLimiter` (validating `maxConcurrentStreams >= 1`, `unsubscribedReservationExpiry > Duration.zero`, and `retryAfterSeconds == null || retryAfterSeconds >= 1`):
    1.  Pass non-`GET` requests straight through without reserving a slot.
    2.  On `GET`, when `activeStreams >= maxConcurrentStreams`, increment `rejected503Count` and return `503 Service Unavailable` (`Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, optional `Retry-After`, JSON `{"error":"service unavailable"}` when `acceptsWebUIPartial`, else `Content-Type: text/plain; charset=utf-8` with body `'Service Unavailable'`).
    3.  Otherwise increment `activeStreams` synchronously before awaiting `innerHandler` and update `peakActiveStreams`. Release immediately and return `response` unwrapped if `innerHandler` throws, `response.statusCode != 200`, `response.contentLength != null`, or `response.context['shelf.io.buffer_output'] != false`.
    4.  For unbuffered `200 OK` streams, extract `final upstream = response.read();`, create single-subscription `forwardingController = StreamController<List<int>>()`, arm `unsubscribedReservationExpiry` (`isReservationExpired = true; releaseOnce()`), also attach `releaseOnce()` + `upstreamSubscription?.cancel()` + `unawaited(forwardingController.close())` to any completion `Future<void>` under `response.context['webui_shelf.stream_done']` (solving `dart:async`'s paused-stream `onDone` buffering on `writeStallTimeout`), and return `response.change(body: forwardingController.stream)`. Inside `forwardingController.onListen`, cancel the expiry timer; if `isReservationExpired`, close `forwardingController` immediately without subscribing to `upstream`; otherwise call `upstream.listen(...)` (forwarding `onPause`, `onResume`, `onCancel`) and invoke idempotent `releaseOnce()` on `onDone`/`onError`/`onCancel`.

#### 21. `lib/src/streaming.dart` ([Create])

*   **Type / Scope**: Pure Shelf Progressive `<boundary>` Streaming Engine
*   **Rationale**: Bridges `package:microsoft_webui`'s `streamBytes` (`finalMode`) and `openStream` (`updatable`) to `shelf_io` with zero pre-`onListen` native resources, preserved `Zone` context, slow-loris pause protection, and 128-updatable-cap downgrade safety.
*   **Proposed Changes**:
    *   Define `WebUIBoundaryFallback`, `WebUIShelfStreamController`, `WebUIUpdatableSlot` (`Future<bool> update(RenderState patch)`), and package-internal `abstract interface class WebUIStreamSessionHandle` (`WebUIStreamingStep start(RenderState initialState)`, `WebUIStreamingStep resume(int boundaryInstanceId, RenderState state, {BoundaryMode mode = BoundaryMode.finalMode})`, `WebUIStreamingStep advance()`, `Uint8List update(int boundaryInstanceId, RenderState state)`, `void close()`, `bool get isClosed`) + `typedef WebUIStreamSessionOpener = WebUIStreamSessionHandle Function(RenderOptions options)` (wrapping `renderer.openStream(options)` in production).
    *   Implement synchronous preflight (before `onListen`): check `!renderer.isClosed` (`StateError`), validate `entryId`, positive `resolveTimeout`/`maxPauseDuration`, and `GET`/`HEAD` (`405` + `Allow: GET, HEAD`); resolve `requestPath`/`basePath` (short-circuiting untrusted `basePath` mismatches); when `acceptsWebUIPartial` is `true`, return buffered empty `200 OK` (`Uint8List(0)`, `Content-Length: 0`, `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `X-Accel-Buffering: no`, merged `Vary: Accept`); validate/synchronize CSP `nonce`; assemble shared `GET`/`HEAD` headers (`Content-Type: text/html; charset=utf-8`, `Cache-Control: cacheControl ?? callerCacheControl ?? defaultCacheControl`, `X-Content-Type-Options: nosniff`, `X-Accel-Buffering: no`, case-insensitively merged `headers`, merged `Vary: Accept`); on `HEAD` return `Response.ok(const Stream<List<int>>.empty(), headers: ...)` (omitting `Content-Length`); on `GET` capture `final capturedZone = Zone.current;`, create `streamDoneCompleter = Completer<void>()`, and return `Response.ok(stream, headers: ..., context: {'shelf.io.buffer_output': false, 'webui_shelf.stream_done': streamDoneCompleter.future})`.
    *   Implement Tier 1 `streamHtml` driver inside `capturedZone.run(...)` on `onListen`: subscribe to `renderer.streamBytes(...)`; route both `onBoundary` exceptions and `resolveTimeout` expiry (attaching `.ignore()` to abandoned futures) through `onBoundaryFallback` (emitting `WebUIBoundaryFallbackDiagnostic`) or abort with `WebUIFatalTruncationDiagnostic`; arm/disarm `maxPauseDuration` timer across `onPause`/`onResume` (emitting `WebUIWriteStallTimeoutDiagnostic` and calling `unawaited(controller.close())` on expiry); emit `WebUIClientDisconnectedDiagnostic` on `onCancel`; and always complete `streamDoneCompleter` in `finally`.
    *   Implement Tier 2 `streamSession` driver inside `capturedZone.run(...)` on `onListen`: open `WebUIStreamSessionHandle` via `sessionOpener(options)` inside `try / finally { session.close(); complete streamDoneCompleter; }`, call `session.start(initialState)`, flush initial shell chunk (yielding via `Timer.run`), and invoke `await drive(controller)`:
        *   Serialize `resumeFinal`, `resumeUpdatable`, `slot.update`, and `advance` through an internal async turn mutex.
        *   When `committedUpdatableCount >= 128`, `resumeUpdatable` calls `session.resume(..., mode: BoundaryMode.finalMode)`, flushes bytes, emits `WebUIUpdatableCapDowngradedDiagnostic`, returns `null`, and holds `advance()` until the caller calls `controller.advance()`.
        *   When `step.done == true`, mark all active `WebUIUpdatableSlot` instances `isActive = false` synchronously before awaiting chunk flush; `slot.update` returns `Future<bool>.value(false)` whenever `!isActive || isDone || isCancelled`.
        *   If `drive(controller)` completes normally while `!isDone && !isCancelled`, emit `WebUIFatalTruncationDiagnostic` and close; unwind post-cancel calls without emitting `WebUIFatalTruncationDiagnostic`; enforce `maxPauseDuration` on `onPause` (`WebUIWriteStallTimeoutDiagnostic` + `unawaited(controller.close())`); and close via `unawaited(controller.close())` on post-header FFI errors (`WebUIFatalTruncationDiagnostic`).

#### 22. `lib/src/delivery.dart` ([Create])

*   **Type / Scope**: Pure Shelf Delivery Controller
*   **Rationale**: Provides the single isolate-local `WebUIDelivery` entrypoint for buffered SSR, partial JSON negotiation, `/_webui/templates`, and progressive streaming.
*   **Proposed Changes**:
    *   Implement public `WebUIDelivery(WebUIRenderer renderer, {String defaultEntryId = 'index.html', String? basePath, String defaultCacheControl = webuiNoStoreCacheControl, int maxInventoryHexLength = 4096, int maxTemplateTags = 64, Duration defaultMaxPauseDuration = const Duration(seconds: 30), WebUIStreamDiagnosticCallback? onStreamDiagnostic})` delegating to private `WebUIDelivery._(...)`, plus package-internal top-level `createWebUIDeliveryForTesting(..., {required WebUIStreamSessionOpener sessionOpener})` (omitted from `lib/webui_shelf.dart` exports). Validate non-empty NUL-free `defaultEntryId`, `validateBasePath(basePath)`, `maxInventoryHexLength >= 2 && maxInventoryHexLength.isEven`, `maxTemplateTags >= 1`, and `defaultMaxPauseDuration > Duration.zero`.
    *   Resolve effective CSP nonce on HTML paths: when `nonce != null`, validate with `validateWebUICspNonce(nonce)` and verify that if `'webui_shelf.csp_nonce'` is present on `request.context`, `webuiCspNonceOf(request) == nonce` (throwing `ArgumentError` on mismatch); when `nonce == null`, call `webuiCspNonceOf(request)`. Never call `webuiCspNonceOf(request)` on JSON partial paths or `templatesHandler`.
    *   Implement `render`, `renderRoute` (sequential `htmlShellState` -> `partialState` on full HTML with `injection`; `partialState`-only without `injection` on `200` partials; zero-callback `{}` on non-`200` partials), and `renderHtml` (HTML-only without `Vary: Accept, X-WebUI-Inventory`), enforcing synchronous `!renderer.isClosed` (`StateError`), `entryId` (`ArgumentError`), `basePath` mismatch short-circuiting, case-insensitive header merging, and `HEAD` `Content-Length` preservation.
    *   Implement `templatesHandler` per Section 4 (`GET`/`HEAD` `405`, `<= 8192` query guard, `FormatException`-safe `queryParametersAll`, single `?inv=` + dual `?inv=`/`X-WebUI-Inventory` hex validation with `?inv=` precedence, pre-deduplication `?t=` validation, unified `400` JSON + `HEAD` empty-body contract, and `200` `renderComponentTemplatesBytes`).

#### 23. `lib/webui_shelf.dart` ([Create])

*   **Type / Scope**: Primary Public Library Barrel
*   **Rationale**: Exposes the complete pure-Shelf API and consumer-facing `package:microsoft_webui` value types from a single import with zero `dart:io` filesystem dependencies.
*   **Proposed Changes**: Export `src/asset_policy.dart` (`show isImmutableWebUIAsset`), `src/concurrency.dart` (`show WebUIStreamLimiter`), `src/csp.dart` (`show WebUICspConfig, generateWebUICspNonce, validateWebUICspNonce, webuiCspMiddleware, webuiCspNonceOf, withWebUICspNonce`), `src/delivery.dart` (`show WebUIDelivery`), `src/diagnostics.dart`, `src/headers.dart` (public constants and `mergeVaryHeader`), `src/negotiation.dart` (`show acceptsWebUIPartial`), `src/streaming.dart` (`show WebUIBoundaryFallback, WebUIShelfStreamController, WebUIUpdatableSlot`), and `package:microsoft_webui/microsoft_webui.dart` `show WebUIRenderer, HydrationPlugin, RenderState, WebUIDocumentInjection, BoundaryDescriptor, BoundaryKey, NoBoundaryKey, StringBoundaryKey, NumberBoundaryKey, BoundaryResolver, WebUIException, webuiSdkVersion`.

#### 24. `test/support/fake_renderer.dart` ([Create])

*   **Type / Scope**: Test Double / In-Memory `WebUIRenderer` & Internal `WebUIStreamSessionHandle`
*   **Rationale**: Upstream `WebUIRenderer` is an `abstract interface class`, whereas upstream `WebUIStreamingSession` is a `final class`. Implementing `WebUIRenderer` alongside `lib/src/streaming.dart`'s internal `WebUIStreamSessionHandle` seam enables deterministic unit testing of every HTTP and streaming edge case without native fixture coupling.
*   **Proposed Changes**: Import `prepareRenderStateUtf8` from `package:microsoft_webui/src/state.dart` with `// ignore: implementation_imports` so fakes can inspect serialized `RenderState` UTF-8 bytes under `--fatal-infos`. Implement `FakeWebUIRenderer` (`implements WebUIRenderer`, driving `streamBytes` in memory while incrementing/decrementing `openStreamCalls` and `activeOpenSessions` on `onListen`/`onCancel`/completion for Tier 1 `streamHtml`) and `FakeStreamingSession` (`implements WebUIStreamSessionHandle`, wired via `createWebUIDeliveryForTesting` for Tier 2 `streamSession`) with configurable scripted `<boundary>` sequences and per-step `WebUIException` injection hooks.

#### 25. `test/delivery_test.dart` ([Create])

*   **Type / Scope**: Unit & Shelf Pipeline Test Suite
*   **Rationale**: Verifies buffered SSR, partial negotiation, lazy state evaluation, `HEAD` semantics, `basePath` stripping, `Vary` merging, and CSP nonce synchronization.
*   **Proposed Changes**:
    *   Verify `render`, `renderRoute`, and `renderHtml` `200` HTML vs `200` partial JSON headers (`Cache-Control`, `X-Content-Type-Options: nosniff`, `Vary`) and bodies under `webuiCspMiddleware`.
    *   Verify `htmlShellState` runs `0` times on `200` partial requests, `200` partials omit `injection`, and `statusCode: 404` / `422` return `{}` (`0` state callbacks, `0` FFI calls) on `Accept: application/json` vs full SSR HTML on `Accept: text/html` or `POST`.
    *   Verify `HEAD` preserves `Content-Length` with `0` body bytes, and invalid `X-WebUI-Inventory` returns `400` JSON with `Vary: Accept, X-WebUI-Inventory`.
    *   Verify `basePath: '/dashboard'` strips prefix to `'/'` and `'/users/42'` and short-circuits unprefixed `request.requestedUri.path` (`'/other'`) to `404` without throwing `ArgumentError`.
    *   Verify case-insensitive caller `headers` merging (`'Vary': 'Accept-Encoding'`, `'Vary': '*'`, custom `'Cache-Control'`), closed-renderer `StateError`, and conflicting explicit `nonce` `ArgumentError`.

#### 26. `test/templates_handler_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Verifies `/_webui/templates` hardening against malformed queries, invalid inventories, and invalid custom-element tags.
*   **Proposed Changes**:
    *   Verify `GET` and `HEAD` `200` responses (`Content-Type: application/json`, `Content-Length`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Vary: X-WebUI-Inventory`, empty body on `HEAD`), and `POST`/`DELETE` -> `405` with `Allow: GET, HEAD`.
    *   Pass a minimal `implements Request` fake exposing `requestedUri = Uri.parse('http://localhost/_webui/templates?t=%FF')` (bypassing `new Request(...)`'s constructor check) to verify `templatesHandler`'s `try / on FormatException` returns `400` JSON.
    *   Verify oversized raw query (`> 8192`) -> `400`, duplicate `?inv=01&inv=02` -> `400`, `?inv=03` precedence over `X-WebUI-Inventory: 01`, and `400` rejection when either `?inv=` or `X-WebUI-Inventory` is malformed (`HEAD` `400` preserving `Content-Length` with empty body).
    *   Verify missing `?t=`, `?t=div`, `?t=font-face`, `?t=a-b,,c-d`, `> 128`-char tag, and `> 64` raw segments -> `400`; verify `?t=user-card,metric-card,user-card` deduplicates to `['user-card', 'metric-card']`.

#### 27. `test/concurrency_test.dart` ([Create])

*   **Type / Scope**: Unit Test Suite
*   **Rationale**: Verifies `WebUIStreamLimiter` sheds excess streaming load under concurrent bursts, passes buffered `200 OK` responses through unwrapped, and never leaks permits on discarded or pause-stalled responses.
*   **Proposed Changes**:
    *   Launch 20 simultaneous streaming `GET` requests through `WebUIStreamLimiter(maxConcurrentStreams: 8)`: assert 8 succeed (`activeStreams == 8`, `peakActiveStreams == 8`) and 12 return `503` (`rejected503Count == 12`, `Retry-After` present when configured, JSON `503` on `Accept: application/json`, `'Service Unavailable'` `text/plain; charset=utf-8` otherwise).
    *   Verify buffered `200 OK` responses (`WebUIDelivery.render` with non-zero `Content-Length`) release their slot immediately upon return (`activeStreams == 0`) and retain `Content-Length`.
    *   Verify `HEAD`, inner `404`, and thrown handler exceptions release slots immediately.
    *   Verify an outer middleware discarding `Response` (`unsubscribedReservationExpiry: Duration(milliseconds: 40)`) returns `activeStreams` to `0`, and a late `.listen()` after expiry closes immediately with `0` upstream `onListen` calls.

#### 28. `test/streaming_test.dart` ([Create])

*   **Type / Scope**: Unit & Loopback `shelf_io` Streaming Test Suite
*   **Rationale**: Validates unbuffered `shelf_io` flushing, zero pre-`onListen` FFI allocation, partial-`Accept` short-circuiting, `Zone` preservation, timeouts/fallbacks, uniform 129th-updatable downgrade, paused slow-loris slot release, and mid-stream FFI truncation.
*   **Proposed Changes**:
    *   Verify an unsubscribed `streamHtml` / `streamSession` `Response` makes `0` `openStream()` calls (`activeOpenSessions == 0`).
    *   Verify `HEAD` returns `200 OK` without `Content-Length` (`Vary: Accept`, caller `headers`/`cacheControl` parity with `GET`), `Accept: application/json` returns empty `200 OK` `text/html` (`Content-Length: 0`, `0` `openStream()` calls), and `POST` returns `405`.
    *   Bind `shelf_io.serve` on `127.0.0.1:0` and read raw TCP chunks via `HttpClient`: verify initial shell HTML arrives over the socket while a `Completer` holds `<boundary>` open (`shelf.io.buffer_output == false`).
    *   Verify `runZoned(..., zoneValues: {#traceId: 'abc'})` propagates `Zone.current[#traceId] == 'abc'` inside `onBoundary`, `drive`, and `onStreamDiagnostic`.
    *   Verify both `resolveTimeout` expiry and thrown `onBoundary` errors trigger `onBoundaryFallback` (`WebUIBoundaryFallbackDiagnostic`) and `.ignore()` late errors on abandoned futures, or emit `WebUIFatalTruncationDiagnostic` when no fallback is provided.
    *   Verify `streamSession` commits `resumeUpdatable`, flushes `slot.update` patches (`true`), auto-downgrades boundary 129 to `BoundaryMode.finalMode` returning `null` (`WebUIUpdatableCapDowngradedDiagnostic`) while still requiring `await controller.advance()`, marks `slot.isActive == false` on `done: true` (subsequent `slot.update` returning `false` without throwing), and emits `WebUIFatalTruncationDiagnostic` if `drive` returns early before `isDone`.
    *   Wrap `streamHtml`/`streamSession` in `WebUIStreamLimiter` and pause the consumer subscription beyond `maxPauseDuration: Duration(milliseconds: 60)`: verify session closes, `WebUIWriteStallTimeoutDiagnostic` fires, and `limiter.activeStreams` drops to `0` immediately while paused.
    *   Verify client `Socket.destroy()` mid-stream closes the session and emits `WebUIClientDisconnectedDiagnostic`, and injected `WebUIException` inside `slot.update` or `onBoundary` emits `WebUIFatalTruncationDiagnostic` and closes the stream without trailing `<!--` comments.

*   **Phase 3 Checkpoint**: Run `dart analyze --fatal-infos` and `dart test` across all Phase 1–3 suites.

**Phase 4 — Hardened `dart:io` Static Asset Handler (`package:webui_shelf/io.dart`)**

#### 29. `lib/src/io/static_handler.dart` ([Create])

*   **Type / Scope**: `dart:io` Hardened Static Asset Shelf `Handler`
*   **Rationale**: Wraps `package:shelf_static` with percent-decoded and canonical-path WebUI artifact blocking, case-insensitive NTFS/APFS protection, inner symlink rejection, and status-gated immutable vs. revalidating cache headers.
*   **Proposed Changes**: Implement `createWebUIStaticHandler(String publicRoot, {bool serveSourceMaps = false, bool allowWellKnown = false, Set<String> immutableAssets = const <String>{}, String mutableCacheControl = webuiRevalidateCacheControl})`:
    *   Canonicalize `Directory(publicRoot).resolveSymbolicLinksSync()` at startup; throw `ArgumentError` if missing or if `<canonicalRoot>/pubspec.yaml` exists.
    *   Pre-normalize `immutableAssets` once at startup and build inner `shelf_static.createStaticHandler(canonicalRoot, serveFilesOutsidePath: false)` with `MimeTypeResolver` overrides `addExtension('js', 'text/javascript; charset=utf-8')`, `addExtension('mjs', 'text/javascript; charset=utf-8')`, and `addExtension('wasm', 'application/wasm')` (no leading dots).
    *   Define one shared pure segment-list validator rejecting empty lists, depth `> 32`, any segment that is empty, contains `'/'`, `'\\'`, `':'`, or `'\x00'`, equals `'.'` or `'..'`, ends with `'.'` or `' '`, starts with `'.'` (unless `allowWellKnown && index == 0 && segment == '.well-known'`), or whose ASCII-lowercased name matches `protocol.bin`, `sdk.json`, `lazy.webui.js`, `projection.json`, `webui-projection.json`, `*.d.ts`, `\.so(\..+)?$`, `*.a`, `*.dylib`, `*.dll`, `*.lib`, `*.pdb`, or (when `!serveSourceMaps`) `*.map`.
    *   On each request: return `Response.notFound('')` on non-`GET`/`HEAD`, `request.url.path.isEmpty`, raw path length `> 1024`, or raw `'\x00'`/`'\\'`/`':'`; decode `request.url.pathSegments` inside `try / on FormatException` (`-> Response.notFound('')`); run the shared segment-list validator on decoded segments; walk each segment under `canonicalRoot` via `await FileSystemEntity.type(candidate, followLinks: false)` (requiring real intermediate directories and a real leaf file); resolve `await File(leafCandidate).resolveSymbolicLinks()`, verify containment inside `canonicalRoot`, and re-run the shared segment-list validator on the canonical relative segments (blocking NTFS 8.3 short names).
    *   Delegate to `shelf_static` and decorate only `200`, `206`, and `304` responses with `X-Content-Type-Options: nosniff` and `Cache-Control: webuiImmutableCacheControl` (when `isImmutableWebUIAsset` matches) or `mutableCacheControl`.

#### 30. `lib/io.dart` ([Create])

*   **Type / Scope**: Secondary `dart:io` Public Library Barrel
*   **Rationale**: Exposes `createWebUIStaticHandler` separated from pure-Shelf `package:webui_shelf/webui_shelf.dart`.
*   **Proposed Changes**: Export `src/io/static_handler.dart` `show createWebUIStaticHandler`.

#### 31. `test/static_handler_test.dart` ([Create])

*   **Type / Scope**: Filesystem & `shelf.Cascade` Integration Test Suite
*   **Rationale**: Verifies server-artifact denylist rules, percent-encoding/separator smuggling defenses, symlink containment, `.well-known` opt-in, and status-gated `ETag`/`304`/cache headers on temporary directories.
*   **Proposed Changes**:
    *   Verify startup `ArgumentError` when `publicRoot` is missing or contains `pubspec.yaml`, and verify mounting inside a symlinked parent temp directory (mimicking macOS `/var` -> `/private/var`).
    *   Verify `404` (with zero `immutable` headers) for `/protocol.bin`, `/PROTOCOL.BIN`, `/%70rotocol.bin`, `/protocol%2ebin`, `/components%2f..%2fprotocol.bin`, `/sub%2f.git/config`, `/%FF`, `/protocol.bin.`, `/sdk.json`, `/libwebui_ffi.so`, `/libwebui_ffi.so.3.5.1`, `/libwebui_ffi.a`, `/webui_ffi.dll`, `/webui_ffi.dll.lib`, `/lazy.webui.js`, `/lazy.webui.d.ts`, `/types.d.ts`, `/projection.json`, `/webui-projection.json`, `/.env`, `/.webui/sdk/sdk.json`, inner file symlink, inner directory symlink, and `/index.js.map` (`404` by default; `200` + `no-cache` when `serveSourceMaps: true`).
    *   Verify `allowWellKnown: true` serves `/.well-known/security.txt` while blocking `/.well-known/.hidden` and `/.git/config`.
    *   Verify `immutable` `Cache-Control` + `nosniff` on `_webui/packs/app.0123456789abcdef.json`, `components/metric-card.0123456789abcdef.webui.js`, `styles.1234abcd.webui.css`, and `immutableAssets: {'./vendor/runtime.js'}`, plus `no-cache` + `ETag` + `If-None-Match` -> `304` on `/metric-card.webui.js` and `/index.js`.
    *   Verify `.mjs` MIME `text/javascript; charset=utf-8`, `.wasm` MIME `application/wasm`, and `Cascade(statusCodes: [404])` fallthrough on `GET /`, unmatched files, and `POST`.

*   **Phase 4 Checkpoint**: Run `dart analyze --fatal-infos` and `dart test` across Phases 1–4.

**Phase 5 — Single-Root Runnable Example, Real FFI + Standalone AOT Verification, and Documentation**

#### 32. `example/web/index.html`, `example/web/streaming.ts`, `example/web/index.ts`, `example/web/tsconfig.json`, & `tool/build_example.dart` ([Create])

> **Updated in `v3.6.0`:** `example/web/` now declares public-npm `@microsoft/webui*@3.6.0` in `example/web/package.json` (with committed `package-lock.json`), uses opt-in `startRuntime` / `startStreaming`, and adds the `/stream/defer` out-of-order DPU streaming route; see [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md) §5.

*   **Type / Scope**: Canonical WebUI Document Entry, Separate Streaming Coordinator + App Startup Entries, & Build Tool
*   **Rationale**: Exercises `<base href="/">`, document-root `::view-transition-*` + `prefers-reduced-motion` rules, `<script type="module" async src="/streaming.js" nonce="{{cspNonce}}">` in `<head>`, nested `<route path="/" component="app-shell">` with relative child routes (`""`, `"users/:id"` with `error="route-error"`), a top-level boundary-spanning `<route path="/stream" component="stream-page" exact />`, and parser-deferred `<script type="module" src="/index.js" nonce="{{cspNonce}}">` running `startRuntime()` and `new WebUIRouter().start({ boundaries: routeBoundaries, cache: navigationCache(), excludePaths: ['/stream'], transitions: viewTransitions })`, compiled into `example/dist/protocol.bin` and code-split into `example/dist/public/`.
*   **Proposed Changes**: Author `example/web/index.html`, `example/web/streaming.ts` (`import '@microsoft/webui-framework/streaming.js';`), `example/web/index.ts`, `example/web/tsconfig.json` (`experimentalDecorators: true`, `useDefineForClassFields: false`), and `tool/build_example.dart` (`webui build example/web --out example/dist/protocol.bin --plugin webui --css style` + `esbuild --splitting --outdir=example/dist/public`).

#### 33. `example/web/app-shell/`, `example/web/home-page/`, & `example/web/app-counter/` ([Create])

*   **Type / Scope**: Light DOM Layout Shell, Home Route Page, & Interactive Client Island
*   **Rationale**: Provides the shared `<outlet />` navigation shell (`app-shell.html` + `app-shell.css` with `view-transition-name: page-content`), landing `/` SSR/partial route (`home-page.html` embedding `<metric-card>` and `<app-counter>`), and `@observable count` interactive island (`app-counter.{html,css,ts}`).
*   **Proposed Changes**: Render sole bare `<template>` Light DOM wrappers for `app-shell` and `home-page`, plus Shadow DOM `app-counter` (`AppCounter extends WebUIElement`).

#### 34. `example/web/user-page/` & `example/web/route-error/` ([Create])

*   **Type / Scope**: Parameterized Route Component & Error Boundary Templates
*   **Rationale**: Exercises `shelf_router` `:id` parameter extraction, `WebUIDelivery.renderRoute` split shell vs. partial state, `404` partial `{}` short-circuiting mounting `<route-error>` via `routeBoundaries`, and `404` SSR HTML on direct document navigation.
*   **Proposed Changes**: Render user profile fields (`{{userId}}`, `{{userName}}`, `{{userRole}}`, `<metric-card label="{{metricLabel}}">`) in `user-page.html` and route error alert (`{{error}}`, `{{path}}`) in `route-error.html`.

#### 35. `example/web/stream-page/stream-page.html` ([Create])

*   **Type / Scope**: WebUI Progressive `<boundary>` Route Component Template
*   **Rationale**: Exercises both `streamHtml` (`BoundaryMode.finalMode` on `/stream`) and `streamSession` (`BoundaryMode.updatable` + `slot.update` on `/stream/live` via `requestPath: '/stream'`) against real `libwebui_ffi` streaming sessions and the browser streaming coordinator.
*   **Proposed Changes**: Declare sole bare `<template>` Light DOM markup with `<boundary name="summary"><metric-card label="{{label}}"></metric-card></boundary>` and `<boundary name="live-status" key="{{statusKey}}"><metric-card label="{{label}}"></metric-card></boundary>`.

#### 36. `example/web/metric-card/metric-card.html` & `example/web/metric-card/metric-card.css` ([Create])

*   **Type / Scope**: Scriptless WebUI Shadow DOM Component Template & Stylesheet
*   **Rationale**: Exercises component `<template>` emission, WebUI-managed `<style nonce="...">` stamping under `--css style` (registered from the sibling `.css` stylesheet), `X-WebUI-Inventory` deduplication on partial navigations, and on-demand `GET /_webui/templates?t=metric-card`.
*   **Proposed Changes**: Define `<article class="metric-card">{{label}}</article>` in `metric-card.html` paired with `:host` and `.metric-card` rules in `metric-card.css`.

#### 37. `example/main.dart` ([Create])

*   **Type / Scope**: Runnable Single-Root Example Server (`shelf_io` + `shelf_router` + `shelf.Cascade`)
*   **Rationale**: Serves as the `pub.dev` Example tab entrypoint and runnable server demonstrating route wiring, middleware ordering, and graceful shutdown.
*   **Proposed Changes**:
    *   Parse `--protocol` (default `example/dist/protocol.bin`), `--public` (default `example/dist/public`), `--port` (default `8080`, printing `LISTENING:<port>` after bind), and `--delay-ms` (default `650`); initialize `WebUIRenderer.fromFileSync`, `WebUIDelivery`, and `WebUIStreamLimiter(maxConcurrentStreams: 64)`.
    *   Define shared `htmlShellState(Request request)` binding `'cspNonce': webuiCspNonceOf(request) ?? ''` and `'navTitle': 'webui_shelf'`.
    *   Configure `Router(notFoundHandler: Cascade(statusCodes: const <int>[404]).add(createWebUIStaticHandler(publicDir)).add((req) => delivery.renderRoute(req, requestPath: '/', statusCode: 404, htmlShellState: () => htmlShellState(req), partialState: () => {'title': 'Not Found', 'headline': '404 Not Found', 'featuredMetric': 'Missing'})).handler)`:
        *   Mount `router.all('/_webui/templates', delivery.templatesHandler)`.
        *   Register explicit `router.head` before `router.get` on `/` and `/users/<id>` (avoiding `shelf_router`'s `_removeBody` `HEAD` `Content-Length: 0` overwrite), returning `statusCode: 200` for known users (`42`) and `statusCode: 404` for unknown users (`999`, preserved intact because `Cascade` only runs in `notFoundHandler`).
        *   Mount `router.all('/stream', ...)` wrapped in `limiter.middleware` calling `delivery.streamHtml(..., initialState: RenderState.fromMap({..., 'statusKey': 'initial'}))`.
        *   Mount `router.all('/stream/live', ...)` wrapped in `limiter.middleware` calling `delivery.streamSession(..., requestPath: '/stream', initialState: RenderState.fromMap({..., 'statusKey': 'live'}))`.
    *   Wrap the router in `Pipeline().addMiddleware(logRequests()).addMiddleware(webuiCspMiddleware()).addHandler(router.call)`.
    *   Install `ProcessSignal.sigint` and `!Platform.isWindows`-guarded `ProcessSignal.sigterm` listeners that call `await server.close(force: false)` to drain active requests before `renderer.close()`.

#### 38. `test/ffi_e2e_and_aot_test.dart` ([Create])

*   **Type / Scope**: Real FFI `shelf_io` Integration & `@Tags(['aot'])` Standalone Binary Test Suite
*   **Rationale**: Verifies real `libwebui_ffi` wire payloads across HTML SSR, partial JSON diffs, `/_webui/templates`, CSP nonces, progressive streaming, and standalone `dart build cli` consumer compilation.
*   **Proposed Changes**:
    *   Locate compiled `protocol.bin` from `WEBUI_SHELF_TEST_PROTOCOL` or compile `example/web` into a temp directory via `webui build example/web --out <tempDist> --plugin webui --css style` (`WEBUI_CLI` or `webui` on `PATH`, failing with an error message naming `WEBUI_SHELF_TEST_PROTOCOL` and `WEBUI_CLI` if neither is available).
    *   Start the `example/main.dart` Shelf pipeline on `127.0.0.1:0` with a real `WebUIRenderer` and assert:
        1.  `GET /` (`Accept: text/html`) returns `200` HTML containing stamped CSP nonces matching the `Content-Security-Policy` response header across `<meta name="webui-nonce">`, `<style>`, `/streaming.js`, and `/index.js`, and `HEAD /` preserves `GET /`'s exact `Content-Length` with an empty body.
        2.  `GET /users/42` (`Accept: application/json`, `X-WebUI-Inventory: 00`) returns valid WebUI `PartialResponse` JSON (`state`, `templates`, `componentStyles`, `inventory`, `path`, `chain`, plus optional `buildId` and `styleInventory`), and repeating with the returned `inventory` hex omits already-known templates.
        3.  `GET /users/999` returns route-specific `404` `{}` on `Accept: application/json` and route-specific `404` SSR HTML on `Accept: text/html` (not overwritten by the generic `notFoundHandler`), while `POST /_webui/templates` returns `405` with `Allow: GET, HEAD`.
        4.  `GET /_webui/templates?t=metric-card&inv=00` returns valid template JSON with `Cache-Control: no-store` and `Vary: X-WebUI-Inventory`.
        5.  `GET /stream` (`streamHtml`) and `GET /stream/live` (`streamSession` with `requestPath: '/stream'`) stream initial HTML shells, boundary payloads, live `slot.update()` records, and WebUI's terminal record `[..., 4, 0, {}]`, while `HEAD /stream` omits `Content-Length`.
        6.  `GET /protocol.bin`, `GET /PROTOCOL.BIN`, and `GET /%70rotocol.bin` return `404`.
    *   Include an `@Tags(['aot'])` test that:
        *   Creates a temporary consumer package in `Directory.systemTemp` (`pubspec.yaml` declaring `webui_shelf: {path: <repoRoot>}` and `shelf: ^1.4.2`, plus `bin/server.dart` binding `127.0.0.1:0` and printing `LISTENING:<port>` to stdout).
        *   Copies `<repoRoot>/.webui/sdk` into `<tempConsumer>/.webui/sdk` and (when `<repoRoot>/pubspec_overrides.yaml` exists in Stage 1) writes `<tempConsumer>/pubspec_overrides.yaml` with `microsoft_webui` rewritten to an absolute path.
        *   Runs `dart pub get` followed by `dart build cli -t bin/server.dart -o build/out` in `<tempConsumer>`.
        *   Spawns `build/out/bundle/bin/server` (`server.exe` on Windows), reads `LISTENING:<port>`, verifies `200` SSR, `200` partial JSON, `200` streaming, and `404` `/protocol.bin`, sends `SIGINT` (or `kill()` on Windows), and cleans up `<tempConsumer>` in `addTearDown`.

#### 39. `example/README.md` ([Create])

*   **Type / Scope**: Example Walkthrough Documentation
*   **Rationale**: Provides runnable commands to stage `.webui/sdk`, build `example/web` via `tool/build_example.dart`, run `example/main.dart`, and inspect SSR, partial JSON, `/_webui/templates`, and streaming responses in a browser or with `curl`.
*   **Proposed Changes**: Document staging `.webui/sdk` (`tool/stage_local_sdk.dart ../webui` or release archive extraction), running `dart --packages=tool/empty_package_config.json tool/build_example.dart`, starting `dart run example/main.dart`, and `curl` commands verifying HTML SSR, `Accept: application/json` + `X-WebUI-Inventory` partial navigation, `/_webui/templates`, progressive streaming (`curl -N`), and `404` `/protocol.bin` blocking.

#### 40. `README.md` ([Create])

*   **Type / Scope**: Primary Package Documentation
*   **Rationale**: Documents installation across Stages 1–3, quick-start Shelf setup, security defaults, streaming tiers, and multi-isolate production scaling.
*   **Proposed Changes**: Document:
    1.  Package scope and `package:webui_shelf/webui_shelf.dart` vs. `package:webui_shelf/io.dart` split (including re-exported `microsoft_webui` types so downstream `pubspec.yaml` files only declare `webui_shelf`).
    2.  Three-stage installation and `.webui/sdk` setup (release archive extraction + `tool/stage_local_sdk.dart` for local `microsoft/webui` contributors).
    3.  Per-route `WebUIDelivery.render` / `renderRoute` / `renderHtml` usage with `Router(notFoundHandler: Cascade(statusCodes: const [404])...)`, `router.head` + `router.get`, `router.all` for `/_webui/templates` and streaming routes, and `basePath` stripping.
    4.  CSP3 setup (`webuiCspMiddleware`, `webuiCspNonceOf(request)`, `allowCssModuleDataUris` for `--css module`, `scriptSrc`/`styleSrcElem` CDN origin extensions for `assetBase`, and Trusted Types including `'default'` for FAST `<f-template>`).
    5.  Progressive `<boundary>` streaming (`streamHtml` vs. `streamSession` + `WebUIStreamLimiter`).
    6.  Static asset serving (`dist/public` recommendation plus defense-in-depth `createWebUIStaticHandler` blocking and cache headers).
    7.  Multi-isolate production scaling pattern (worker isolates sharing a port via `HttpServer.bind(..., shared: true)`, each owning an isolate-local `WebUIRenderer`, `WebUIDelivery`, and `WebUIStreamLimiter`).

*   **Phase 5 Checkpoint**: Run full format check, fatal-info static analysis, unit + FFI integration suite, `example/main.dart` loopback smoke check, coverage collection, and `@Tags(['aot'])` standalone CLI build test.

### Verification Plan

*   **Upstream Prerequisites & Local SDK Bootstrap (Stage 1)**:
    *   In sibling `../webui`: `cargo build --release -p microsoft-webui-cli -p microsoft-webui-ffi`
    *   In `webui_shelf`: `dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui`
    *   `cp pubspec_overrides.yaml.example pubspec_overrides.yaml` (Stage 1 pre-merge local checkout)
    *   `dart pub get`
*   **Compilation/Build**:
    *   `dart --packages=tool/empty_package_config.json tool/build_example.dart`
    *   Example smoke check: launch `dart run example/main.dart --port=0 --delay-ms=0`, read `LISTENING:<port>`, assert `200` on `GET /` and `404` on `GET /protocol.bin`, and send `SIGINT`
*   **Static Analysis & Linting**:
    *   `dart format --output=none --set-exit-if-changed .` (must exit `0` with zero diff)
    *   `dart analyze --fatal-infos` (must exit `0` with zero errors, warnings, or infos across `lib/`, `example/`, `tool/`, and `test/`)
*   **Unit & FFI Integration Tests**:
    *   `WEBUI_SHELF_TEST_PROTOCOL=example/dist/protocol.bin dart test` (executes all unit suites against `FakeWebUIRenderer` / `FakeStreamingSession` plus real-FFI `shelf_io` integration tests)
*   **Test Coverage Requirement**:
    *   `>= 90%` line coverage across `lib/` and `100%` branch coverage on security-critical validators (`validateWebUICspNonce`, `validateInventoryHex`, `parseAndValidateTemplateTags`, `acceptsWebUIPartial`, `isImmutableWebUIAsset`, and `createWebUIStaticHandler` segment/symlink checks), collected offline via:
        *   `WEBUI_SHELF_TEST_PROTOCOL=example/dist/protocol.bin dart test --coverage=coverage --branch-coverage`
        *   `dart run coverage:format_coverage --lcov --check-ignore --in=coverage --out=coverage/lcov.info --report-on=lib`
        *   `dart run coverage:format_coverage --pretty-print --pretty-print-branch --in=coverage --report-on=lib`
*   **Standalone AOT Consumer Integration (`dart build cli`)**:
    *   `WEBUI_SHELF_TEST_PROTOCOL=example/dist/protocol.bin dart test --run-skipped -t aot` (verifies temporary external consumer `dart pub get`, Tier 3 `.webui/sdk` bundling via `dart build cli`, live HTTP SSR/partial/streaming responses, `/protocol.bin` `404` blocking, and clean process shutdown).

--------------------------------------------------------------------------------

<!-- Provenance: Indicates initial structural drafting via EGM. -->

*Drafted with EGM*
