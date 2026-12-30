---
name: webui-shelf-streaming
description: >-
  Use when implementing progressive <boundary> HTML streaming, Light-DOM and
  routed <outlet /> out-of-order Declarative Partial Updates (<fallback> and
  <template for="wb...">), live Stream<RenderState> updates, stream concurrency
  limiting, or streaming diagnostics with package:webui_shelf
  (delivery.streamHtml, BoundaryResolution, WebUIStreamLimiter, and
  @microsoft/webui-framework/streaming-runtime.js) on WebUI v3.7.0.
---

# Progressive `<boundary>` HTML Streaming with `package:webui_shelf`

## Unified `delivery.streamHtml` & `BoundaryResolution`

`WebUIDelivery.streamHtml` drives all WebUI `v3.7.0` progressive streaming modes from one declarative `onBoundary` callback (`FutureOr<BoundaryResolution> Function(BoundaryDescriptor boundary)`):

| Variant | Commit Method & Mode | When to Use |
| --- | --- | --- |
| `BoundaryResolution.inline(state)` | `session.resume` (`finalMode`) at HTML cursor | Fast/cached data or Shadow-DOM boundaries with zero `<template for>` or placeholder overhead |
| `BoundaryResolution.inlineCurrent()` | `session.resumeCurrent` (`finalMode`) at HTML cursor | Inline boundary whose bindings are already present in `initialState` or an earlier `resume` (zero JSON re-serialization) |
| `BoundaryResolution.defer(futureState)` | `session.advance()` placeholder -> `session.resume` (`finalMode`) `<template for="wb{id}">` at `body_end` | Slow async backend queries on Light-DOM boundaries (`boundary.deferrable == true` — entry documents, Light-DOM components, and routed `<outlet />` descendants), resolved in completion order; requires a `Future<RenderState>` |
| `BoundaryResolution.deferCurrent([ready])` | `session.advance()` placeholder -> `session.resumeCurrent` (`finalMode`) at `body_end` after optional `ready` | Deferred Light-DOM boundary rendering against retained session state once a prerequisite `ready` future completes |
| `BoundaryResolution.updatable(initialState, updates: ..., defer: true)` | `session.resume` (`updatable`, cap `128`) + demand-paced `session.update` patches | Live reactive feeds (`Stream<RenderState>`). Defaults to `defer: true` so the full shell flushes immediately and sibling feeds multiplex concurrently at `body_end` (pass `defer: false` for explicit inline cursor draining) |
| `BoundaryResolution.updatableCurrent(updates: ..., ready: ..., defer: true)` | `session.resumeCurrent` (`updatable`, cap `128`) + demand-paced `session.update` patches | Same as `updatable`, committing initial HTML against retained session state |

- All six concrete `final class` subtypes (`InlineBoundaryResolution`, `InlineCurrentBoundaryResolution`, `DeferBoundaryResolution`, `DeferCurrentBoundaryResolution`, `UpdatableBoundaryResolution`, `UpdatableCurrentBoundaryResolution`) are exported from `package:webui_shelf/webui_shelf.dart` so application tests can inspect `WebUIBoundaryHandler` functions directly without opening an HTTP server.
- **Preflight & transport guarantees:** `delivery.streamHtml` allocates zero native resources before `onListen`, sets `shelf.io.buffer_output: false`, `X-Accel-Buffering: no`, `Cache-Control: no-store`, and `Vary: Accept`, short-circuits `HEAD` (`200 OK` without `Content-Length` or FFI work), and short-circuits accidental client-router partial probes (`Accept: application/json`) to an empty `200 OK` `text/html; charset=utf-8` response (`Content-Length: 0`, `Cache-Control: no-store`, `Vary: Accept`).
- **Automatic `!boundary.deferrable` downgrade:** `<boundary>` occurrences directly or transitively inside ShadowRoots have `boundary.deferrable == false`. Returning `defer`, `deferCurrent`, or `updatable` (`defer: true`) for a ShadowRoot boundary automatically downgrades to inline resolution at the HTML cursor instead of throwing `boundary-not-deferrable`.

## Four Mandatory WebUI `v3.7.0` Streaming Invariants

1. **Match `<boundary>` placement to `boundary.deferrable` (Light DOM vs. Shadow DOM):**
   - **Out-of-order DPU deferral (`<fallback>` and `defer`)** is supported across all Document TreeScope (Light DOM) HTML parents outside ShadowRoots — entry `<body>` / `<if>`, Light-DOM `<template>` component templates, and child routes mounted inside a Light-DOM `<outlet />` layout shell (`<route path="/" component="app-shell">`). Enclosing Light-DOM layout shells hydrate immediately on Chunk 1 while inner deferred boundaries resolve out of order before `</body>` (pass `spans: streamingSpans` to `startStreaming` whenever `<boundary>` lives inside a component or `<outlet />` child route).
   - **ShadowRoot-enclosed `<boundary>` slots** (`boundary.deferrable == false`) reject `<fallback>` and `defer` at compile time (`boundary-not-deferrable`), and remain valid for in-order inline streaming (Shadow DOM components *inside* a Light-DOM deferrable `<boundary>` are fully supported).
   - Never place `<boundary>` inside a `<for>` body (`boundary-in-repeat`); wrap the entire `<for>` inside one `<boundary>` instead. Add `key="{{slotKey}}"` when a boundary-bearing component is reached from multiple static callsites in one entry traversal.
2. **Use disjoint top-level retained-state keys across out-of-order boundaries:**
   - In WebUI `v3.7.0`, `libwebui_ffi` scopes streaming continuation state projection strictly to the matched `<route>` chain (up to `4,096` frozen top-level keys per matched route). `session.start(initialState)` freezes initial retained state, and every `session.resume(id, state)` overlays its supplied top-level keys onto retained state (preserving omitted top-level keys), while `session.update(id, patch)` renders independently without mutating retained state.
   - Give concurrent deferred boundaries and `*Current` boundaries disjoint top-level keys (`fastCache`, `slowReport`, `shellSummary`) rather than sharing generic keys.
3. **Coordinate `WebUIRouter` (`excludePaths` + `aotRoutes`) and `<head>` `startStreaming`:**
   - Gate `<script type="module" async src="/streaming.js" nonce="{{cspNonce}}">` in `<head>` behind `<if condition="streaming">` so buffered SPA pages download `0 B` of streaming coordinator JS.
   - In WebUI `v3.7.0`, `WebUIRouter` (`web/index.ts`, configured with `aotRoutes: loadRouteAotClient`) works seamlessly on routed Light-DOM streamed pages: it lazily adopts `window.__webui.chain` from the first streaming checkpoint, falls back to a clean full-document navigation if a link is clicked while `webui:streaming:terminal` is still pending (cancelling the open HTTP stream), and performs normal partial JSON + AOT route-client soft navigation back to buffered routes (`/`, `/users/42`) once streaming finishes while keeping `<app-shell>` mounted.
   - Always list your streaming route prefixes in `excludePaths: ['/stream']` on `router.start(...)` so links *into* streaming URLs perform direct browser document navigations without an extra partial JSON probe. If `WebUICspConfig.trustedTypesPolicyName` overrides default `'webui'`, pass matching `trustedTypes: trustedTypesPolicy('<name>')` to both `startStreaming(...)` and `startRuntime(...)`.
4. **Configure `startStreaming(options?)` in `<head>` with `<script type="module" async>`:**
   - Author `web/streaming.ts` using `@microsoft/webui-framework/streaming-runtime.js`, bundle it with `esbuild --splitting` alongside `web/index.ts`, and load it in `<head>` with `async` on streamed pages:
     ```html
     <if condition="streaming">
       <script type="module" async src="/streaming.js" nonce="{{cspNonce}}"></script>
     </if>
     ```
   - Opt in only to the capabilities your streamed templates use:
     ```ts
     import { startStreaming } from '@microsoft/webui-framework/streaming-runtime.js';
     import { streamingSpans } from '@microsoft/webui-framework/streaming/spans.js';
     import { streamingStaticHosts } from '@microsoft/webui-framework/streaming/static-hosts.js';
     import { streamingStyles } from '@microsoft/webui-framework/streaming/styles.js';

     startStreaming({
       spans: streamingSpans, // Required when <boundary> lives inside component templates or <outlet /> routes
       styles: streamingStyles, // Required for --css style builds / *.style.css overrides
       staticHosts: streamingStaticHosts(() =>
         Promise.all([
           import('@microsoft/webui-framework/styles/style.js'),
           import('@microsoft/webui-framework/static-hosts.js'),
         ]).then(([{ inlineStyles }, { staticHosts }]) => {
           // Install the build's CSS engine before defining styled Shadow DOM static hosts
           inlineStyles();
           staticHosts();
         }),
       ),
     });
     ```
   - Under `esbuild --splitting`, `startStreaming`'s lazy dynamic `import('./streaming-dpu-fallback.js')` for non-Chromium browsers emits a same-origin chunk in `dist/public/` covered by `webuiCspMiddleware`'s `script-src 'self' 'nonce-<N>'` policy (0 B fallback downloaded on Chrome/Edge 150+). Scriptless pure-HTML out-of-order pages that do not load `startStreaming` can conditionally import `@microsoft/webui-framework/dpu-fallback.js` directly when `!('htmlFor' in HTMLTemplateElement.prototype)`.

## Concurrency Limiting, Timeouts & Post-Header Diagnostics

- **Isolate-local load shedding (`WebUIStreamLimiter`):** Create one `WebUIStreamLimiter(maxConcurrentStreams: 64)` per isolate (`retryAfterSeconds` defaults to `null`, omitting `Retry-After` unless explicitly configured) and wrap streaming handlers with `limiter.middleware`. Excess concurrent streams fail fast before FFI with `503 Service Unavailable`, exposing `limiter.activeStreams`, `limiter.peakActiveStreams`, and `limiter.rejected503Count`.
- **Pre-commit fallback vs. post-commit fail-closed truncation:** One per-boundary `resolveTimeout` budget spans `onBoundary(boundary)` through initial `state` / `ready` resolution. Pre-commit throws or timeouts invoke `onBoundaryFallback(boundary, error, stackTrace)` (3 arguments), committing fallback state in `BoundaryMode.finalMode`, skipping `updates`, and emitting `WebUIBoundaryFallbackDiagnostic`. Unhandled pre-commit errors, post-commit `updates` errors, or native `session.*` errors fail closed without emitting WebUI's `[seq, 4, 0, {}]` terminal record and report `WebUIFatalTruncationDiagnostic`.
- **128-updatable cap & cold `updates` streams:** Pass cold single-subscription `Stream<RenderState>` generators (`async*`) to `BoundaryResolution.updatable` / `updatableCurrent`. The 128-updatable-boundary protocol cap is counted at commit time; the 129th updatable commit auto-downgrades to `BoundaryMode.finalMode`, emits `WebUIUpdatableCapDowngradedDiagnostic`, and leaves its cold `updates` stream unsubscribed.

## Example: Routed Light-DOM Out-of-Order DPU + Concurrent Updatable Streaming

```dart
import 'dart:async';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:webui_shelf/webui_shelf.dart';

void registerStreamingRoutes({
  required Router router,
  required WebUIRenderer renderer,
}) {
  final limiter = WebUIStreamLimiter(
    maxConcurrentStreams: 64,
    retryAfterSeconds: 5,
  );

  final delivery = WebUIDelivery(
    renderer,
    onStreamDiagnostic: (WebUIStreamDiagnostic event) {
      switch (event) {
        case WebUIBoundaryFallbackDiagnostic(
          :final boundary,
          :final error,
          :final stackTrace,
        ):
          // Pre-commit onBoundary or initial state/ready failed and recovered.
          assert(boundary.name.isNotEmpty && stackTrace.toString().isNotEmpty);
          assert(error.toString().isNotEmpty);
        case WebUIUpdatableCapDowngradedDiagnostic(:final boundary, :final cap):
          // 129th committed updatable boundary downgraded to finalMode.
          assert(boundary.name.isNotEmpty && cap == 128);
        case WebUIWriteStallTimeoutDiagnostic(:final maxPauseDuration):
          assert(maxPauseDuration > Duration.zero);
        case WebUIClientDisconnectedDiagnostic():
          break;
        case WebUIFatalTruncationDiagnostic(:final error):
          assert(error.toString().isNotEmpty);
      }
    },
  );

  Stream<RenderState> cpuTelemetry() async* {
    for (final pct in const <int>[24, 19]) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      yield RenderState.fromMap(<String, Object?>{'reading': 'CPU: $pct%'});
    }
  }

  final deferStreamHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler(
        (Request request) => delivery.streamHtml(
          request,
          initialState: RenderState.fromMap(<String, Object?>{
            'cspNonce': webuiCspNonceOf(request) ?? '',
            'streaming': true,
            'title': 'Live Operations',
            'pageTitle': 'Routed Out-of-Order DPU Stream',
            'shellSummary': 'Edge POPs Healthy',
          }),
          resolveTimeout: const Duration(seconds: 3),
          // Synchronous handler passes unawaited Futures directly so shell
          // flushing is never stalled before BoundaryResolution.defer/updatable.
          onBoundary: (BoundaryDescriptor boundary) => switch (boundary.name) {
            'fast-cache' => BoundaryResolution.inline(
              RenderState.fromMap(const <String, Object?>{
                'fastCache': 'Cached Header Metrics',
              }),
            ),
            'shell-summary' => const BoundaryResolution.inlineCurrent(),
            'slow-report' => BoundaryResolution.defer(loadSlowReport()),
            'live-cpu' => BoundaryResolution.updatable(
              RenderState.fromMap(const <String, Object?>{
                'reading': 'CPU: 31% (connected)',
              }),
              updates: cpuTelemetry(),
            ),
            _ => const BoundaryResolution.inline(RenderState.empty()),
          },
          onBoundaryFallback: (boundary, error, stackTrace) =>
              RenderState.fromMap(<String, Object?>{
                'slowReport': 'Temporarily unavailable (${boundary.name})',
              }),
        ),
      );

  router.all('/stream/defer', deferStreamHandler);
}

Future<RenderState> loadSlowReport() async {
  await Future<void>.delayed(const Duration(milliseconds: 250));
  return RenderState.fromMap(const <String, Object?>{
    'slowReport': 'Quarterly Rollup Ready',
  });
}
```
