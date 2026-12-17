## 0.1.0

- Initial release of `package:webui_shelf` for Dart `^3.14.0` aligned with
  Microsoft WebUI `v3.6.0` (`package:microsoft_webui`).
- Added `WebUIDelivery` for per-route buffered HTML SSR, RFC 9110 `Accept`
  client-router partial JSON negotiation (`render`, `renderRoute`,
  `renderHtml`), `basePath` mount-prefix stripping, and `HEAD` / `Vary`
  semantics.
- Added `WebUIDelivery.templatesHandler` for hardened `GET /_webui/templates`
  on-demand component `<template>` delivery.
- Added unified `WebUIDelivery.streamHtml` progressive `<boundary>` HTML
  streaming powered by `sealed class BoundaryResolution` (`inline`,
  `inlineCurrent`, `defer`, `deferCurrent`, `updatable`, `updatableCurrent`)
  with out-of-order Declarative Partial Updates (`<template for="wb...">`),
  demand-paced concurrent `Stream<RenderState>` multiplexing, `Zone`
  preservation, single-budget pre-commit `resolveTimeout` +
  `onBoundaryFallback`, 30-second `maxPauseDuration` write-stall eviction,
  automatic 129th-updatable-boundary downgrade, fail-closed post-commit
  truncation, and typed `WebUIStreamDiagnostic` reporting.
- Added `WebUIStreamLimiter` isolate-local Shelf concurrency middleware (`503`
  load shedding with live active/peak/rejected gauges).
- Added `webuiCspMiddleware`, `WebUICspConfig`, `webuiCspNonceOf`,
  `withWebUICspNonce`, `generateWebUICspNonce`, and `validateWebUICspNonce` for
  lazy 128-bit CSP3 nonces with `style-src-elem` / `style-src-attr` separation.
- Added `isImmutableWebUIAsset` and `package:webui_shelf/io.dart`
  (`createWebUIStaticHandler`) for server-artifact containment (`protocol.bin`,
  `sdk.json`, native libraries, `lazy.webui.js`, `lazy.*.webui.js`,
  `*.ssr.mjs`, `*.d.ts`, `*.d.mts`, `*.d.cts`, and disabled `*.map`) and
  immutable vs. revalidating static asset headers.
- Bundled four AI agent skills under `skills/` (`webui-shelf-setup`,
  `webui-shelf-ui-authoring`, `webui-shelf-routing-and-csp`, and
  `webui-shelf-streaming`), validated in CI with `package:skills_lint`.
