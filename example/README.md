# `package:webui_shelf` Runnable Example

This directory contains a standalone Microsoft WebUI `v3.6.0` frontend
(`example/web/`, resolved from the public npm registry) and a `package:shelf` +
`shelf_router` server (`example/main.dart`) rendering compiled `protocol.bin`
templates over `libwebui_ffi`:

- **Nested `<route>` + `<outlet />` layout (`web/app-shell/`), component-scoped
  streaming (`web/stream-page/`), and entry-document out-of-order DPU streaming
  (`web/index.html`):** Light DOM shell (`app-shell.html` + `app-shell.css`)
  wrapping buffered/partial child pages (`home-page`, `user-page`,
  `route-error`) with CSS view transitions honoring `prefers-reduced-motion`,
  paired with `<route path="/stream" component="stream-page" exact />`
  (in-order component-scoped streaming on `/stream` and `/stream/live`) and an
  entry-document `<if condition="deferStream">` view (`/stream/defer`) with five
  `<boundary>` slots and `<fallback>` skeletons.
- **Scriptless vs. authored components:** `app-shell`, `home-page`, `user-page`,
  `route-error`, `stream-page`, and `metric-card` are scriptless (`.html` +
  `.css`); `app-counter` (`@observable count` + `@click`) and `telemetry-feed`
  (`@observable reading` for live streamed `session.update` pushes) define
  `WebUIElement` `.ts` modules.
- **Opt-in `v3.6.0` browser runtime & coordinator (`web/index.ts`,
  `web/streaming.ts`, & `web/islands.ts`):** Bundled with `esbuild --splitting`
  into `example/dist/public/` and gated via `<if condition="streaming">` in
  `web/index.html`: buffered SPA routes (`/`, `/users/:id`) load only
  `<script type="module" src="/index.js">` (`startRuntime` + `WebUIRouter` with
  `excludePaths: ['/stream']`), while streamed routes (`/stream`, `/stream/live`,
  `/stream/defer`) load `<script type="module" async src="/streaming.js">` in
  `<head>` (`startStreaming`, installing `inlineStyles()` before `staticHosts()`
  inside `streamingStaticHosts(...)`) and `<script type="module" src="/islands.js">`
  after `<body>` (`startRuntime` + interactive islands without `WebUIRouter`) —
  sharing one `@microsoft/webui-framework` module graph while server-only
  `example/dist/protocol.bin` stays outside `example/dist/public/`.

## 1. Stage the Native WebUI SDK (`.webui/sdk` `3.6.0`)

From the repository root:

- **Using the `v3.6.0` release SDK archive:**
  ```sh
  rm -rf .webui/sdk && mkdir -p .webui/sdk
  tar -xzmf webui-sdk-3.6.0-<os>-<arch>.tar.gz -C .webui/sdk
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

Install `@microsoft/webui@3.6.0`, `@microsoft/webui-framework@3.6.0`,
`@microsoft/webui-delivery@3.6.0`, `esbuild`, and `typescript` in
`example/web/`, then run `tool/build_example.dart` (`webui build`,
`tsc --noEmit`, and `esbuild --splitting`):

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
  partial navigation (`Accept: application/json` + `X-WebUI-Inventory`) keeping
  `<app-shell>` mounted.
- **Stream (`/stream`):** Component-scoped in-order streaming via
  `BoundaryResolution.inline`.
- **Live Session (`/stream/live`):** Component-scoped live updates via
  `BoundaryResolution.updatable` (`"Connecting..."` → `"Live Tick 1..."` →
  `"Live Tick 2..."` → `"Live Online..."`).
- **Out-of-Order (`/stream/defer`):** Flushes entry-document `<fallback>`
  skeletons immediately, resolves `fast-cache` (`BoundaryResolution.inline`) and
  `shell-summary` (`BoundaryResolution.inlineCurrent`) at the cursor, patches
  `live-cpu` and `live-mem` (`BoundaryResolution.updatable`) ahead of
  `slow-report` (`BoundaryResolution.defer`) via `<template for="wb...">`, and
  multiplexes concurrent live CPU and memory updates.

*(Pass `--delay-ms=0` to disable the 650 ms visual demo delay between streaming
steps.)*

## 4. Verify Endpoints with `curl`

- **Full-document HTML SSR with synchronized CSP3 nonce:**
  ```sh
  curl -i http://127.0.0.1:8080/
  ```
- **Client-router partial JSON navigation (`Accept: application/json` + `X-WebUI-Inventory`):**
  ```sh
  curl -i \
    -H "Accept: application/json" \
    -H "X-WebUI-Inventory: 00" \
    http://127.0.0.1:8080/users/42
  ```
- **On-demand component `<template>` delivery:**
  ```sh
  curl -i "http://127.0.0.1:8080/_webui/templates?t=metric-card&inv=00"
  ```
- **Progressive `<boundary>` HTML streaming (in-order, live, and out-of-order DPU):**
  ```sh
  curl -i -N http://127.0.0.1:8080/stream
  curl -i -N http://127.0.0.1:8080/stream/live
  curl -i -N http://127.0.0.1:8080/stream/defer
  ```
- **Server-artifact blocking (`404 Not Found`):**
  ```sh
  curl -i http://127.0.0.1:8080/protocol.bin
  ```
