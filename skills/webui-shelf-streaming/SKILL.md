---
name: webui-shelf-streaming
description: >-
  Use when implementing progressive <boundary> HTML streaming, live out-of-band
  server state updates, stream concurrency limiting, or streaming diagnostics
  with package:webui_shelf (streamHtml, streamSession, WebUIStreamLimiter, and
  @microsoft/webui-framework/streaming.js).
---

# Progressive `<boundary>` HTML Streaming with `package:webui_shelf`

## Choosing Tier 1 (`streamHtml`) vs. Tier 2 (`streamSession`)

| Feature | Tier 1: `delivery.streamHtml(...)` | Tier 2: `delivery.streamSession(...)` |
| --- | --- | --- |
| Boundary mode | `BoundaryMode.finalMode` (one async resolution per `<boundary>`) | `BoundaryMode.finalMode` + `BoundaryMode.updatable` (`slot.update(...)` live patches) |
| Timeout & fallback | Built-in per-boundary `resolveTimeout` + `onBoundaryFallback` | Caller-driven async loop over `WebUIShelfStreamController` |
| 128-updatable limit | Not applicable (0 updatable slots) | Automatically downgrades the 129th updatable occurrence to final mode (`slot == null`) |
| Transport safety | `shelf.io.buffer_output: false`, `X-Accel-Buffering: no`, `Cache-Control: no-store`, `Zone.current` propagation, 30s `maxPauseDuration` slow-loris eviction | Same transport guarantees; zero native handles allocated before `onListen` |

- Both methods short-circuit `HEAD` requests (`200 OK` without `Content-Length` or FFI work) and reject accidental partial-JSON probes (`Accept: application/json`) with `406 Not Acceptable`.
- Mount streaming endpoints with `router.all('/stream', ...)` wrapped in `WebUIStreamLimiter.middleware`.

## Three Mandatory Streaming Invariants

1. **Streaming `<route>` components must be top-level boundary-spanning hosts:**
   - During a streaming render, WebUI's continuation VM requires every generated route component host to either contain a `<boundary>` (`contains_boundary == true`, opening a `<!--ws:0-->` component span) or sit inside an active `<boundary>`.
   - **Never** nest a `<boundary>` page inside a boundary-free `<outlet />` parent shell like `app-shell` (doing so fails at runtime with `invalid streaming boundary signal`). Declare `<route path="/stream" component="stream-page" exact />` as a top-level sibling of `<route path="/" component="app-shell">` in `index.html`.
2. **Exclude streaming paths from `WebUIRouter` partial interception:**
   - Configure `excludePaths: ['/stream']` in `router.start(...)` so clicking `<a href="/stream">` or `<a href="/stream/live">` performs a direct streaming HTML navigation instead of sending a wasted `Accept: application/json` probe first.
   - When multiple Shelf URLs (such as `/stream` and `/stream/live`) render the same compiled `<route path="/stream" component="stream-page" exact />`, pass `requestPath: '/stream'` to `streamSession` on `/stream/live`.
3. **Load `@microsoft/webui-framework/streaming.js` via `<script type="module" async>` in `<head>`:**
   - Author a dedicated `web/streaming.ts` (`import '@microsoft/webui-framework/streaming.js';` only), bundle it with `esbuild --splitting` alongside `web/index.ts`, and load it in `<head>` with `async`:
     ```html
     <script type="module" async src="/streaming.js" nonce="{{cspNonce}}"></script>
     ```
   - Without `async` in `<head>`, module execution waits until `</html>` finishes parsing, preventing progressive checkpoint hydration and live `slot.update(...)` patches from rendering mid-stream.
   - Never place `<boundary>` inside a `<for>` body (`boundary-in-repeat`). Add `key="{{slotKey}}"` when a boundary-bearing component can appear multiple times.

## Concurrency Limiting & Post-Header Diagnostics

- **Isolate-local load shedding (`WebUIStreamLimiter`):** Create one `WebUIStreamLimiter(maxConcurrentStreams: 64)` per isolate and wrap streaming handlers with `limiter.middleware`. Excess concurrent streams fail fast before FFI with `503 Service Unavailable` (`Retry-After: 5`), exposing `limiter.activeStreams`, `limiter.peakActiveStreams`, and `limiter.rejected503Count`.
- **Structured post-header observability (`onStreamDiagnostic`):** Because post-header stream errors occur after `200 OK` is already committed (invisible to outer Shelf response middleware), pass `onStreamDiagnostic` to `WebUIDelivery` and switch exhaustively over the sealed `WebUIStreamDiagnostic` hierarchy. Never append raw HTML error text after an FFI failure — `package:webui_shelf` closes the stream cleanly at the last semantic checkpoint flush.

## Examples

### Tier 1 (`streamHtml`) + Tier 2 (`streamSession` Live Updates) + Diagnostics

```dart
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:webui_shelf/webui_shelf.dart';

void registerStreamingRoutes({
  required Router router,
  required WebUIRenderer renderer,
}) {
  final limiter = WebUIStreamLimiter(maxConcurrentStreams: 64);

  final delivery = WebUIDelivery(
    renderer,
    onStreamDiagnostic: (WebUIStreamDiagnostic event) {
      switch (event) {
        case WebUIStreamCompleted():
          break;
        case WebUIBoundaryFallbackDiagnostic(:final boundary, :final error):
          // Log fallback rendered for timed-out or failed boundary.name.
          assert(boundary.name.isNotEmpty && error != null);
        case WebUIUpdatableCapDowngradedDiagnostic(:final boundary):
          assert(boundary.instanceId >= 128);
        case WebUIWriteStallTimeoutDiagnostic(:final maxPauseDuration):
          assert(maxPauseDuration > Duration.zero);
        case WebUIClientDisconnectedDiagnostic():
          break;
        case WebUIFatalTruncationDiagnostic(:final error):
          assert(error != null);
      }
    },
  );

  // Tier 1: Final-mode progressive <boundary> streaming with timeout fallback.
  final finalStreamHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler(
        (Request request) => delivery.streamHtml(
          request,
          initialState: RenderState.fromMap(<String, Object?>{
            'cspNonce': webuiCspNonceOf(request) ?? '',
            'title': 'Metrics Stream',
            'statusKey': 'summary',
          }),
          resolveTimeout: const Duration(seconds: 2),
          onBoundary: (BoundaryDescriptor boundary) async {
            return switch ((boundary.name, boundary.key)) {
              ('summary', NoBoundaryKey()) => RenderState.fromMap(
                const <String, Object?>{'label': 'Summary Ready'},
              ),
              ('live-status', StringBoundaryKey(:final value)) =>
                RenderState.fromMap(<String, Object?>{'label': 'Key: $value'}),
              _ => const RenderState.empty(),
            };
          },
          onBoundaryFallback: (boundary, error) => RenderState.fromMap(
            const <String, Object?>{'label': 'Temporarily unavailable'},
          ),
        ),
      );

  // Tier 2: Updatable <boundary> session pushing live server state patches.
  final liveSessionHandler = const Pipeline()
      .addMiddleware(limiter.middleware)
      .addHandler(
        (Request request) => delivery.streamSession(
          request,
          requestPath: '/stream',
          initialState: RenderState.fromMap(<String, Object?>{
            'cspNonce': webuiCspNonceOf(request) ?? '',
            'title': 'Live Telemetry',
            'statusKey': 'live',
          }),
          drive: (WebUIShelfStreamController controller) async {
            while (!controller.isDone && controller.pendingBoundary != null) {
              final boundary = controller.pendingBoundary!;
              if (boundary.name == 'live-status') {
                final slot = await controller.resumeUpdatable(
                  RenderState.fromMap(const <String, Object?>{
                    'label': 'Connecting...',
                  }),
                );
                if (slot != null) {
                  await Future<void>.delayed(const Duration(milliseconds: 500));
                  await slot.update(
                    RenderState.fromMap(const <String, Object?>{
                      'label': 'Syncing telemetry...',
                    }),
                  );
                  await Future<void>.delayed(const Duration(milliseconds: 500));
                  await slot.update(
                    RenderState.fromMap(const <String, Object?>{
                      'label': 'Live — All systems nominal',
                    }),
                  );
                }
                // Always call advance() after resumeUpdatable() + updates!
                await controller.advance();
              } else {
                await controller.resumeFinal(
                  RenderState.fromMap(const <String, Object?>{
                    'label': 'Summary Ready',
                  }),
                );
              }
            }
          },
        ),
      );

  router
    ..all('/stream', finalStreamHandler)
    ..all('/stream/live', liveSessionHandler);
}
```
