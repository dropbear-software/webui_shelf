# `package:webui_shelf` Runnable Example

This directory contains a standalone Microsoft WebUI `v3.7.0` frontend
(`example/web/`, resolved from the public npm registry) and a `package:shelf` +
`shelf_router` server (`example/main.dart`) rendering compiled `WUP2`
`protocol.bin` templates over `libwebui_ffi`:

- **Unified `<route>` + `<outlet />` layout (`web/app-shell/`) across buffered
  and streaming routes:** Light DOM shell (`app-shell.html` + `app-shell.css`)
  wrapping buffered/partial child pages (`home-page`, `user-page`,
  `route-error`), in-order & inline-updatable streaming (`stream-page` on
  `/stream` and `/stream/live`), and routed Light-DOM out-of-order DPU streaming
  (`defer-stream-page` on `/stream/defer`) with CSS view transitions honoring
  `prefers-reduced-motion`.
- **Scriptless vs. authored components & Shadow-DOM boundary fallback:**
  `app-shell`, `home-page`, `user-page`, `route-error`, `stream-page`,
  `defer-stream-page`, `metric-card`, and `shadow-status` (an open Shadow-DOM
  widget containing a non-deferrable `<boundary name="shadow-audit">` that
  `webui_shelf` auto-downgrades inline) are scriptless (`.html` + `.css`);
  `app-counter` (`@observable count` + `@click`) and `telemetry-feed`
  (`@observable reading` for live streamed `session.update` pushes) define
  `WebUIElement` `.ts` modules.
- **Opt-in `v3.7.0` AOT browser runtime & coordinator (`web/index.ts` &
  `web/streaming.ts`):** Bundled with `esbuild --splitting` into
  `example/dist/public/` (aliasing `#webui/aot` to AOT client modules emitted by
  `webui build --modules-out`): `<head>` conditionally loads
  `<script type="module" async src="/streaming.js">` on streamed pages
  (`startStreaming` with `streamingSpans`, `streamingStyles`, and
  `streamingStaticHosts`), while `<body>` loads
  `<script type="module" src="/index.js">` (`startRuntime` with
  `registerAotClient` + `loadRouteAotClient`, and `WebUIRouter` with
  `aotRoutes: loadRouteAotClient` and `excludePaths: ['/stream']`, adopting
  streamed `window.__webui.chain` so outbound links back to `/` or `/users/42`
  soft-navigate once streaming settles) — sharing one
  `@microsoft/webui-framework` module graph while server-only
  `example/dist/protocol.bin` stays outside `example/dist/public/`.

## 1. Stage the Native WebUI SDK (`.webui/sdk` `3.7.0`)

From the repository root:

- **Using the `v3.7.0` release SDK archive:**
  ```sh
  rm -rf .webui/sdk && mkdir -p .webui/sdk
  tar -xzmf webui-sdk-3.7.0-<os>-<arch>.tar.gz -C .webui/sdk
  ```
- **Or from a locally built `../webui` checkout (`cargo build --release -p microsoft-webui-cli -p microsoft-webui-ffi`):**
  ```sh
  dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui
  ```

Resolve Dart dependencies:

```sh
dart pub get
```

## 2. Install Frontend Packages & Build `example/dist/`

Install `@microsoft/webui@3.7.0`, `@microsoft/webui-framework@3.7.0`,
`@microsoft/webui-delivery@3.7.0`, `esbuild`, and `typescript` in
`example/web/`, then run `tool/build_example.dart` (`webui build --modules-out`,
`tsc --noEmit`, and `esbuild --splitting --alias:#webui/aot=...`):

```sh
npm install --prefix example/web
dart --packages=tool/empty_package_config.json tool/build_example.dart
```

## 3. Run the Server

```sh
dart run example/main.dart --port=8080
```

Open `http://127.0.0.1:8080/` in a browser:

- **Home (`/`):** Hydrates the `<app-counter>` island from server state
  (`Count: 1`).
- **User 42 (`/users/42`) & Missing User (`/users/999`):** Soft client-router
  partial navigation (`Accept: application/json` + `X-WebUI-Style-Inventory`)
  with code-split AOT route client modules keeping `<app-shell>` mounted.
- **Stream (`/stream`):** Routed Light-DOM in-order streaming via
  `BoundaryResolution.inline`.
- **Live Session (`/stream/live`):** Routed inline live updates via
  `BoundaryResolution.updatable(..., defer: false)` (`"Connecting..."` →
  `"Live Tick 1..."` → `"Live Tick 2..."` → `"Live Online..."`).
- **Out-of-Order (`/stream/defer`):** Flushes `<app-shell>` and routed Light-DOM
  `<fallback>` skeletons immediately, resolves `fast-cache`
  (`BoundaryResolution.inline`), `shell-summary`
  (`BoundaryResolution.inlineCurrent`), and Shadow-DOM `shadow-audit`
  (auto-downgraded inline from `BoundaryResolution.defer`) at the cursor,
  patches `live-cpu` and `live-mem` (`BoundaryResolution.updatable`) ahead of
  `slow-report` (`BoundaryResolution.defer`) via `<template for="wb...">`, and
  multiplexes concurrent live CPU and memory updates.

*(Pass `--delay-ms=0` to disable the 650 ms visual demo delay between streaming
steps.)*

## 4. Verify Endpoints with `curl`

- **Full-document HTML SSR with synchronized CSP3 nonce:**
  ```sh
  curl -i http://127.0.0.1:8080/
  ```
- **Client-router partial JSON navigation (`Accept: application/json` + `X-WebUI-Style-Inventory`):**
  ```sh
  curl -i \
    -H "Accept: application/json" \
    -H "X-WebUI-Style-Inventory: 00" \
    http://127.0.0.1:8080/users/42
  ```
- **Progressive `<boundary>` HTML streaming (in-order, live, and routed out-of-order DPU):**
  ```sh
  curl -i -N http://127.0.0.1:8080/stream
  curl -i -N http://127.0.0.1:8080/stream/live
  curl -i -N http://127.0.0.1:8080/stream/defer
  ```
- **Server-artifact blocking (`404 Not Found`):**
  ```sh
  curl -i http://127.0.0.1:8080/protocol.bin
  ```
