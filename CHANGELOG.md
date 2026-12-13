## 0.1.0

- Initial release of `package:webui_shelf` for Dart `^3.14.0` and
  `package:microsoft_webui`.
- Added `WebUIDelivery` for per-route buffered HTML SSR, RFC 9110 `Accept`
  client-router partial JSON negotiation (`render`, `renderRoute`,
  `renderHtml`), `basePath` mount-prefix stripping, and `HEAD` / `Vary`
  semantics.
- Added `WebUIDelivery.templatesHandler` for hardened `GET /_webui/templates`
  on-demand component `<template>` delivery.
- Added two-tier progressive `<boundary>` HTML streaming (`streamHtml` and
  `streamSession` via `WebUIShelfStreamController`) with `Zone` preservation,
  slow-loris pause deadlines, automatic 129th-updatable downgrade, and typed
  `WebUIStreamDiagnostic` reporting.
- Added `WebUIStreamLimiter` isolate-local Shelf concurrency middleware (`503`
  load shedding with live active/peak/rejected gauges).
- Added `webuiCspMiddleware`, `WebUICspConfig`, `webuiCspNonceOf`,
  `withWebUICspNonce`, `generateWebUICspNonce`, and `validateWebUICspNonce` for
  lazy 128-bit CSP3 nonces with `style-src-elem` / `style-src-attr` separation.
- Added `isImmutableWebUIAsset` and `package:webui_shelf/io.dart`
  (`createWebUIStaticHandler`) for server-artifact containment and immutable vs.
  revalidating static asset headers.
- Bundled four AI agent skills under `skills/` (`webui-shelf-setup`,
  `webui-shelf-ui-authoring`, `webui-shelf-routing-and-csp`, and
  `webui-shelf-streaming`), validated in CI with `package:skills_lint`.
