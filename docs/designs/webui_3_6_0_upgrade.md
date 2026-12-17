# Upgrade package:webui_shelf to Microsoft WebUI v3.6.0

*   **Author:** Mark
*   **Status:** Approved
*   **Date:** 2026-12-17

--------------------------------------------------------------------------------

## Overview

`package:webui_shelf` (`0.1.0`, `publish_to: none`) provides the `package:shelf` HTTP delivery, progressive `<boundary>` streaming, Content Security Policy Level 3 (CSP3) nonce middleware, and `shelf_static`-backed static-asset layer for `package:microsoft_webui`. The initial `0.1.0` codebase was built against an unreleased pre-`3.6.0` upstream commit (`ba185a7fc82a7fec292141d3fa9467db627e7d70`, native SDK `3.5.1`) and relied on temporary local workarounds — hand-written TypeScript `.d.ts` stubs and sibling `../webui` monorepo probes — before `package:microsoft_webui` and the `3.6.0` browser packages shipped in an official upstream release.

Upstream `microsoft/webui` has now tagged `v3.6.0`, releasing `package:microsoft_webui` (`3.6.0`, via Git tag `v3.6.0`) alongside `@microsoft/webui-framework@3.6.0`, `@microsoft/webui-delivery@3.6.0`, and `@microsoft/webui@3.6.0` on the public npm registry. WebUI `v3.6.0` introduces out-of-order Declarative Partial Updates (DPU) via `<boundary defer>` and `<fallback>`, retained-state `resumeCurrent`, pure-ESM opt-in `startRuntime` and `startStreaming` browser entrypoints, owner-split lazy bundler sidecars (`lazy.<owner>.webui.js`), deduplicated shared hydration packs (`_webui/packs/shared.<16-lower-hex>.json`), and optional JavaScript SSR build outputs (`*.ssr.mjs`, `*.ssr.d.mts`).

Because `package:webui_shelf` is unreleased and has no external consumers, this design upgrades the package in place at `0.1.0` without legacy compatibility shims:

1.  **`v3.6.0` dependency, SDK, and example build isolation:** Pin `package:microsoft_webui` to Git tag `v3.6.0` with a `3.6.0` `.webui/sdk`, replace sibling `../webui` lookups and manual `.d.ts` stubs with `example/web/package.json` and a committed `example/web/package-lock.json` (`3.6.0` packages from public npm), and migrate `example/web` entrypoints to opt-in `startRuntime` and `startStreaming`.
2.  **Unified declarative Dart 3 streaming (`delivery.streamHtml` + `BoundaryResolution`):** Replace the pre-`3.6.0` two-tier `streamHtml` / `streamSession` (`WebUIShelfStreamController`, `WebUIUpdatableSlot`) split with a single `delivery.streamHtml` method driven by a Dart 3 `sealed class BoundaryResolution` covering inline commits, out-of-order DPU deferral, retained-state `resumeCurrent`, and `Stream<RenderState>` live updates.
3.  **Static-asset denylist alignment:** Extend `createWebUIStaticHandler` in `package:webui_shelf/io.dart` strictly for the new non-public artifacts `webui build` emits in `3.6.0` (`lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, `*.d.cts`).
4.  **Bundled skills and documentation alignment:** Update all four agent skills under `skills/`, `README.md`, `example/README.md`, `CHANGELOG.md`, and `docs/designs/webui_shelf.md` for WebUI `v3.6.0` and `BoundaryResolution`, resolving five pre-existing factual inaccuracies in `skills/webui-shelf-streaming/SKILL.md`.

## The Problem

### Current Practice and Its Limits

Running or extending the current `3.5.1`-based `package:webui_shelf` codebase against WebUI `v3.6.0` exposes four structural gaps:

1.  **Untagged commit pin, sibling `../webui` filesystem coupling, and stale TypeScript stubs mask `3.6.0` browser runtime breaks:**
    *   `pubspec.yaml` pins `microsoft_webui` to raw commit `ba185a7fc82a7fec292141d3fa9467db627e7d70` paired with `.webui/sdk/sdk.json` at `"3.5.1"`.
    *   `example/web/tsconfig.json` redirects `@microsoft/webui-framework*` and `@microsoft/webui-delivery/*` to a manual `3.5.1` stub (`example/web/types/webui.d.ts`), while `tool/build_example.dart` and `test/ffi_e2e_and_aot_test.dart` probe `../webui/target/release/webui` and alias `@microsoft/webui-*` imports directly into `../webui/packages/*/src/*.ts` (including deleted `packages/webui-framework/src/streaming-entry.ts`).
    *   In `@microsoft/webui-framework@3.6.0`, `@microsoft/webui-framework/streaming.js` was removed (`ERR_PACKAGE_PATH_NOT_EXPORTED`), breaking `example/web/streaming.ts` at bundle time. Both `startRuntime(options?)` and `startStreaming(options?)` now perform synchronous startup capability checks and no longer bundle inline-style hydration, dormant static-host hydration, or component streaming spans unless explicitly passed. Because `example/web` compiles with `--css style` and renders scriptless components (`app-shell`, `home-page`, `user-page`, `route-error`, `stream-page`, `metric-card`) alongside `<app-counter>`, bare `startRuntime()` in `example/web/index.ts` compiles cleanly against the stale `.d.ts` stub yet throws synchronously in the browser.
2.  **Two-tier streaming (`streamHtml` vs. `streamSession`) conflicts with WebUI `3.6.0` hybrid streaming and idiomatic Dart:**
    *   In `3.5.1`, `WebUIDelivery` exposed `streamHtml` (strictly in-order `BoundaryMode.finalMode` via `renderer.streamBytes`) and `streamSession` (imperative `while (!controller.isDone)` cursor driving via `WebUIShelfStreamController` and `WebUIUpdatableSlot`).
    *   WebUI `3.6.0` unifies in-order inline streaming, out-of-order Declarative Partial Updates (parking entry-document `<boundary>` occurrences via `session.advance()` to flush `<fallback>` placeholders and the full HTML shell before patching `<template for="wb{id}">` in completion order at `body_end`), retained-state commits without JSON re-serialization (`session.resumeCurrent`), and `BoundaryMode.updatable` state patches (`session.update`) inside one session model.
    *   Furthermore, `protocol.bin` in `3.6.0` marks `boundary.deferrable = true` on *every* `<boundary>` in an entry-document HTML parent (outside ShadowRoots and component templates), regardless of whether `defer` or `<fallback>` was written in HTML, while the Rust continuation VM rejects resuming any deferred boundary until the shell cursor reaches `body_end` (`deferred_boundary_requires_body_end_error`) and only pauses before `</body></html>` when `deferredCount > 0`. Exposing an imperative controller forces Shelf route authors to manage cursor advancement, `body_end` barriers, and slot lifecycles by hand, and forces a full handler rewrite whenever a single boundary changes between cached inline rendering, out-of-order deferral, `resumeCurrent`, or a live `Stream<RenderState>` feed.
3.  **Unblocked `3.6.0` non-public build artifacts in `createWebUIStaticHandler`:**
    *   In `3.6.0`, `webui build` emits owner-split bundler-only lazy sidecars (`lazy.<owner>.webui.js`, such as `lazy.index.webui.js`) and, under `--emit-js-ssr`, server-only JavaScript SSR modules and ESM TypeScript declarations (`<stem>.ssr.mjs`, `<stem>.ssr.d.mts`).
    *   `createWebUIStaticHandler` currently blocks exact `lazy.webui.js` and `*.d.ts`, which allows `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` to be served over HTTP when a Shelf application points its static handler at a shared `webui build --out` directory.
4.  **Agent skills and documentation drift:**
    *   All four bundled skills under `skills/`, `README.md`, `example/README.md`, and `docs/designs/webui_shelf.md` reference `3.5.1` patterns, removed `@microsoft/webui-framework/streaming.js`, parameterless `startRuntime()`, or `streamSession` / `WebUIShelfStreamController`.
    *   `skills/webui-shelf-ui-authoring/references/authoring-cheatsheet.md` instructs authors to mutate `<for>` item fields in place and shallow-copy the outer array (`this.items = [...this.items]`), which fails to update rendered rows in `3.6.0` because `<for>` reconciliation now skips reused item references when `Object.is(prevItem, nextItem)` is `true`.
    *   `skills/webui-shelf-streaming/SKILL.md` contains five pre-existing factual errors against the implementation: claiming partial-navigation probes to streaming routes return `406 Not Acceptable` (actual: empty `200 OK` `text/html`), claiming `WebUIStreamLimiter` sends `Retry-After: 5` by default (actual default: `retryAfterSeconds = null`), pattern-matching a non-existent `WebUIStreamCompleted()` diagnostic class, asserting `boundary.instanceId >= 128` on `WebUIUpdatableCapDowngradedDiagnostic` (which fails when an earlier-declared deferred boundary commits 129th out of order), and showing a 2-parameter `onBoundaryFallback: (boundary, error)` callback (actual: 3 parameters `(boundary, error, stackTrace)`).

### Proposed Approach and Impact

`package:webui_shelf` will align directly with WebUI `v3.6.0` by pinning `microsoft_webui` to Git tag `v3.6.0` (paired with `.webui/sdk` `3.6.0`), isolating `example/web` onto standard public-npm `3.6.0` dependencies with real `tsc` and `esbuild` verification, and replacing the two-tier streaming API with a single declarative `delivery.streamHtml` entrypoint. For each discovered `<boundary>`, the Shelf route handler's `onBoundary` callback returns a `FutureOr<BoundaryResolution>` value (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, or `updatableCurrent`) built from standard Dart `Future` and `Stream<RenderState>` primitives. An internal two-phase session driver inside `webui_shelf` handles shell traversal, immediate exit when all boundaries resolve inline, automatic inline fallback for non-deferrable component boundaries, immediate eager-`Future` capture on parked deferred boundaries, `body_end` `<template for>` emission, demand-paced concurrent `Stream<RenderState>` updates, HTTP backpressure propagation, and upstream's fail-closed truncation rules. `createWebUIStaticHandler` and all bundled skills/docs are updated to match `v3.6.0`.

## Goals

*   **Pin WebUI `v3.6.0` across Dart and native SDK artifacts:** Update `pubspec.yaml` `microsoft_webui` to `git: { url: https://github.com/microsoft/webui.git, path: dart, ref: v3.6.0 }` (`webuiSdkVersion == '3.6.0'`) and stage `3.6.0` in `.webui/sdk/`.
*   **Standalone `example/web` npm build with zero sibling-repo coupling:** Remove all `../webui` filesystem probes and bundler aliases from `tool/build_example.dart` and `test/ffi_e2e_and_aot_test.dart`, delete `example/web/types/webui.d.ts`, add `example/web/package.json` and a committed `example/web/package-lock.json` resolving `@microsoft/webui-framework@3.6.0`, `@microsoft/webui-delivery@3.6.0`, and `@microsoft/webui@3.6.0` from the public npm registry, migrate `example/web/index.ts` and `example/web/streaming.ts` to pure-ESM opt-in `startRuntime` and `startStreaming`, and verify client compilation with `tsc --noEmit` and `esbuild --splitting`.
*   **Single declarative `delivery.streamHtml` API with `sealed class BoundaryResolution`:**
    *   Expose `BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`), its six `final class` subtypes, and `WebUIBoundaryHandler` from `package:webui_shelf/webui_shelf.dart`, and remove `streamSession`, `WebUIShelfStreamController`, `WebUIUpdatableSlot`, and the `BoundaryResolver` re-export.
    *   Enforce WebUI `v3.6.0` session invariants automatically: zero native handles allocated before `onListen`, automatic inline fallback when a deferred variant (including `updatable`'s default `defer: true`) is returned for `boundary.deferrable == false`, `body_end`-gated out-of-order `<template for="wb{id}">` resumption, commit-time 128-updatable-boundary cap downgrade to `BoundaryMode.finalMode` with `WebUIUpdatableCapDowngradedDiagnostic`, demand-paced `StreamSubscription` pause/resume/cancel propagation on `shelf_io` backpressure and client disconnects, single-budget pre-commit `resolveTimeout` + `onBoundaryFallback`, and fail-closed truncation (closing without WebUI's terminal record and emitting `WebUIFatalTruncationDiagnostic`) on unhandled errors.
*   **Demonstrate and E2E-verify both component-scoped inline streaming and entry-document out-of-order DPU streaming:** Retain `/stream` and `/stream/live` (`boundary.deferrable == false`) and add an entry-document `<if condition="deferStream">` view for `/stream/defer` with `<boundary>` + `<fallback>` in `example/web/index.html` (`boundary.deferrable == true`), exercising `BoundaryResolution.inline`, `inlineCurrent`, `defer`, and concurrent `updatable` (default `defer: true`) in `example/main.dart` and `test/ffi_e2e_and_aot_test.dart` (including `@Tags(['aot'])` `dart build cli`), while covering `deferCurrent` and `updatableCurrent` across unit tests.
*   **Block `3.6.0` non-public build outputs in `createWebUIStaticHandler`:** Reject `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` with `404 Not Found` while continuing to serve `<lazy-*>` component bundles (such as `lazy-card.webui.js`) and verifying immutable cache headers on `_webui/packs/shared.<16-lower-hex>.json`.
*   **Align bundled skills, docs, and quality gates:** Update all four `skills/` guides, `README.md`, `example/README.md`, `CHANGELOG.md`, and `docs/designs/webui_shelf.md` for `v3.6.0` and `BoundaryResolution`, fix all five pre-existing errors in `skills/webui-shelf-streaming/SKILL.md`, and pass `dart format`, `dart analyze --fatal-infos`, `skills_lint_test.dart`, and `dart test` (`>= 90%` line coverage, `100%` branch coverage across all six security/input validators).

## Non-Goals

*   **Publishing `package:webui_shelf` to `pub.dev` in this change:** `package:microsoft_webui` `3.6.0` is distributed via Git tag `v3.6.0` and is not yet published on `pub.dev`; `publish_to: none` remains in `pubspec.yaml` until upstream publishes `microsoft_webui` to `pub.dev`.
*   **Retaining `streamSession`, `WebUIShelfStreamController`, or deprecation shims:** Because `package:webui_shelf` has zero external users, the imperative Tier 2 controller surface is removed outright; callers requiring manual step-by-step C FFI session calls retain access to `delivery.renderer.openStream()` by declaring a direct `package:microsoft_webui` dependency matching `webui_shelf`'s exact `git:` (`url`, `path: dart`, `ref: v3.6.0`) descriptor until `microsoft_webui` publishes to `pub.dev`.
*   **Speculative static-handler filename blocking or source-map rewriting:** `createWebUIStaticHandler` will not block generic `*.bin`, `package.json`, or `tsconfig.json` filenames or strip `.map` suffixes beyond `webui build`'s actual non-public outputs.
*   **JavaScript SSR hosting, multi-record NDJSON route partials, `RenderOptions.inventory`, or hot-reload file watchers in `lib/`:** Hosting `--emit-js-ssr` modules in a JS runtime, streaming multi-record `application/x-ndjson` route partials (not exposed by `webui_ffi`), passing `RenderOptions.inventory` (Node/Rust-only in `3.6.0`, absent from C FFI `webui_render_options_t`), and `protocol.bin` file watchers remain out of scope.

## Open Questions

*   None. Public npm `3.6.0` package resolution, `BoundaryResolution` default/type contracts, and upstream-aligned fail-closed vs. fallback lifecycle semantics are resolved.

## Critical User Journeys (CUJs)

### CUJ 1: Hybrid Inline, Out-of-Order DPU, Retained-State, and Concurrent Live-Updating Streaming on One Shelf Route

*   **Given**: A `shelf_io` server using `WebUIDelivery` loaded with a `v3.6.0` `protocol.bin` whose `index.html` defines an entry-document `<if condition="deferStream">` view for `/stream/defer` containing five entry-document `<boundary>` slots (`deferrable == true`): `fast-cache` (no fallback), `shell-summary` (reading keys already supplied in `initialState`), `slow-report` (with `<fallback>` skeleton HTML), and two live metric slots `live-cpu` and `live-mem` (with `<fallback>` skeletons).
*   **When**: A browser requests `GET /stream/defer` with `Accept: text/html`, and the Shelf route handler calls `delivery.streamHtml(request, initialState: ..., onBoundary: (b) => switch (b.name) { ... })` returning `BoundaryResolution.inline(...)` for `fast-cache`, `BoundaryResolution.inlineCurrent()` for `shell-summary`, `BoundaryResolution.defer(loadSlowReport())` for `slow-report`, and `BoundaryResolution.updatable(loadInitialMetric(b.name), updates: streamMetricTicks(b.name))` (using default `defer: true`) for `live-cpu` and `live-mem`.
*   **Then**:
    1.  Upon `onListen`, `delivery.streamHtml` flushes `<head>`, `fast-cache` inline HTML (zero `<template for>` overhead), `shell-summary` inline HTML via `session.resumeCurrent` (without redundant JSON state re-serialization), `<fallback>` skeletons for `slow-report`, `live-cpu`, and `live-mem` via `session.advance()`, and the remaining document shell up to `body_end`.
    2.  As `live-cpu`, `live-mem`, and `slow-report` initial states finish out of order, `delivery.streamHtml` emits `<template for="wb{id}">` patches at `body_end` in completion order (`BoundaryMode.updatable` for the two live slots, `BoundaryMode.finalMode` for `slow-report`).
    3.  While `slow-report` is still resolving and after it commits, `live-cpu` and `live-mem` `Stream<RenderState>` ticks interleave `session.update(id, patch)` records concurrently over the open HTTP response.
    4.  Once `deferredCount == 0` and both `updates` streams close normally, `delivery.streamHtml` calls the final `session.advance()`, writing WebUI's terminal `[seq, 4, 0, {}]` record and `</body></html>`.

### CUJ 2: Pre-Commit Boundary Fallback vs. Post-Commit Fail-Closed Stream Truncation and Backpressure

*   **Given**: A Shelf streaming route configured with `resolveTimeout: Duration(milliseconds: 500)`, `onBoundaryFallback`, `maxPauseDuration: Duration(seconds: 30)`, and `onStreamDiagnostic`.
*   **When**:
    1.  Request A hits a deferred `BoundaryResolution.updatable` boundary whose combined pre-commit resolution (`onBoundary` + initial `state`) exceeds `500 ms`.
    2.  Request B commits a `BoundaryResolution.updatable` boundary's initial HTML, emits one valid update tick, and then throws an unhandled exception from its `updates` `Stream<RenderState>`.
    3.  Request C pauses TCP reads mid-stream and then disconnects early while two deferred futures and an active `updates` stream are still running.
*   **Then**:
    1.  On Request A (pre-commit failure), `onBoundaryFallback(boundary, TimeoutException, stackTrace)` runs in the caller's `Zone`, emits `WebUIBoundaryFallbackDiagnostic`, commits the fallback `RenderState` in `BoundaryMode.finalMode` at `body_end`, skips subscribing to `updates`, and completes the response cleanly with the terminal `[seq, 4, 0, {}]` record.
    2.  On Request B (post-commit failure), `delivery.streamHtml` cancels any sibling tasks and subscriptions, closes the native `WebUIStreamingSession` without emitting terminal `[seq, 4, 0, {}]` (so the browser treats the stream as truncated rather than firing a false hydration-complete event), emits `WebUIFatalTruncationDiagnostic`, and closes the HTTP response stream.
    3.  On Request C, `onPause` pauses active `updates` `StreamSubscription`s and arms the 30-second write-stall timer; upon client disconnect (`onCancel`), `delivery.streamHtml` cancels all active `updates` subscriptions immediately, closes the native session, releases any `WebUIStreamLimiter` slot, and emits `WebUIClientDisconnectedDiagnostic`.

### CUJ 3: Standalone v3.6.0 Frontend Bundling and Hardened Static Asset Delivery

*   **Given**: A fresh checkout of `package:webui_shelf` with `.webui/sdk` `3.6.0` staged, `npm install` executed in `example/web/` against the public npm registry, and no sibling `../webui` directory on disk.
*   **When**:
    1.  The developer runs `dart --packages=tool/empty_package_config.json tool/build_example.dart` and starts `example/main.dart` with `webuiCspMiddleware()` and `createWebUIStaticHandler('example/dist/public')`.
    2.  A browser loads `/`, `/users/ada`, `/stream`, and `/stream/defer`.
    3.  An HTTP client probes `/protocol.bin`, `/lazy.index.webui.js`, `/protocol.ssr.mjs`, `/protocol.ssr.d.mts`, `/lazy-card.webui.js`, and `/_webui/packs/shared.0123456789abcdef.json`.
*   **Then**:
    1.  `tool/build_example.dart` compiles `example/dist/protocol.bin` via `webui build`, typechecks `example/web/index.ts` and `example/web/streaming.ts` against `@microsoft/webui-framework@3.6.0` and `@microsoft/webui-delivery@3.6.0` via `tsc --noEmit`, and bundles split ESM chunks (including `startStreaming`'s lazy non-Chromium `streaming-dpu-fallback` chunk) into `example/dist/public/`.
    2.  Browser entrypoints boot cleanly with `startRuntime({ styles: inlineStyles, staticHosts })` and `startStreaming({ spans: streamingSpans, styles: streamingStyles, staticHosts: streamingStaticHosts })` under `webuiCspMiddleware`'s `script-src 'self' 'nonce-<N>'` policy.
    3.  `createWebUIStaticHandler` rejects `/protocol.bin`, `/lazy.index.webui.js`, `/protocol.ssr.mjs`, and `/protocol.ssr.d.mts` with `404 Not Found` (without `immutable` cache headers, falling through `example/main.dart`'s `Cascade` to its `Cache-Control: no-store` `404` route handler), while serving `/lazy-card.webui.js` (if present) and applying `Cache-Control: public, max-age=31536000, immutable` to `/_webui/packs/shared.0123456789abcdef.json`.

## Technical Plan (Architecture)

### 1. Package Boundaries, Dependency Pinning, and Re-Export Surface

`package:webui_shelf` preserves its two-library split (`package:webui_shelf/webui_shelf.dart` with zero `dart:io` dependencies, and `package:webui_shelf/io.dart` wrapping `package:shelf_static`) while aligning its upstream dependency graph and streaming exports with WebUI `v3.6.0`:

```text
+-----------------------------------------------------------------------------+
|                        Downstream Shelf Application                         |
+--------------------------------------+--------------------------------------+
                                       | imports
                 +---------------------+---------------------+
                 |                                           |
                 v                                           v
+-------------------------------------+   +-----------------------------------+
|  package:webui_shelf/webui_shelf    |   |     package:webui_shelf/io        |
|  (pure Dart; no dart:io)            |   |  (dart:io + shelf_static)         |
|                                     |   |                                   |
|  - WebUIDelivery                    |   |  - createWebUIStaticHandler       |
|    - render / renderRoute           |   |    (blocks protocol.bin,          |
|    - renderHtml / templatesHandler  |   |     lazy.webui.js,                |
|    - streamHtml(onBoundary)         |   |     lazy.*.webui.js, *.ssr.mjs,   |
|  - BoundaryResolution (sealed + 6   |   |     *.d.ts/.d.mts/.d.cts, *.map,  |
|    final subtypes)                  |   |     native libs, symlinks)        |
|  - WebUIBoundaryHandler / Fallback  |   +-----------------+-----------------+
|  - WebUIStreamLimiter               |                     |
|  - webuiCspMiddleware               |                     v
|  - isImmutableWebUIAsset            |   +-----------------------------------+
+------------------+------------------+   |     src/asset_policy.dart         |
                   |                      |     src/headers.dart              |
                   | show-filtered        +-----------------------------------+
                   v
+-------------------------------------+
|     package:microsoft_webui         |
|  git: microsoft/webui (path: dart,  |
|       ref: v3.6.0)                  |
|  + <workspace_root>/.webui/sdk      |
|    (sdk.json version == "3.6.0")    |
+-------------------------------------+
```

*   **Bootstrap order for `.webui/sdk` and `pubspec.yaml`:** `package:microsoft_webui`'s Native Assets `hook/build.dart` runs offline during `dart pub get`, `dart test`, and `dart build cli`, asserting exact equality between `webuiSdkVersion` (`'3.6.0'` at `ref: v3.6.0`) and `.webui/sdk/sdk.json`. Therefore, `.webui/sdk` must be populated with `https://github.com/microsoft/webui/releases/download/v3.6.0/webui-sdk-3.6.0-<os>-<arch>.tar.gz` (verified against its `.sha256` digest, or staged via `tool/stage_local_sdk.dart`) before running `dart pub get` on the updated `pubspec.yaml`.
*   **Filtered re-export updates in `lib/webui_shelf.dart`:**
    *   **From `package:microsoft_webui/microsoft_webui.dart`:** Continue re-exporting `BoundaryDescriptor` (which in `v3.6.0` adds `final bool deferrable`), `BoundaryKey`, `NoBoundaryKey`, `StringBoundaryKey`, `NumberBoundaryKey`, `HydrationPlugin`, `RenderState`, `WebUIDocumentInjection`, `WebUIException`, `WebUIRenderer`, and `webuiSdkVersion`. Remove `BoundaryResolver` from `webui_shelf.dart` exports because `WebUIDelivery.streamHtml` now accepts `WebUIBoundaryHandler` (`FutureOr<BoundaryResolution> Function(BoundaryDescriptor)`). Low-level FFI session types (`RenderOptions`, `WebUIStreamingSession`, `WebUIStreamingStep`, `BoundaryMode`) remain unexported.
    *   **From `src/streaming.dart`:** Export `BoundaryResolution`, its six final subtypes (`InlineBoundaryResolution`, `InlineCurrentBoundaryResolution`, `DeferBoundaryResolution`, `DeferCurrentBoundaryResolution`, `UpdatableBoundaryResolution`, `UpdatableCurrentBoundaryResolution`), `WebUIBoundaryHandler`, and `WebUIBoundaryFallback` so callers outside `webui_shelf` can unit-test `WebUIBoundaryHandler` functions directly and write exhaustive Dart 3 `switch` expressions when wrapping handlers. Remove `WebUIShelfStreamController`, `WebUIUpdatableSlot`, and `WebUIDelivery.streamSession`.

### 2. Unified `BoundaryResolution` Data Model and `WebUIDelivery.streamHtml` Signature

`WebUIDelivery.streamHtml` replaces both `streamHtml` (`3.5.1`) and `streamSession`:

```dart
/// Resolves each `<boundary>` discovered during [WebUIDelivery.streamHtml].
///
/// Avoid `await`ing slow futures inside an `async` handler before returning
/// [BoundaryResolution.defer] or [BoundaryResolution.updatable]; pass the
/// unawaited [Future] directly so shell flushing is not stalled.
typedef WebUIBoundaryHandler = FutureOr<BoundaryResolution> Function(
  BoundaryDescriptor boundary,
);

typedef WebUIBoundaryFallback = RenderState Function(
  BoundaryDescriptor boundary,
  Object error,
  StackTrace stackTrace,
);

sealed class BoundaryResolution {
  const BoundaryResolution();

  /// Commits [state] inline at the current HTML cursor in `BoundaryMode.finalMode`
  /// with zero `<template for>` or placeholder overhead.
  const factory BoundaryResolution.inline(
    FutureOr<RenderState> state,
  ) = InlineBoundaryResolution;

  /// Commits the boundary inline at the current HTML cursor against the
  /// session's retained state (`resumeCurrent`, `BoundaryMode.finalMode`).
  const factory BoundaryResolution.inlineCurrent() =
      InlineCurrentBoundaryResolution;

  /// Defers an entry-document boundary (`boundary.deferrable == true`) out of
  /// order via `session.advance()`, flushing `<fallback>` (or `<?marker>`) and
  /// the remaining document shell immediately, then commits [state] as a
  /// `<template for="wb{id}">` patch at `body_end` in completion order.
  ///
  /// Requires a [Future<RenderState>] so accidental `defer(await load())` calls
  /// fail at compile time; use [BoundaryResolution.inline] for synchronous data.
  /// Automatically falls back to inline resolution at the cursor when
  /// `boundary.deferrable` is `false`.
  const factory BoundaryResolution.defer(
    Future<RenderState> state,
  ) = DeferBoundaryResolution;

  /// Defers an entry-document boundary (`boundary.deferrable == true`) out of
  /// order and commits against retained session state (`resumeCurrent`) at
  /// `body_end` once optional [ready] completes.
  ///
  /// Automatically falls back to awaiting [ready] inline at the cursor when
  /// `boundary.deferrable` is `false`.
  const factory BoundaryResolution.deferCurrent([
    Future<void>? ready,
  ]) = DeferCurrentBoundaryResolution;

  /// Commits [initialState] in `BoundaryMode.updatable` (downgrading to
  /// `BoundaryMode.finalMode` at WebUI's 128-updatable-boundary cap) and
  /// streams each event from [updates] via `session.update`.
  ///
  /// [defer] defaults to `true`: when `boundary.deferrable` is `true`, parks
  /// the boundary during shell traversal so the full document shell and
  /// trailing `<script>` tags flush immediately and sibling updatable streams
  /// multiplex concurrently at `body_end`. When `boundary.deferrable` is
  /// `false` (or [defer] is explicitly `false`), commits inline at the cursor
  /// and drains [updates] before advancing.
  const factory BoundaryResolution.updatable(
    FutureOr<RenderState> initialState, {
    required Stream<RenderState> updates,
    bool defer,
  }) = UpdatableBoundaryResolution;

  /// Same as [BoundaryResolution.updatable], committing initial HTML against
  /// the session's retained state via `resumeCurrent` after optional [ready].
  const factory BoundaryResolution.updatableCurrent({
    required Stream<RenderState> updates,
    Future<void>? ready,
    bool defer,
  }) = UpdatableCurrentBoundaryResolution;
}

final class InlineBoundaryResolution extends BoundaryResolution {
  final FutureOr<RenderState> state;
  const InlineBoundaryResolution(this.state);
}

final class InlineCurrentBoundaryResolution extends BoundaryResolution {
  const InlineCurrentBoundaryResolution();
}

final class DeferBoundaryResolution extends BoundaryResolution {
  final Future<RenderState> state;
  const DeferBoundaryResolution(this.state);
}

final class DeferCurrentBoundaryResolution extends BoundaryResolution {
  final Future<void>? ready;
  const DeferCurrentBoundaryResolution([this.ready]);
}

final class UpdatableBoundaryResolution extends BoundaryResolution {
  final FutureOr<RenderState> initialState;
  final Stream<RenderState> updates;
  final bool defer;
  const UpdatableBoundaryResolution(
    this.initialState, {
    required this.updates,
    this.defer = true,
  });
}

final class UpdatableCurrentBoundaryResolution extends BoundaryResolution {
  final Stream<RenderState> updates;
  final Future<void>? ready;
  final bool defer;
  const UpdatableCurrentBoundaryResolution({
    required this.updates,
    this.ready,
    this.defer = true,
  });
}
```

*   **WebUI `v3.6.0` retained-state and `ready` semantics (`specs/streaming.md`):** `session.start(initialState)` freezes `initialState` as the session's retained state. Each `session.resume(id, state)` overlays `state`'s top-level keys onto retained state while preserving omitted top-level keys; `session.resumeCurrent(id)` renders against the current retained state without re-serializing JSON across FFI; and `session.update(id, patch)` renders independently without mutating retained state. On `deferCurrent([ready])` and `updatableCurrent(ready: ...)`, optional `Future<void>? ready` lets a boundary wait until a prerequisite `session.resume` has populated a retained top-level key (or an external gate completes) before committing at `body_end`.
*   **Updated `WebUIDelivery.streamHtml` signature in `lib/src/delivery.dart`:**

```dart
Response streamHtml(
  Request request, {
  RenderState initialState = const RenderState.empty(),
  required WebUIBoundaryHandler onBoundary,
  Duration? resolveTimeout,
  WebUIBoundaryFallback? onBoundaryFallback,
  Duration? maxPauseDuration,
  String? entryId,
  String? requestPath,
  String? nonce,
  String? cacheControl,
  Map<String, String>? headers,
});
```

*   **Internal FFI session seam (`WebUIStreamSessionHandle`):** Extended with the two `v3.6.0` `WebUIStreamingSession` members — `WebUIStreamingStep resumeCurrent(int boundaryInstanceId, {BoundaryMode mode = BoundaryMode.finalMode})` and `int get deferredCount`.

### 3. Two-Phase `WebUIStreamingSession` Driver State Machine

Because `WebUIRenderer.streamBytes` in `package:microsoft_webui` only supports sequential in-order `BoundaryMode.finalMode` commits, `delivery.streamHtml` drives its session handle across two coordinated phases:

```mermaid
flowchart TD
    Preflight["Preflight: validate args, verbs, basePath, partial Accept, HEAD"]
    Listen["onListen in capturedZone: open streaming session"]
    Start["Phase 1: session.start(initialState) -> emit initial shell bytes"]
    CheckStep{"step.boundary != null?"}
    CheckPhase1Done{"step.done == true?"}
    InvokeHandler["Call onBoundary(boundary) under single pre-commit resolveTimeout"]
    DispatchKind{"Effective mode (forcing inline if !boundary.deferrable)"}
    InlineCommit["Await state/ready (or onBoundaryFallback) -> resume / resumeCurrent"]
    InlineUpdatable{"Committed as inline updatable?"}
    DrainInline["Demand-paced subscription drains updates Stream via session.update"]
    AdvanceInline["session.advance() -> emit following shell bytes"]
    ParkDeferred["Attach immediate Future capture + remaining resolveTimeout; call session.advance() to emit placeholder"]
    AtBodyEnd{"Phase 2 at body_end: deferredCount > 0 or active updates?"}
    CommitDeferred["On each deferred completion: serialized resume / resumeCurrent (template patch for=wbN)"]
    StartDeferredUpdates["If committed as updatable: register & demand-pace updates Stream -> session.update"]
    FinalAdvance["All deferred committed & all updates done -> final session.advance() -> terminal record"]
    Complete["Stream complete: close session & HTTP response"]
    FailClosed["Unhandled error: cancel subscriptions, close session without terminal record, emit WebUIFatalTruncationDiagnostic"]

    Preflight --> Listen --> Start --> CheckStep
    CheckStep -- "Yes" --> InvokeHandler --> DispatchKind
    DispatchKind -- "Inline / InlineCurrent / inline Updatable" --> InlineCommit --> InlineUpdatable
    InlineUpdatable -- "Yes" --> DrainInline --> AdvanceInline --> CheckStep
    InlineUpdatable -- "No" --> AdvanceInline
    DispatchKind -- "Defer / DeferCurrent / deferred Updatable" --> ParkDeferred --> CheckStep
    CheckStep -- "No (shell cursor finished)" --> CheckPhase1Done
    CheckPhase1Done -- "Yes (0 boundaries or all inline)" --> Complete
    CheckPhase1Done -- "No (paused at body_end)" --> AtBodyEnd
    AtBodyEnd -- "Yes" --> CommitDeferred --> StartDeferredUpdates --> AtBodyEnd
    AtBodyEnd -- "No" --> FinalAdvance --> Complete
    InvokeHandler -. "unhandled error" .-> FailClosed
    InlineCommit -. "unhandled error" .-> FailClosed
    DrainInline -. "stream/update error" .-> FailClosed
    CommitDeferred -. "unhandled error" .-> FailClosed
    StartDeferredUpdates -. "stream/update error" .-> FailClosed
```

Key protocol and lifecycle invariants enforced by the driver:

1.  **Zero pre-`onListen` native allocation and preflight short-circuits:** Validation of `renderer.isClosed`, `entryId`, `nonce`, `resolveTimeout > Duration.zero`, and `maxPauseDuration > Duration.zero` runs synchronously before returning `Response.ok(...)`. Non-`GET`/`HEAD` requests return `405`, `basePath` mismatches return `404`, client-router partial `Accept` probes return empty `200 OK` `text/html` (`Content-Length: 0`, `Cache-Control: no-store`, `Vary: Accept`), and `HEAD` returns headers with an empty stream without opening a native session.
2.  **Immediate Phase 1 completion vs. `body_end` pause and automatic inline downgrade:**
    *   In WebUI's Rust continuation VM (`crates/webui-handler/src/streaming/vm.rs`), `session.start` or the final Phase 1 `session.advance()` pauses before `</body></html>` (`step.boundary == null, step.done == false`) **only** when `session.deferredCount > 0`. When a template has zero boundaries or resolves every boundary inline (`deferredCount == 0`), Phase 1 ends with `step.done == true` having already emitted `[seq, 4, 0, {}]</body></html>`, and the driver completes immediately without calling a second `session.advance()`.
    *   `<boundary>` occurrences inside component templates (such as `stream-page.html`) or ShadowRoots carry `boundary.deferrable == false`, where calling `session.advance()` on a pending boundary throws `boundary-not-deferrable`. Whenever `onBoundary` returns `DeferBoundaryResolution`, `DeferCurrentBoundaryResolution`, or `Updatable*` with `defer: true` for `boundary.deferrable == false`, the driver automatically downgrades `defer` to `false` and commits inline at the live cursor.
3.  **Single per-boundary pre-commit `resolveTimeout` budget and immediate eager-`Future` capture:**
    *   One per-boundary `resolveTimeout` deadline spans `onBoundary(boundary)` through initial `state` / `ready` resolution. Because `BoundaryResolution` constructors accept eager `Future<RenderState>`, `FutureOr<RenderState>`, and `Future<void>?` values, a `Future` passed to a deferred variant is already running while Phase 1 continues walking later inline boundaries; the driver attaches completion/error capture and the remaining `resolveTimeout` budget **immediately** before calling `session.advance()`.
    *   If `onBoundary(boundary)` or pre-commit `state` / `ready` throws or times out (including early rejection of a parked future while Phase 1 is still walking later boundaries), no unhandled error escapes to `Zone.current`. When `onBoundaryFallback` is provided, `onBoundaryFallback(boundary, error, stackTrace)` runs in the captured `Zone`, emits `WebUIBoundaryFallbackDiagnostic`, skips `updates`, and commits the fallback `RenderState` via `session.resume(..., BoundaryMode.finalMode)` (inline or once Phase 1 reaches `body_end`). When `onBoundaryFallback` is `null` or itself throws, the driver aborts fail-closed immediately.
4.  **`body_end` gate, commit-time 128-cap accounting, and demand-paced `Stream<RenderState>` multiplexing:**
    *   WebUI's Rust session engine (`crates/webui-handler/src/streaming/session.rs`) rejects deferred resumption until Phase 1 reaches `body_end`, and its `run_deferred_resume` path keeps `step.done == false` even after `session.deferredCount` reaches `0`. Deferred completions that settle during Phase 1 queue and flush in completion order as soon as Phase 1 pauses at `body_end`.
    *   The 128-updatable-boundary limit is checked and incremented **at commit time** across inline and deferred commits so pre-commit fallback slots never consume permits. On the 129th updatable commit, the driver commits in `BoundaryMode.finalMode`, emits `WebUIUpdatableCapDowngradedDiagnostic`, and leaves the cold `updates` stream unsubscribed.
    *   When a deferred boundary commits in `BoundaryMode.updatable`, its active-stream handle is registered inside the serialized commit turn before yielding to flush socket bytes, preventing `FinalAdvance` from racing ahead of `updates.listen(...)`. Both inline (`defer: false`) and deferred (`defer: true`) `updates` subscriptions pause per event until the serialized `session.update` + chunk-flush turn completes, preventing fast producers from buffering unbounded events in memory. Only when `session.deferredCount == 0` and all active `updates` streams have closed does the driver invoke the terminal `session.advance()`.
5.  **Backpressure, cancellation, and fail-closed truncation (`specs/streaming.md`):**
    *   Response stream `onPause` pauses every active `updates` subscription (including inline `updatable(..., defer: false)`) and starts the `maxPauseDuration` write-stall timer (`WebUIWriteStallTimeoutDiagnostic`); `onResume` cancels the timer and resumes paused subscriptions; `onCancel` cancels all active subscriptions, aborts pending boundary waits, closes the native session, and emits `WebUIClientDisconnectedDiagnostic`.
    *   Unhandled pre-commit failures, post-commit `updates` stream errors, or native `session.*` exceptions trigger fail-closed teardown: completing the shared abort signal (canceling pending timers and suppressing post-abort fallbacks), canceling active subscriptions, closing the native session **without** emitting terminal `[seq, 4, 0, {}]`, emitting `WebUIFatalTruncationDiagnostic` once, and closing the HTTP stream.

### 4. Static Asset Denylist and Immutable Cache Policy (`lib/src/io/static_handler.dart`, `lib/src/asset_policy.dart`)

*   **Segment denylist additions in `createWebUIStaticHandler` (`package:webui_shelf/io.dart`):**
    *   Block owner-split `v3.6.0` bundler lazy sidecars (`lazy.*.webui.js` alongside existing `lazy.webui.js`), while continuing to allow `<lazy-*>` Web Component bundles whose tag names contain a hyphen after `lazy` (such as `lazy-card.webui.js` and `components/lazy-card.<16-lower-hex>.webui.js`).
    *   Block `--emit-js-ssr` JavaScript SSR server modules (`*.ssr.mjs`) and ESM/CJS TypeScript declaration files (`*.d.mts`, `*.d.cts` alongside existing `*.d.ts`).
*   **Immutable pack matching (`lib/src/asset_policy.dart`):**
    *   `v3.6.0` deduplicates shared lazy component definitions into `_webui/packs/shared.<16-lower-hex>.json`. Existing pack matching under `_webui/packs/` already classifies `shared.<16-lower-hex>.json` as `Cache-Control: public, max-age=31536000, immutable`; documentation comments and unit tests lock in this contract.

### 5. Standalone `v3.6.0` Browser Entrypoints and Build Pipeline (`example/web/`, `tool/build_example.dart`)

*   **Public npm dependency isolation (`example/web/package.json` & `example/web/package-lock.json`):**
    *   `example/web/package.json` (`"private": true`, `"type": "module"`) declares `devDependencies` from the public npm registry (`@microsoft/webui: "3.6.0"`, `@microsoft/webui-framework: "3.6.0"`, `@microsoft/webui-delivery: "3.6.0"`, `esbuild`, and `typescript`), paired with a committed `example/web/package-lock.json` for reproducible `npm ci` / `npm install` builds.
    *   `example/web/types/webui.d.ts` is deleted, `"paths"` overrides are removed from `example/web/tsconfig.json`, and `example/web/node_modules/` is added to `.gitignore`.
*   **Opt-in `3.6.0` pure-ESM browser entrypoints:**
    *   `example/web/streaming.ts` replaces deleted `@microsoft/webui-framework/streaming.js` with `@microsoft/webui-framework/streaming-runtime.js` and passes the three capabilities required by `example/web` (`--css style`, component-owned `<boundary>` spans in `stream-page.html`, and scriptless static hosts, installing `inlineStyles()` alongside `staticHosts()` inside the lazy `streamingStaticHosts` loader so styled Shadow DOM scriptless hosts can upgrade before the `<body>` runtime entry executes).
    *   `example/web/islands.ts` provides a dedicated runtime-only end-of-`<body>` entry for streamed pages (`startRuntime({ styles: inlineStyles, staticHosts })` + interactive islands without `WebUIRouter`), while `example/web/index.ts` serves buffered SPA pages (`startRuntime({ styles: inlineStyles, staticHosts })` + `new WebUIRouter().start({ excludePaths: ['/stream'], ... })`), gated via `<if condition="streaming">` / `<if condition="!streaming">` in `example/web/index.html`.
    *   `example/web/index.html` retains `<route path="/stream" component="stream-page" exact />` (exercising non-deferrable component-scoped streaming on `/stream` and `/stream/live`) and adds an entry-document `<if condition="deferStream">` view for `/stream/defer` containing five entry-document `<boundary>` slots with `<fallback>` skeletons (including reactive `<telemetry-feed>` and `<app-counter>` islands) to exercise out-of-order DPU `<template for="wb{id}">`, `BoundaryResolution.inline`, `BoundaryResolution.inlineCurrent()`, `BoundaryResolution.defer(...)`, and concurrent `BoundaryResolution.updatable(...)` (default `defer: true`), reachable via navigation links in `app-shell.html` and `stream-page.html` and styled via `transitions.css`.
*   **CLI resolution, bundler pipeline, and Node-free test fallback (`tool/build_example.dart`, `test/ffi_e2e_and_aot_test.dart`):**
    *   Both tools drop all `../webui` directory probes and esbuild `--alias:@microsoft/webui-*` flags, resolving `webui` strictly in order: `WEBUI_CLI` environment variable (failing fast if set to a missing file), `example/web/node_modules/.bin/webui` (`.cmd` on Windows with `runInShell: Platform.isWindows`), or `PATH`.
    *   `tool/build_example.dart` runs `webui build`, `tsc --noEmit -p example/web/tsconfig.json`, and `esbuild example/web/index.ts example/web/islands.ts example/web/streaming.ts example/web/transitions.css --bundle --format=esm --splitting --tsconfig=example/web/tsconfig.json --outdir=<outDir>/public`. Under `--splitting`, `startStreaming`'s dynamic `import('./streaming-dpu-fallback.js')` for non-Chromium browsers emits a same-origin chunk in `<outDir>/public/` compatible with `webuiCspMiddleware`'s `script-src 'self' 'nonce-<N>'` policy.
    *   `test/ffi_e2e_and_aot_test.dart` preserves Node-free `WEBUI_SHELF_TEST_PROTOCOL` test execution when `example/web/node_modules` is absent, and runs `tool/build_example.dart --out <tempDir>` once in `setUpAll` when `example/web/node_modules` exists so `protocol.bin` and `<tempDir>/public/` are verified without duplicate compilation.

## Alternatives Considered

### Alternative A: Keep Two Streaming Tiers (`BoundaryResolution` on `streamHtml` + Imperative `streamSession` Escape Hatch)

*   **Pros**: Retains manual step-by-step cursor control (`WebUIShelfStreamController`, `WebUIUpdatableSlot`) for callers who want to interleave `update()` patches across multiple non-deferrable component-scoped boundaries before calling `advance()`.
*   **Cons**: Doubles the streaming API surface in `package:webui_shelf/webui_shelf.dart` (`streamHtml` + `BoundaryResolution` alongside `streamSession` + `WebUIShelfStreamController` + `WebUIUpdatableSlot`). In WebUI `v3.6.0`, independent concurrent boundaries are authored in entry-document scope (`boundary.deferrable == true`), where `BoundaryResolution.updatable(...)` (`defer: true` by default) already multiplexes concurrent `Stream<RenderState>` feeds at `body_end`. Callers needing manual low-level FFI session stepping already have `delivery.renderer.openStream()` by declaring a direct `package:microsoft_webui` dependency matching `webui_shelf`'s `git:` descriptor.
*   **Reason for Rejection**: A single declarative `delivery.streamHtml` API with `sealed class BoundaryResolution` covers all canonical WebUI `v3.6.0` streaming modes without duplicating `WebUIStreamingSession` in a second Shelf wrapper.

### Alternative B: Keep `streamHtml` Returning Bare `FutureOr<RenderState>` with a Route-Wide `deferDeferrable` Flag + Put Advanced Modes in `streamSession`

*   **Pros**: Minimizes code churn from the `3.5.1` implementation and avoids wrapping single-shot returns in `BoundaryResolution.inline(...)`.
*   **Cons**: In WebUI `v3.6.0`, `protocol.bin` marks `boundary.deferrable = true` on *every* `<boundary>` in an entry-document HTML parent regardless of whether `defer` or `<fallback>` was written in HTML. A route-wide `deferDeferrable` flag forces placeholder deferral and `<template for>` patching even on cached or fallback-free boundaries, and forces route handlers to be rewritten as imperative `while (!controller.isDone)` cursor loops whenever a boundary needs per-occurrence cache-hit inline vs. cache-miss deferral, `resumeCurrent`, or a live `Stream<RenderState>` feed.
*   **Reason for Rejection**: Per-boundary `BoundaryResolution` return values mirror WebUI `v3.6.0`'s per-occurrence hybrid session model and let route handlers switch between inline, deferred, retained-state, and updatable modes in one `switch` arm.

### Alternative C: Lazy Loader Closures on Deferred `BoundaryResolution` Variants Bounded by `maxConcurrentDeferred`

*   **Pros**: Accepting `Future<RenderState> Function()` closures (`BoundaryResolution.defer(() => load())`) paired with `maxConcurrentDeferred` on `delivery.streamHtml` lets the streaming driver delay starting async work on pages with dozens of deferred boundaries, start each slot's `resolveTimeout` when its closure is invoked, and skip unstarted closures on early client disconnects.
*   **Cons**: Requires `() =>` closure boilerplate on `defer` and `updatable` callsites, only limits concurrency within a single HTTP response rather than across concurrent requests (where database pools, HTTP clients, or `package:pool` enforce isolate- or process-wide limits), and still fails to throttle if a caller instantiates a `Future` before returning the closure.
*   **Reason for Rejection**: Eager `Future<RenderState>` and `FutureOr<RenderState>` values (`BoundaryResolution.defer(load())`) avoid closure ceremony across `BoundaryResolution` constructors while leaving backend query pooling to the application's data layer and using `WebUIStreamLimiter` for stream-level concurrency admission.

### Alternative D: Broad Static Denylist Additions (`*.bin`, Generic Project Configs, and `.map` Base-Name Stripping)

*   **Pros**: Attempts to catch custom `--out` protocol filenames (such as `app.bin`) or repository metadata (`package.json`, `tsconfig.json`, `metafile.json`) if an application points `createWebUIStaticHandler` at a project root or bundler scratch directory.
*   **Cons**: Blocking arbitrary `*.bin` or `.json` filenames risks breaking valid browser binary or JSON assets; `createWebUIStaticHandler` already rejects Dart package roots containing `pubspec.yaml`; and `webui build` in `v3.6.0` never emits `.map` files for `*.ssr.mjs`, `*.d.mts`, or `lazy.*.webui.js`.
*   **Reason for Rejection**: `createWebUIStaticHandler` blocks strictly the non-public files `webui build` actually emits in `v3.6.0` (`lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, `*.d.cts`) alongside existing server artifacts, while documentation continues to recommend serving a dedicated `dist/public/` directory.

--------------------------------------------------------------------------------

## Non-Functional Requirements

### Security & Privacy

*   **CSP3 compatibility with `v3.6.0` split streaming chunks:** `webuiCspMiddleware` preserves W3C `base64-value` nonce validation, `script-src 'self' 'nonce-<N>'`, and the `style-src-elem` / `style-src-attr 'unsafe-inline'` split. Under `esbuild --splitting`, `@microsoft/webui-framework`'s dynamic `import('./streaming-dpu-fallback.js')` for non-Chromium browsers resolves as a same-origin module script covered by `'self'` without weakening CSP3 directives, while `v3.6.0` hoisted `<link rel="preload">` / `<link rel="modulepreload">` hints ahead of `<template for="wb{id}">` preserve response CSP nonces on compiler-generated style preloads.
*   **Static build-artifact containment (`package:webui_shelf/io.dart`):** `isAllowedWebUIStaticSegments` blocks `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` across both percent-decoded URL segments and `resolveSymbolicLinks()` canonical relative segments, preventing exposure via mixed case (`/LAZY.INDEX.WEBUI.JS`), percent-encoding (`/%6cazy.index.webui.js`), or NTFS 8.3 short-name aliases.
*   **Fail-closed stream truncation (`specs/streaming.md`):** Unhandled pre-commit or post-commit `updates` errors close the native session and HTTP stream without emitting WebUI's `[seq, 4, 0, {}]` terminal record, ensuring the browser treats interrupted streams as truncated rather than firing a false hydration-complete signal.

### Performance, Memory & Resource Bounds

*   **Zero pre-`onListen` native allocation and retained-state commits without JSON re-serialization:** `delivery.streamHtml` opens no native `WebUIStreamingSession` until `StreamController.onListen`. `BoundaryResolution.inlineCurrent()`, `deferCurrent()`, and `updatableCurrent(...)` invoke `WebUIStreamingSession.resumeCurrent`, skipping redundant Dart JSON serialization and FFI state copying when boundary fields are already present in retained state.
*   **Updatable cap, demand pacing, and backpressure bounds:** WebUI's per-response `128`-updatable-boundary limit (`MAX_UPDATABLE_OCCURRENCES`) auto-downgrades the 129th committed updatable boundary to `BoundaryMode.finalMode` without subscribing to its cold `updates` `Stream<RenderState>`. Active `updates` subscriptions are demand-paced per event and forward `onPause`, `onResume`, and `onCancel`, bounded by `maxPauseDuration` (default `30s`) and `WebUIStreamLimiter` (default `64` concurrent streams per isolate).

### Observability & Distributed Tracing

*   **`Zone` propagation and typed post-header diagnostics:** `delivery.streamHtml` captures `Zone.current` synchronously and executes `onListen`, `onBoundary`, `onBoundaryFallback`, `updates` stream callbacks, and `onStreamDiagnostic` within that `Zone`. All five `WebUIStreamDiagnostic` subtypes (`WebUIBoundaryFallbackDiagnostic`, `WebUIUpdatableCapDowngradedDiagnostic`, `WebUIWriteStallTimeoutDiagnostic`, `WebUIClientDisconnectedDiagnostic`, `WebUIFatalTruncationDiagnostic`) remain active under the unified streaming driver.

### Rollout & Dependency Lifecycle

*   **In-place Git release-tag pin (`v3.6.0`):** Advancing from `Stage 1` (pre-release commit SHA) to `Stage 2` (pinned Git release tag) in [webui_shelf.md](./webui_shelf.md)'s dependency lifecycle, the upgrade lands directly at `0.1.0` (`publish_to: none`) pinned to `microsoft/webui` tag `v3.6.0` (`path: dart`), paired with `.webui/sdk` `3.6.0` and public-npm `3.6.0` packages in `example/web/package.json`. `tool/stage_local_sdk.dart` and `pubspec_overrides.yaml.example` remain available for contributors testing unreleased upstream commits.

### Risks & Limits

*   **Disjoint top-level keys across out-of-order `resume` and `*Current` boundaries:** Because every `session.resume` replaces its supplied top-level keys on retained session state, concurrent out-of-order `resume` calls and `*Current` boundaries must use disjoint top-level state keys (or gate `deferCurrent` / `updatableCurrent` via `ready`) rather than sharing generic root keys.
*   **Cold single-subscription `updates` streams and `WebUIStreamLimiter` hold times:** `updates` streams passed to `BoundaryResolution.updatable` / `updatableCurrent` should be cold single-subscription streams (such as `async*` generators) so pre-commit fallback or 129th-slot cap downgrades incur zero background work, and stream lifetimes should remain bounded because each open response holds one `WebUIStreamLimiter` permit until completion or disconnect.
*   **HTML cursor blocking when opting into `defer: false`:** Passing `defer: false` on `BoundaryResolution.updatable` or `updatableCurrent` (or authoring `<boundary>` inside a non-deferrable component template) holds the HTML cursor until `updates` closes, withholding trailing HTML, later boundaries, and end-of-`<body>` `<script>` tags; `BoundaryResolution.updatable` and `updatableCurrent` therefore default to `defer: true`.
*   **Dedicated `dist/public/` static directory when `serveSourceMaps: true`:** Although `webui build` in `v3.6.0` never emits `.map` files for `*.ssr.mjs`, `*.d.mts`, or `lazy.*.webui.js`, applications enabling `serveSourceMaps: true` should point `createWebUIStaticHandler` at a dedicated `dist/public/` bundle directory rather than a shared compiler output root.

## Additional Resources

*   Upstream release and specifications (`v3.6.0`): [Microsoft WebUI `v3.6.0`](https://github.com/microsoft/webui/releases/tag/v3.6.0), [specs/streaming.md](https://github.com/microsoft/webui/blob/v3.6.0/specs/streaming.md), [docs/learn/directives/boundary.md](https://github.com/microsoft/webui/blob/v3.6.0/docs/learn/directives/boundary.md), and [docs/build/integrations/dart.md](https://github.com/microsoft/webui/blob/v3.6.0/docs/build/integrations/dart.md)
*   Baseline package architecture design: [webui_shelf.md](./webui_shelf.md)

## Future Improvements

*   **`pub.dev` publication (`Stage 3` in [webui_shelf.md](./webui_shelf.md)):** Once upstream publishes `package:microsoft_webui` (`^3.6.0`) to `pub.dev`, remove `publish_to: none` and replace the `git:` dependency descriptor in `pubspec.yaml` with a hosted version constraint.
*   **C FFI `RenderOptions.inventory` / `styleInventory` support:** In WebUI `v3.6.0`, buffered SSR `#webui-data` inventory deduplication (`RenderOptions.inventory` and `styleInventory`) is exposed only in Rust and Node, not in `webui_render_options_t`. If upstream exposes those fields over `libwebui_ffi`, `WebUIDelivery` can opt into cookie/header inventory forwarding without changing route handler signatures.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### Target Files to Create/Modify

All target paths below are relative to the repository root. Before running `dart pub get` in Phase 2, download `https://github.com/microsoft/webui/releases/download/v3.6.0/webui-sdk-3.6.0-<os>-<arch>.tar.gz` and its `.sha256` file, verify the SHA-256 digest, and extract into gitignored `.webui/sdk/` (`rm -rf .webui/sdk && mkdir -p .webui/sdk && tar -xzmf webui-sdk-3.6.0-<os>-<arch>.tar.gz -C .webui/sdk`, or stage via `dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart <webui_repo>`) so `package:microsoft_webui`'s `hook/build.dart` matches `webuiSdkVersion == '3.6.0'`.

#### Execution Order & Checkpoints

Execute the target files in four incremental phases so `dart analyze --fatal-infos` and phase-scoped tests stay green at every checkpoint:

1.  **Phase 1 — Static Denylist & Asset Policy (`#7, #8, #21, #22`):** Edit `static_handler.dart`, `asset_policy.dart`, and their unit tests; verify with `dart analyze --fatal-infos` and `dart test test/static_handler_test.dart test/asset_policy_test.dart`.
2.  **Phase 2 — `3.6.0` SDK/Pub Pin, Unified `BoundaryResolution` Core & Unit Tests (`#1, #3–#6, #17–#20` + minimal `BoundaryResolution` callsite updates in `#15, #23`):** Stage `.webui/sdk` `3.6.0`, update `pubspec.yaml`, run `dart pub get`, update `lib/` and fake-backed unit tests; verify with `dart analyze --fatal-infos` and `dart test --exclude-tags aot test/streaming_test.dart test/concurrency_test.dart test/delivery_test.dart`.
3.  **Phase 3 — Standalone `example/web` `3.6.0` Frontend, `/stream/defer` Route & Real-FFI / AOT E2E (`#2, #9–#16, #23, #33–#36`):** Run `npm install` in `example/web/`, run `dart --packages=tool/empty_package_config.json tool/build_example.dart`, and verify `dart test` plus `dart test --run-skipped -t aot`.
4.  **Phase 4 — Bundled Agent Skills, Documentation & Coverage Gates (`#24–#32`):** Update all four `skills/`, `README.md`, `example/README.md`, `CHANGELOG.md`, and `docs/designs/webui_shelf.md`; run full formatting, analysis, `skills_lint_test.dart`, and branch/line coverage gates.

#### 1. `pubspec.yaml` ([Modify])

*   **Type / Scope**: Dart Package Manifest
*   **Rationale**: Replaces the pre-release `3.5.1` commit SHA pin with the official `v3.6.0` Git release tag of `package:microsoft_webui` while keeping `publish_to: none` until upstream publishes `microsoft_webui` on `pub.dev`.
*   **Proposed Changes**: Update `dependencies.microsoft_webui.git.ref` from `ba185a7fc82a7fec292141d3fa9467db627e7d70` to `v3.6.0` (preserving `url: https://github.com/microsoft/webui.git` and `path: dart`).

#### 2. `.gitignore` ([Modify])

*   **Type / Scope**: Git Ignore Configuration
*   **Rationale**: Prevents `example/web/node_modules/` from dirtying the working tree while allowing `example/web/package-lock.json` to be committed for deterministic `npm ci` / `npm install` builds.
*   **Proposed Changes**: Add `example/web/node_modules/` alongside existing `.webui/` and `example/dist/` ignore rules (do not ignore `example/web/package-lock.json`).

#### 3. `lib/webui_shelf.dart` ([Modify])

*   **Type / Scope**: Public Dart Library Entrypoint
*   **Rationale**: Exposes the unified `BoundaryResolution` streaming surface and removes `3.5.1` two-tier `streamSession` symbols and `BoundaryResolver`.
*   **Proposed Changes**:
    *   Remove `BoundaryResolver` from the `export 'package:microsoft_webui/microsoft_webui.dart' show ...` directive (`BoundaryDescriptor` remains exported and now carries `deferrable` from `v3.6.0`).
    *   Update `export 'src/streaming.dart'` to `show BoundaryResolution, DeferBoundaryResolution, DeferCurrentBoundaryResolution, InlineBoundaryResolution, InlineCurrentBoundaryResolution, UpdatableBoundaryResolution, UpdatableCurrentBoundaryResolution, WebUIBoundaryFallback, WebUIBoundaryHandler`, removing `WebUIShelfStreamController` and `WebUIUpdatableSlot`.

#### 4. `lib/src/streaming.dart` ([Modify])

*   **Type / Scope**: Core Progressive Streaming Engine
*   **Rationale**: Replaces the separate `renderer.streamBytes` (`finalMode`-only) and `buildStreamSessionResponse` (`WebUIShelfStreamController` / `WebUIUpdatableSlot`) pipelines with a single two-phase `WebUIStreamSessionHandle` driver implementing `BoundaryResolution`.
*   **Proposed Changes**:
    *   Remove unused `BoundaryResolver` from the `package:microsoft_webui/microsoft_webui.dart` `show` import so `dart analyze --fatal-infos` passes cleanly.
    *   Define `WebUIBoundaryHandler`, `WebUIBoundaryFallback`, and `sealed class BoundaryResolution` with its six exported `final class` subtypes as specified in Technical Plan §2 (`DeferBoundaryResolution(Future<RenderState> this.state)`, and `this.defer = true` defaults on `UpdatableBoundaryResolution` and `UpdatableCurrentBoundaryResolution`).
    *   Extend `WebUIStreamSessionHandle` and `_NativeStreamSessionAdapter` with `WebUIStreamingStep resumeCurrent(int boundaryInstanceId, {BoundaryMode mode = BoundaryMode.finalMode})` and `int get deferredCount`.
    *   Delete `WebUIShelfStreamController`, `WebUIUpdatableSlot`, and `buildStreamSessionResponse`.
    *   Rewrite `buildStreamHtmlResponse` around `sessionOpener` and `onBoundary`:
        *   **Phase 1 shell walk & termination guard:** Walk `session.start` / `session.advance()`, forcing inline resolution when `!boundary.deferrable`; exit immediately when Phase 1 ends with `step.done == true` (zero boundaries or all-inline streams) without calling a second `session.advance()`.
        *   **Single pre-commit `resolveTimeout` & `onBoundaryFallback`:** Reuse `_raceWithTimeoutAndAbort` so one per-boundary `resolveTimeout` budget covers `onBoundary(boundary)` plus initial `state` / `ready` (attaching immediate completion/error capture to parked eager futures before `session.advance()`). Route pre-commit throws or timeouts from either `onBoundary` or `state` / `ready` through `onBoundaryFallback` via `session.resume(..., BoundaryMode.finalMode)` (`WebUIBoundaryFallbackDiagnostic`), while native `session.*` throws and unhandled failures complete `abortCompleter` and trigger fail-closed truncation (`WebUIFatalTruncationDiagnostic`).
        *   **Commit-time 128-cap accounting & pre-yield updatable registration:** Check and increment `_committedUpdatableCount` (`0..128`) at commit time (auto-downgrading the 129th commit to `BoundaryMode.finalMode` with `WebUIUpdatableCapDowngradedDiagnostic` without subscribing `updates`), and register active-stream tokens inside the `_AsyncTurnLock` commit turn before `emitChunk` yields so `FinalAdvance` cannot race `updates.listen(...)`.
        *   **Demand-paced `StreamSubscription` management:** Manage both inline (`defer: false`) and deferred (`defer: true`) `updates` streams via explicit `StreamSubscription` records (never `await for`) with per-subscription controller-pause tracking (immediately pausing subscriptions opened while the controller is paused), pausing each subscription per event (`sub.pause(turnFuture)`) until its `_AsyncTurnLock` (`waitIfPaused` -> `session.update` -> `emitChunk`) finishes, and serializing `onDone` terminal checks behind `_AsyncTurnLock`.

#### 5. `lib/src/delivery.dart` ([Modify])

*   **Type / Scope**: Core Shelf HTTP Delivery Controller
*   **Rationale**: Wires `WebUIDelivery.streamHtml` to `WebUIBoundaryHandler` and `_sessionOpener`, and removes `WebUIDelivery.streamSession`.
*   **Proposed Changes**:
    *   Remove `BoundaryResolver` from `package:microsoft_webui` imports.
    *   Update `WebUIDelivery.streamHtml` to accept `required WebUIBoundaryHandler onBoundary` and forward `sessionOpener: _sessionOpener` to `buildStreamHtmlResponse`.
    *   Delete `WebUIDelivery.streamSession`.
    *   Update doc comments on `WebUIDelivery`, `streamHtml`, and `createWebUIDeliveryForTesting` to describe unified `BoundaryResolution` streaming.

#### 6. `lib/src/diagnostics.dart` ([Modify])

*   **Type / Scope**: Post-Header Streaming Diagnostics
*   **Rationale**: Removes stale doc-comment references to removed `streamSession`.
*   **Proposed Changes**: Update doc comments on `WebUIStreamDiagnostic` and its subtypes to reference `WebUIDelivery.streamHtml` and `BoundaryResolution.updatable` / `updatableCurrent`.

#### 7. `lib/src/io/static_handler.dart` ([Modify])

*   **Type / Scope**: Filesystem Static Asset Handler (`package:webui_shelf/io.dart`)
*   **Rationale**: Blocks the new non-public build outputs `webui build` emits in `v3.6.0` without blocking valid `<lazy-*>` Web Component assets.
*   **Proposed Changes**:
    *   In `isAllowedWebUIStaticSegments`, reject segments where `lower.startsWith('lazy.') && lower.endsWith('.webui.js')`, `lower.endsWith('.ssr.mjs')`, `lower.endsWith('.d.mts')`, or `lower.endsWith('.d.cts')`.
    *   Update `createWebUIStaticHandler` doc comments to list `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts`.

#### 8. `lib/src/asset_policy.dart` ([Modify])

*   **Type / Scope**: Static Asset Cache-Policy Classifier
*   **Rationale**: Documents immutable cache matching for `v3.6.0` deduplicated `_webui/packs/shared.<16-lower-hex>.json` hydration packs.
*   **Proposed Changes**: Update `isImmutableWebUIAsset` doc comments to note that `_webui/packs/<owner>.<16-lower-hex>.json` includes `v3.6.0` deduplicated `_webui/packs/shared.<16-lower-hex>.json` packs.

#### 9. `example/web/package.json` ([Create])

*   **Type / Scope**: Frontend npm Manifest
*   **Rationale**: Replaces manual TypeScript `.d.ts` stubs and sibling `../webui` monorepo coupling with exact `3.6.0` packages from the public npm registry.
*   **Proposed Changes**: Create `example/web/package.json` (`"private": true`, `"type": "module"`) declaring `devDependencies` for `@microsoft/webui: "3.6.0"`, `@microsoft/webui-framework: "3.6.0"`, `@microsoft/webui-delivery: "3.6.0"`, `esbuild: "0.25.12"`, and `typescript: "^5.8.0"`.

#### 10. `example/web/types/webui.d.ts` ([Delete])

*   **Type / Scope**: Temporary `3.5.1` Ambient TypeScript Stubs
*   **Rationale**: Eliminates stale hand-written module declarations that hid deleted `@microsoft/webui-framework/streaming.js` and `3.6.0` `startRuntime` / `startStreaming` options.
*   **Proposed Changes**: Delete `example/web/types/webui.d.ts` (and the empty `example/web/types/` directory).

#### 11. `example/web/tsconfig.json` ([Modify])

*   **Type / Scope**: Frontend TypeScript Configuration
*   **Rationale**: Resolves `@microsoft/webui-framework` and `@microsoft/webui-delivery` export maps directly from `example/web/node_modules/` during `tsc --noEmit`.
*   **Proposed Changes**: Remove only `"paths"` (no `"baseUrl"` is present), retaining existing `"target": "ESNext"`, `"module": "ESNext"`, `"moduleResolution": "bundler"`, `"lib": ["ESNext", "DOM", "DOM.Iterable"]`, `"strict": true`, `"noEmit": true`, `"experimentalDecorators": true`, `"useDefineForClassFields": false`, `"skipLibCheck": true`, and `"include": ["**/*.ts"]`.

#### 12. `example/web/streaming.ts` ([Modify])

*   **Type / Scope**: Browser Progressive Streaming Coordinator Entrypoint
*   **Rationale**: Migrates the streaming coordinator off deleted `@microsoft/webui-framework/streaming.js` onto pure-ESM `startStreaming(options?)` with explicit `v3.6.0` capability opt-ins.
*   **Proposed Changes**: Import `startStreaming` from `@microsoft/webui-framework/streaming-runtime.js`, `streamingSpans` from `@microsoft/webui-framework/streaming/spans.js`, `streamingStyles` from `@microsoft/webui-framework/streaming/styles.js`, and `streamingStaticHosts` from `@microsoft/webui-framework/streaming/static-hosts.js`, and invoke `startStreaming({ spans: streamingSpans, styles: streamingStyles, staticHosts: streamingStaticHosts(...) })` with a lazy loader that installs `inlineStyles()` from `@microsoft/webui-framework/styles/style.js` before `staticHosts()` from `@microsoft/webui-framework/static-hosts.js`.

#### 13. `example/web/index.ts` ([Modify]) & `example/web/islands.ts` ([New])

*   **Type / Scope**: Browser Hydration Runtime and Client Router Entrypoints
*   **Rationale**: Separates buffered SPA client routing (`WebUIRouter`, which bootstraps from `#webui-data.chain`) from progressive HTML streaming pages (`delivery.streamHtml`), while configuring `startRuntime` with `example/web`'s `--css style` and scriptless static-host capabilities.
*   **Proposed Changes**: In `example/web/index.ts` (loaded on `<if condition="!streaming">`), import `inlineStyles` and `staticHosts`, call `startRuntime({ styles: inlineStyles, staticHosts })`, and configure `excludePaths: ['/stream']` in `router.start(...)`. Add `example/web/islands.ts` (loaded on `<if condition="streaming">`) calling `startRuntime({ styles: inlineStyles, staticHosts })` after importing interactive islands without `WebUIRouter`.

#### 14. `example/web/index.html` ([Modify])

*   **Type / Scope**: WebUI Entry HTML Document
*   **Rationale**: Adds an entry-document `<if condition="deferStream">` view for `/stream/defer` whose `<boundary>` occurrences carry `boundary.deferrable == true` (alongside existing component-scoped `<route path="/stream" component="stream-page" exact />` where `boundary.deferrable == false`) to demonstrate and E2E-test `v3.6.0` out-of-order DPU `<template for="wb{id}">` streaming.
*   **Proposed Changes**: Add an entry-document `<if condition="deferStream">...</if>` view in `example/web/index.html` containing five entry-document `<boundary>` slots with disjoint top-level template bindings (`{{pageTitle}}`, `{{shellSummary}}`, `{{fastCache}}`, `{{slowReport}}`, `{{liveCpu}}`, `{{liveMem}}`): `fast-cache` (no `<fallback>`), `shell-summary` (no `<fallback>`, reading `{{shellSummary}}` from `initialState`), `slow-report` (declared before the live slots, with `<fallback>` skeleton markup), and `live-cpu` and `live-mem` (each with `<fallback>` skeleton markup rendering `<telemetry-feed>` / `<app-counter>` content).

#### 15. `example/main.dart` ([Modify])

*   **Type / Scope**: Runnable Example Shelf HTTP Server
*   **Rationale**: Migrates the example server off removed `streamSession` / `WebUIShelfStreamController` and demonstrates component-scoped in-order streaming (`/stream`, `/stream/live`) alongside entry-document out-of-order DPU streaming (`/stream/defer`).
*   **Proposed Changes**:
    *   Update `/stream` (`streamFinalHandler`) to return `BoundaryResolution.inline(...)` from `delivery.streamHtml`.
    *   Rewrite `/stream/live` (`streamLiveHandler`) to call `delivery.streamHtml` (`requestPath: '/stream'`) returning `BoundaryResolution.updatable(..., updates: ...)` with an `async*` `Stream<RenderState>` generator (automatically downgrading default `defer: true` to inline on `stream-page`'s non-deferrable component boundaries) and `BoundaryResolution.inline(...)`.
    *   Add `/stream/defer` (`streamDeferHandler`, wrapped in `limiter.middleware`) calling `delivery.streamHtml` with `initialState` (`pageTitle`, `shellSummary`) and returning `BoundaryResolution.inline(...)` for `fast-cache`, `BoundaryResolution.inlineCurrent()` for `shell-summary`, `BoundaryResolution.defer(...)` for `slow-report`, and `BoundaryResolution.updatable(..., updates: ...)` (default `defer: true`) for `live-cpu` and `live-mem`. Gate `slow-report`'s future on a `Completer<void>` released only after `live-cpu` and `live-mem` resolve their initial states (plus `streamStepDelay`) so out-of-order `<template for="wb...">` completion is deterministic even when `streamStepDelay == Duration.zero`.

#### 16. `tool/build_example.dart` ([Modify])

*   **Type / Scope**: Pure-Stdlib Frontend Build Script
*   **Rationale**: Drops temporary `../webui` binary probes and esbuild TypeScript source aliases, and adds `tsc --noEmit` validation against `example/web/node_modules/@microsoft/webui-*@3.6.0`.
*   **Proposed Changes**:
    *   Preserve `--out` and `--dev` (`--define:__WEBUI_DEV__=$devMode`), and remove `../webui/target/release/webui` lookup and `_localWebUIAliases()`.
    *   Verify `example/web/node_modules` exists *before* deleting `existingOut` (printing `cd example/web && npm install` and exiting with code `1` if missing).
    *   Resolve `webui` in order: `WEBUI_CLI` environment variable (failing fast with exit code `1` if set to a missing path), `example/web/node_modules/.bin/webui` (`.cmd` on Windows), then `webui` on `PATH`.
    *   Run `tsc --noEmit -p example/web/tsconfig.json` via `example/web/node_modules/.bin/tsc` (or `PATH`) and bundle `example/web/index.ts`, `example/web/islands.ts`, `example/web/streaming.ts`, and `example/web/transitions.css` into `<outDir>/public` via `esbuild --bundle --splitting --format=esm --target=es2022 --tsconfig=example/web/tsconfig.json` (replacing `--tsconfig-raw`), passing `runInShell: Platform.isWindows` whenever spawning `.cmd` wrappers on Windows.

#### 17. `test/support/fake_renderer.dart` ([Modify])

*   **Type / Scope**: Unit-Test Renderer and Streaming Session Double
*   **Rationale**: Simulates WebUI `v3.6.0`'s `ContinuationVm` rules (`deferrable`, `resumeCurrent`, `deferredCount`, `_retainedState` overlays, `at_body_end` gating, and `<template for="wb{id}">` deferred output) deterministically without native FFI while removing dead `streamBytes` test-double code.
*   **Proposed Changes**:
    *   Replace the dead 162-line `FakeWebUIRenderer.streamBytes` body and `throwOnStreamBytesInit` with an `UnsupportedError` stub matching `openStream` (updating `openStream`'s stale `'Tier 2'` message to instruct tests to wire `createWebUIDeliveryForTesting(renderer, sessionOpener: renderer.sessionOpener)`).
    *   Extend `FakeStreamingSession` with:
        *   `int get deferredCount`, `resumeCurrent(int boundaryInstanceId, {BoundaryMode mode = BoundaryMode.finalMode})`, `resumeCurrentCalls` recording, and `throwOnResumeCurrentByInstanceId` fault injection.
        *   `_retainedState` tracking initialized by `start(initialState)` and updated via top-level key overlay on `resume(id, state)` (`update(id, state)` never mutates `_retainedState`).
        *   Out-of-order parking when `advance()` is called on a pending boundary with `deferrable == true` (throwing `WebUIException` with `boundary-not-deferrable` when `deferrable == false`).
        *   `at_body_end` pause (`boundary: null, done: false`) when `deferredCount > 0` (versus immediate `done: true` with terminal `[seq, 4, 0, {}]` when `deferredCount == 0`), throwing `WebUIException` with `deferred_boundary_requires_body_end_error` if a parked boundary is resumed before `at_body_end` or if `advance()` is called at `at_body_end` while `deferredCount > 0`.
        *   `<template for="wb$id">...</template>\n` emission with `done: false` on deferred `resume` / `resumeCurrent`, and terminal `done: true` on `advance()` at `at_body_end` once `deferredCount == 0`.

#### 18. `test/streaming_test.dart` ([Modify])

*   **Type / Scope**: Progressive Streaming Unit Test Suite
*   **Rationale**: Verifies every `BoundaryResolution` variant, `v3.6.0` two-phase session transition, demand-pacing invariant, cap downgrade, backpressure signal, and pre-commit fallback vs. post-commit fail-closed truncation branch.
*   **Proposed Changes**: Construct fake-backed `WebUIDelivery` instances via `createWebUIDeliveryForTesting(renderer, sessionOpener: renderer.sessionOpener)` and replace `streamSession` tests with `delivery.streamHtml` unit tests covering:
    *   Zero pre-`onListen` session allocation, `HEAD`, `405`, `404` `basePath` mismatch, partial-`Accept` empty `200 OK` `text/html` short-circuits, and zero-boundary templates (`step.done == true` on `session.start`).
    *   `BoundaryResolution.inline` and `BoundaryResolution.inlineCurrent` sequential commits (verifying all-inline templates exit without a redundant Phase 2 `session.advance()`).
    *   `BoundaryResolution.defer` and `BoundaryResolution.deferCurrent` (with and without `ready`) out-of-order completion at `body_end` emitting `<template for="wb{id}">` in completion order rather than declaration order.
    *   Automatic inline fallback when `defer`, `deferCurrent`, or `updatable` (default `defer == true`) is returned for `boundary.deferrable == false`.
    *   Single-budget pre-commit `resolveTimeout` and `onBoundaryFallback` across synchronous/async `onBoundary` throws, `onBoundary` timeouts, and parked eager-`Future` early rejections/timeouts while Phase 1 is still awaiting a later inline boundary (verifying zero unhandled `Zone` errors, fallback recovery at `body_end` when `onBoundaryFallback` is set, and immediate fail-closed abort canceling pending timers when `onBoundaryFallback` is omitted).
    *   Inline `updatable(..., defer: false)` draining `updates` before `advance()`, versus concurrent `updatable` / `updatableCurrent` (default `defer: true`) streams interleaving `session.update` chunks at `body_end` before the final terminal `advance()`, including microtask-speed `Stream.fromIterable` demand pacing without premature `FinalAdvance`.
    *   Commit-time 129th updatable boundary auto-downgrade to `BoundaryMode.finalMode` (`WebUIUpdatableCapDowngradedDiagnostic`) across mixed inline and deferred boundaries, verifying pre-commit fallback slots do not consume permits and the 129th cold `updates` stream is never subscribed.
    *   `onPause` / `onResume` / `maxPauseDuration` write-stall eviction (`WebUIWriteStallTimeoutDiagnostic`) and `onCancel` client disconnect (`WebUIClientDisconnectedDiagnostic`) propagating `.pause()`, `.resume()`, and `.cancel()` to active inline and deferred `updates` `StreamSubscription`s.
    *   Post-commit `updates` stream error and native `session.*` exceptions triggering fail-closed truncation (`WebUIFatalTruncationDiagnostic`, zero terminal record emitted).

#### 19. `test/concurrency_test.dart` ([Modify])

*   **Type / Scope**: Stream Concurrency Limiter Unit Tests
*   **Rationale**: Routes fake-backed `WebUIStreamLimiter` tests through `createWebUIDeliveryForTesting` and aligns `delivery.streamHtml` callsites with `BoundaryResolution`.
*   **Proposed Changes**: Construct `WebUIDelivery` via `createWebUIDeliveryForTesting(renderer, sessionOpener: renderer.sessionOpener)`, wrap `onBoundary` returns in `BoundaryResolution.inline(...)`, and add a test with `BoundaryDescriptor(..., deferrable: true)` fixtures verifying limiter permit hold/release across deferred out-of-order + concurrent `updatable` (`defer: true`) streams.

#### 20. `test/delivery_test.dart` ([Modify])

*   **Type / Scope**: Public Re-Export & Buffered Delivery Unit Tests
*   **Rationale**: Verifies the `v3.6.0` SDK version constant and updated `package:webui_shelf/webui_shelf.dart` export boundary.
*   **Proposed Changes**: Assert `webuiSdkVersion == '3.6.0'`, verify `BoundaryDescriptor.deferrable` is available from `package:webui_shelf/webui_shelf.dart`, and verify `BoundaryResolution` and its six final subtypes (`InlineBoundaryResolution`, `InlineCurrentBoundaryResolution`, `DeferBoundaryResolution`, `DeferCurrentBoundaryResolution`, `UpdatableBoundaryResolution`, `UpdatableCurrentBoundaryResolution`) can be constructed, inspected via public fields, and exhaustively matched in a `switch` expression importing only `package:webui_shelf/webui_shelf.dart`.

#### 21. `test/static_handler_test.dart` ([Modify])

*   **Type / Scope**: Static Handler Security & Cache Policy Unit/IO Tests
*   **Rationale**: Exercises `100%` branch coverage on the new `v3.6.0` static artifact denylist predicates while guarding `<lazy-*>` component bundles against false-positive `404`s.
*   **Proposed Changes**: Add `404` assertions (including uppercase and percent-encoded URLs) for `/lazy.index.webui.js`, `/lazy.admin-shell.webui.js`, `/protocol.ssr.mjs`, `/index.ssr.mjs`, `/protocol.ssr.d.mts`, and `/types.d.cts`; add `200 OK` assertions for `/lazy-card.webui.js` (`Cache-Control: no-cache`) and `/components/lazy-card.0123456789abcdef.webui.js` (`Cache-Control: public, max-age=31536000, immutable`).

#### 22. `test/asset_policy_test.dart` ([Modify])

*   **Type / Scope**: Pure-Dart Asset Classifier Unit Tests
*   **Rationale**: Locks in immutable cache classification for `v3.6.0` deduplicated `shared.<16-lower-hex>.json` packs.
*   **Proposed Changes**: Add assertions verifying `isImmutableWebUIAsset('/_webui/packs/shared.0123456789abcdef.json') == true` and non-16-hex `shared` pack filenames return `false`.

#### 23. `test/ffi_e2e_and_aot_test.dart` ([Modify])

*   **Type / Scope**: Real `libwebui_ffi` `shelf_io` E2E and `@Tags(['aot'])` Standalone Binary Integration Tests
*   **Rationale**: Removes `../webui` coupling, preserves Node-free `WEBUI_SHELF_TEST_PROTOCOL` execution, avoids duplicate `webui build` runs when `node_modules` is present, and verifies real `libwebui_ffi` out-of-order DPU streaming and standalone `dart build cli` bundling against `v3.6.0`.
*   **Proposed Changes**:
    *   Remove `../webui/target/release/webui` lookup from `_locateWebUICliExecutable()`, resolving `WEBUI_CLI`, `example/web/node_modules/.bin/webui` (`.cmd` on Windows with `runInShell: Platform.isWindows`), then `PATH`.
    *   In `setUpAll`, keep `WEBUI_SHELF_TEST_PROTOCOL` offline support when `example/web/node_modules` is absent; when `example/web/node_modules` exists (and `WEBUI_SHELF_TEST_PROTOCOL` is unset), execute `tool/build_example.dart --out <tempDir>` once in `setUpAll` and reuse `<tempDir>/protocol.bin` and `<tempDir>/public/` across the E2E suite (asserting `public/index.js`, `public/streaming.js`, and split chunks exist, and skipping only that bundle-output assertion when `node_modules` is absent).
    *   Update `/stream` and `/stream/live` E2E assertions and add a `GET /stream/defer` E2E test (`streamStepDelay = Duration.zero`) verifying flushed `<fallback>` markup, deterministic out-of-order `<template for="wb...">` patches (`live-cpu` / `live-mem` appearing before `slow-report`), `inlineCurrent` rendering, concurrent live update records (`[...,2,...]`), and the terminal `[...,4,0,{}]` record.
    *   Update the `@Tags(['aot'])` temporary-consumer server template (`bin/server.dart`) to return `BoundaryResolution.inline(...)` from `delivery.streamHtml`.

#### 24. `skills/webui-shelf-streaming/SKILL.md` ([Modify])

*   **Type / Scope**: Bundled Agent Skill — Progressive Streaming & Load Shedding
*   **Rationale**: Replaces the removed `streamHtml` / `streamSession` two-tier guide with `delivery.streamHtml` + `BoundaryResolution`, documents `v3.6.0` DPU `<boundary>` / `<fallback>` authoring rules, and fixes five pre-existing factual bugs.
*   **Proposed Changes**:
    *   Update the YAML frontmatter `description` to remove `streamSession` / two-tier phrasing and describe `delivery.streamHtml` + `BoundaryResolution`.
    *   Rewrite streaming guidance around `delivery.streamHtml` and `sealed class BoundaryResolution` (`inline`, `inlineCurrent`, `defer` requiring `Future<RenderState>`, `deferCurrent`, and `updatable` / `updatableCurrent` defaulting to `defer: true`), explaining `boundary.deferrable` (entry-document vs. component/ShadowRoot scope) and disjoint top-level retained-state keys.
    *   Update browser coordinator setup to `@microsoft/webui-framework/streaming-runtime.js` (`startStreaming({ spans, styles, staticHosts })`, noting its internal `streaming-dpu-fallback.js` split chunk under `esbuild --splitting`) versus standalone `@microsoft/webui-framework/dpu-fallback.js` for pure-HTML pages without `startStreaming`.
    *   Fix all five pre-existing errors: state that partial-`Accept` probes to `streamHtml` short-circuit to empty `200 OK` `text/html` (not `406 Not Acceptable`); state that `WebUIStreamLimiter`'s `retryAfterSeconds` defaults to `null` (omitting `Retry-After` unless configured); remove `WebUIStreamCompleted()` from the `WebUIStreamDiagnostic` `switch` example; remove the broken `assert(boundary.instanceId >= 128)` on `WebUIUpdatableCapDowngradedDiagnostic`; and fix `onBoundaryFallback` to take 3 arguments `(boundary, error, stackTrace)`.

#### 25. `skills/webui-shelf-ui-authoring/SKILL.md` ([Modify])

*   **Type / Scope**: Bundled Agent Skill — WebUI `v3.6.0` Frontend Authoring
*   **Rationale**: Aligns always-loaded frontend authoring rules with `@microsoft/webui-framework@3.6.0` runtime/build changes without bloating skill context with general framework helpers already covered by `webui reference`.
*   **Proposed Changes**:
    *   Update `Step 0` (`webui reference --path`) to include `npx --prefix web webui reference --path` when `@microsoft/webui` is installed locally in `web/package.json` rather than globally on `PATH`.
    *   Replace parameterless `startRuntime()` and `@microsoft/webui-framework/streaming.js` examples with opt-in `startRuntime({ styles, staticHosts })` and `startStreaming({ spans, styles, staticHosts })` (explaining when each capability module is required).
    *   Document `<boundary defer>` and `<fallback>` entry-document scope rules (`boundary-not-deferrable` inside component templates/ShadowRoots), `<for key="{{item.id}}">` and `Object.is` immutable row replacement, and a 1-line note on line 59 clarifying that `<template w-inline>` provides compile-time static `<slot>` projection in Light DOM without Shadow DOM.

#### 26. `skills/webui-shelf-ui-authoring/references/authoring-cheatsheet.md` ([Modify])

*   **Type / Scope**: Bundled Agent Skill Reference Cheatsheet
*   **Rationale**: Fixes `<for>` array update guidance broken by `v3.6.0` `Object.is(prevItem, nextItem)` row skipping and aligns build-output and streaming route patterns with `3.6.0`.
*   **Proposed Changes**:
    *   Replace the in-place item mutation + shallow array copy instruction with immutable row replacement (`this.items = this.items.map(it => it.id === id ? { ...it, done: true } : it)`) and `<for key="{{item.id}}">`.
    *   Update line 32 to note owner-split `lazy.<owner>.webui.js` bundler sidecars and deduplicated `_webui/packs/shared.<16-lower-hex>.json` packs, update line 56 to contrast component-scoped `<route path="/stream" component="stream-page" exact />` (`deferrable == false`) with entry-document `<if condition="deferStream">` (`deferrable == true`, `<boundary>` + `<fallback>`), add a 1-line `<template w-inline>` example, and update `startRuntime` / `startStreaming` `3.6.0` import snippets.

#### 27. `skills/webui-shelf-setup/SKILL.md` ([Modify])

*   **Type / Scope**: Bundled Agent Skill — Project & SDK Setup
*   **Rationale**: Updates project scaffolding, re-export overview, native SDK archive version, and frontend `web/package.json` build steps for WebUI `v3.6.0`.
*   **Proposed Changes**: Replace `BoundaryResolver` on line 25 with `BoundaryResolution` / `WebUIBoundaryHandler`, update `.webui/sdk` download/extraction examples to `webui-sdk-3.6.0-<os>-<arch>.tar.gz` (`ref: v3.6.0` for `microsoft_webui`), add `web/package.json` (`@microsoft/webui*@3.6.0`), `npm install`, `tsc --noEmit`, and `esbuild --splitting` to the project tree and build workflow, and update streaming overview bullets to single-entrypoint `delivery.streamHtml` + `BoundaryResolution`.

#### 28. `skills/webui-shelf-routing-and-csp/SKILL.md` ([Modify])

*   **Type / Scope**: Bundled Agent Skill — Routing, Static Assets & CSP3
*   **Rationale**: Aligns static denylist, immutable asset, CSP3, and streaming route exclusion guidance with WebUI `v3.6.0`.
*   **Proposed Changes**: Add `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` to the blocked-artifact reference, note `_webui/packs/shared.<16-lower-hex>.json` immutable caching, document `esbuild --splitting` same-origin `streaming-dpu-fallback` compatibility with `webuiCspMiddleware`, and add a `delivery.streamHtml` (`BoundaryResolution`) routing row plus client-router `excludePaths` guidance for streaming paths.

#### 29. `README.md` ([Modify])

*   **Type / Scope**: Package Root Documentation
*   **Rationale**: Updates re-export tables, `.webui/sdk` `3.6.0` setup instructions, browser runtime wiring, static-handler denylist docs, and streaming examples without altering the downstream `webui_shelf` `ref: main` Git snippet.
*   **Proposed Changes**: Keep `ref: main` on the downstream consumer `webui_shelf` `git:` dependency snippet while updating `.webui/sdk` archive instructions to `webui-sdk-3.6.0-<os>-<arch>.tar.gz`; replace `streamSession` and `BoundaryResolver` in `Library Split & Re-Exports` and the Bundled Skills table with `BoundaryResolution` and `WebUIBoundaryHandler`; replace two-tier streaming examples with unified `delivery.streamHtml` + `BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `updatable`); add a concise `v3.6.0` browser entrypoint subsection (`startRuntime` / `startStreaming`); and list `lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, and `*.d.cts` under `createWebUIStaticHandler`.

#### 30. `example/README.md` ([Modify])

*   **Type / Scope**: Example Application Documentation
*   **Rationale**: Replaces `../webui` build instructions and `streamSession` descriptions with standalone `npm install` + `tool/build_example.dart` and the new `/stream/defer` DPU route.
*   **Proposed Changes**: Document `cd example/web && npm install`, `dart --packages=tool/empty_package_config.json tool/build_example.dart`, `dart run example/main.dart`, and `curl -N` verification for `/stream`, `/stream/live`, and `/stream/defer`.

#### 31. `CHANGELOG.md` ([Modify])

*   **Type / Scope**: Package Release Notes
*   **Rationale**: Reflects the finalized `0.1.0` public API aligned with Microsoft WebUI `v3.6.0`.
*   **Proposed Changes**: Update the `0.1.0` entry to document WebUI `v3.6.0` alignment, unified `WebUIDelivery.streamHtml` + `BoundaryResolution` (`inline`, `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`), and `v3.6.0` static artifact blocking (`lazy.*.webui.js`, `*.ssr.mjs`, `*.d.mts`, `*.d.cts`), removing `streamSession` / `WebUIShelfStreamController` mentions.

#### 32. `docs/designs/webui_shelf.md` ([Modify])

*   **Type / Scope**: Baseline Package Design Document
*   **Rationale**: Prevents readers of the baseline `0.1.0` design doc from treating superseded `3.5.1` two-tier `streamSession` and manual `.d.ts` stub sections as current.
*   **Proposed Changes**: Add a header note linking to [webui_3_6_0_upgrade.md](./webui_3_6_0_upgrade.md) and update the streaming, static-denylist, dependency-pin, and `example/web` sections to note their supersession by `v3.6.0` and unified `BoundaryResolution`.

#### 33. `example/web/package-lock.json` ([Create])

*   **Type / Scope**: Committed Frontend npm Lockfile
*   **Rationale**: Locks transitive `esbuild`, `typescript`, and `@microsoft/webui*` dependency trees for reproducible `npm ci` / `npm install` builds in `example/web`.
*   **Proposed Changes**: Generate and commit `example/web/package-lock.json` from `npm install` in `example/web/`.

#### 34. `example/web/app-shell/app-shell.html` ([Modify])

*   **Type / Scope**: Example Application Navigation Shell Template
*   **Rationale**: Makes `/stream/defer` discoverable from the global navigation bar across every example page.
*   **Proposed Changes**: Add an `<a href="/stream/defer">` navigation link alongside `/`, `/users/ada`, and `/stream`.

#### 35. `example/web/stream-page/stream-page.html` ([Modify])

*   **Type / Scope**: Component-Scoped Streaming Page Template
*   **Rationale**: Cross-links the component-scoped streaming demo (`/stream`, `/stream/live`) to the entry-document out-of-order DPU streaming demo (`/stream/defer`).
*   **Proposed Changes**: Add an `<a href="/stream/defer">` action link pointing users to the out-of-order `<boundary>` + `<fallback>` route.

#### 36. `example/web/transitions.css` ([Modify])

*   **Type / Scope**: Global Stylesheet Linked in `example/web/index.html`
*   **Rationale**: Provides layout and `<fallback>` skeleton styles for the entry-document `<if condition="deferStream">` (`/stream/defer`) markup under CSP3 without inline `<style>` tags.
*   **Proposed Changes**: Add shared CSS custom properties and card/skeleton layout classes used by `/stream/defer` in `example/web/index.html`.

### Verification Plan

*   **Native SDK & Pub Resolution**:
    *   Download `https://github.com/microsoft/webui/releases/download/v3.6.0/webui-sdk-3.6.0-<os>-<arch>.tar.gz` and `.sha256`, verify the digest, extract into `.webui/sdk/` (`tar -xzmf webui-sdk-3.6.0-<os>-<arch>.tar.gz -C .webui/sdk`, verifying `.webui/sdk/sdk.json` reports `"version": "3.6.0"`), update `pubspec.yaml` to `ref: v3.6.0`, and run `dart pub get`.
*   **Frontend Compilation & Bundling (`v3.6.0`)**:
    *   Run `npm install` inside `example/web/` (committing `example/web/package-lock.json`).
    *   Run `dart --packages=tool/empty_package_config.json tool/build_example.dart` (verifying `webui build`, `tsc --noEmit -p example/web/tsconfig.json`, and `esbuild --splitting` exit `0` with no `../webui` directory needed).
*   **Static Analysis, Formatting & Bundled Skills Lint**:
    *   `dart format --output=none --set-exit-if-changed .`
    *   `dart analyze --fatal-infos`
    *   `dart test test/skills_lint_test.dart`
*   **Unit & `shelf_io` E2E Integration Tests**:
    *   `dart test` (executing the full unit test suite and real-FFI `test/ffi_e2e_and_aot_test.dart`, and verifying Node-free fallback via `WEBUI_SHELF_TEST_PROTOCOL`).
*   **Test Coverage Requirement**:
    *   Collect line and branch coverage via `dart test --branch-coverage --coverage=coverage`, `dart run coverage:format_coverage --lcov --in=coverage --out=coverage/lcov.info --report-on=lib`, and `dart run coverage:format_coverage --pretty-print --pretty-print-branch --in=coverage --report-on=lib`, verifying `>= 90%` overall line coverage across `lib/` and `100%` branch coverage across all six security/input validators (`validateWebUICspNonce`, `validateInventoryHex`, `parseAndValidateTemplateTags`, `acceptsWebUIPartial`, `isImmutableWebUIAsset`, `isAllowedWebUIStaticSegments`).
*   **Standalone Native AOT Consumer Binary Verification**:
    *   `dart test --run-skipped -t aot` (verifying `dart build cli` bundles `libwebui_ffi` `3.6.0` and serves SSR HTML, partial JSON, `BoundaryResolution` streaming, and `404`-guarded static assets from a standalone compiled executable).

--------------------------------------------------------------------------------

<!-- Provenance: Indicates initial structural drafting via EGM. -->

*Drafted with EGM*
