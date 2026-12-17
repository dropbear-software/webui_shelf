---
name: webui-shelf-streaming
description: >-
  Use when implementing progressive <boundary> HTML streaming, out-of-order
  Declarative Partial Updates (<fallback> and <template for="wb...">), live
  Stream<RenderState> updates, stream concurrency limiting, or streaming
  diagnostics with package:webui_shelf (delivery.streamHtml, BoundaryResolution,
  WebUIStreamLimiter, and @microsoft/webui-framework/streaming-runtime.js).
---

# Progressive `<boundary>` HTML Streaming with `package:webui_shelf`

## Unified `delivery.streamHtml` & `BoundaryResolution`

`WebUIDelivery.streamHtml` drives all WebUI `v3.6.0` progressive streaming modes from one declarative `onBoundary` callback (`FutureOr<BoundaryResolution> Function(BoundaryDescriptor boundary)`):

| Variant | Commit Method & Mode | When to Use |
| --- | --- | --- |
| `BoundaryResolution.inline(state)` | `session.resume` (`finalMode`) at HTML cursor | Fast/cached data or component-scoped boundaries with zero `<template for>` or placeholder overhead |
| `BoundaryResolution.inlineCurrent()` | `session.resumeCurrent` (`finalMode`) at HTML cursor | Inline boundary whose bindings are already present in `initialState` or an earlier `resume` (zero JSON re-serialization) |
| `BoundaryResolution.defer(futureState)` | `session.advance()` placeholder -> `session.resume` (`finalMode`) `<template for="wb{id}">` at `body_end` | Slow async backend queries on entry-document boundaries (`boundary.deferrable == true`), resolved in completion order; requires a `Future<RenderState>` |
| `BoundaryResolution.deferCurrent([ready])` | `session.advance()` placeholder -> `session.resumeCurrent` (`finalMode`) at `body_end` after optional `ready` | Deferred entry-document boundary rendering against retained session state once a prerequisite `ready` future completes |
| `BoundaryResolution.updatable(initialState, updates: ..., defer: true)` | `session.resume` (`updatable`, cap `128`) + demand-paced `session.update` patches | Live reactive feeds (`Stream<RenderState>`). Defaults to `defer: true` so the full shell flushes immediately and sibling feeds multiplex concurrently at `body_end` |
| `BoundaryResolution.updatableCurrent(updates: ..., ready: ..., defer: true)` | `session.resumeCurrent` (`updatable`, cap `128`) + demand-paced `session.update` patches | Same as `updatable`, committing initial HTML against retained session state |

- All six concrete `final class` subtypes (`InlineBoundaryResolution`, `InlineCurrentBoundaryResolution`, `DeferBoundaryResolution`, `DeferCurrentBoundaryResolution`, `UpdatableBoundaryResolution`, `UpdatableCurrentBoundaryResolution`) are exported from `package:webui_shelf/webui_shelf.dart` so application tests can inspect `WebUIBoundaryHandler` functions directly without opening an HTTP server.
- **Preflight & transport guarantees:** `delivery.streamHtml` allocates zero native resources before `onListen`, sets `shelf.io.buffer_output: false`, `X-Accel-Buffering: no`, `Cache-Control: no-store`, and `Vary: Accept`, short-circuits `HEAD` (`200 OK` without `Content-Length` or FFI work), and short-circuits accidental client-router partial probes (`Accept: application/json`) to an empty `200 OK` `text/html; charset=utf-8` response (`Content-Length: 0`, `Cache-Control: no-store`, `Vary: Accept`).
- **Automatic `!boundary.deferrable` downgrade:** `<boundary>` occurrences inside component templates or ShadowRoots have `boundary.deferrable == false`. Returning `defer`, `deferCurrent`, or `updatable` (`defer: true`) for a non-deferrable boundary automatically downgrades to inline resolution at the HTML cursor instead of throwing `boundary-not-deferrable`.

## Four Mandatory WebUI `v3.6.0` Streaming Invariants

1. **Match `<boundary>` placement to `boundary.deferrable`:**
   - **Out-of-order DPU deferral (`<fallback>` and `defer`)** is valid only in an entry-document HTML parent outside ShadowRoots and enclosing component spans (entry `<body>` or entry `<if>`). Authoring `<fallback>` or `defer` inside a component template or ShadowRoot fails `webui build` with `boundary-not-deferrable`.
   - **Component-scoped `<boundary>` routes** (without `<fallback>` or `defer`) must be top-level boundary-spanning `<route>` hosts (such as `<route path="/stream" component="stream-page" exact />` declared as a sibling of `<route path="/" component="app-shell">`, never nested inside a boundary-free `<outlet />` parent shell).
   - Never place `<boundary>` inside a `<for>` body (`boundary-in-repeat`); wrap the entire `<for>` inside one `<boundary>` instead. Add `key="{{slotKey}}"` when a boundary-bearing component appears at multiple static callsites.
2. **Use disjoint top-level retained-state keys across out-of-order boundaries:**
   - `session.start(initialState)` freezes initial retained state, and every `session.resume(id, state)` overlays its supplied top-level keys onto retained state (preserving omitted top-level keys), while `session.update(id, patch)` renders independently without mutating retained state.
   - Give concurrent deferred boundaries and `*Current` boundaries disjoint top-level keys (`fastCache`, `slowReport`, `shellSummary`) rather than sharing generic keys. For live `session.update` patches on entry-document boundaries, bind reactive `@observable` properties on a hydrated `WebUIElement` inside the boundary.
3. **Separate `WebUIRouter` and progressive HTML streaming browser entries:**
   - `WebUIRouter` bootstraps its active route tree from buffered `#webui-data.chain` (`delivery.render`), which `delivery.streamHtml` does not emit. Never load `WebUIRouter` onto streamed HTML pages or `startStreaming` onto buffered SPA pages.
   - Gate `<script>` tags in `web/index.html` (for example with `<if condition="streaming">` / `<if condition="!streaming">`): buffered SPA pages load `web/index.ts` (`startRuntime` + `WebUIRouter` with prefix-matched `excludePaths: ['/stream']` so links *to* streaming URLs perform direct document navigations without an extra partial probe), while streamed pages load `<head>` `web/streaming.ts` + end-of-`<body>` `web/islands.ts` (`startRuntime` + interactive islands without `WebUIRouter`, so outbound links back to `/` perform clean full-document navigations).
   - When multiple Shelf URLs (such as `/stream` and `/stream/live`) render the same compiled `<route path="/stream" component="stream-page" exact />`, pass `requestPath: '/stream'` to `delivery.streamHtml`.
4. **Configure `startStreaming(options?)` in `<head>` with `<script type="module" async>`:**
   - Author `web/streaming.ts` using `@microsoft/webui-framework/streaming-runtime.js`, bundle it with `esbuild --splitting` alongside `web/islands.ts` and `web/index.ts`, and load it in `<head>` with `async` on streamed pages:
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
       spans: streamingSpans, // Required when <boundary> lives inside component templates
       styles: streamingStyles, // Required for --css style builds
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

## Example: Hybrid Out-of-Order DPU + Concurrent Updatable Streaming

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
            'deferStream': true,
            'title': 'Live Operations',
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
