# `package:webui_shelf` Runnable Example

This directory contains a canonical Microsoft WebUI frontend (`example/web/`)
and a `package:shelf` + `shelf_router` server (`example/main.dart`) rendering
compiled `protocol.bin` templates over `libwebui_ffi`:

- **Nested `<route>` + `<outlet />` layout (`web/app-shell/`) & top-level
  streaming span (`web/stream-page/`):** Light DOM shell (`app-shell.html` +
  `app-shell.css`) wrapping buffered/partial child pages (`home-page`,
  `user-page`, `route-error`) with CSS view transitions honoring
  `prefers-reduced-motion`, paired with a top-level boundary-spanning
  `<route path="/stream" component="stream-page" exact />` for progressive
  streaming sessions.
- **Scriptless vs. authored components:** `app-shell`, `home-page`, `user-page`,
  `route-error`, `stream-page`, and `metric-card` are scriptless (`.html` +
  `.css`); only `app-counter` defines a `.ts` module for `@observable count` and
  `@click`.
- **Router capabilities (`web/index.ts`):** Configures `boundaries:
  routeBoundaries` (mounting `<route-error>` when soft-navigating to `/users/999`),
  `cache: navigationCache()`, `transitions: viewTransitions`, and
  `excludePaths: ['/stream']` so clicking `/stream` or `/stream/live` performs a
  direct progressive HTML stream without a wasted partial JSON probe.
- **Separate early streaming coordinator vs. app startup (`web/streaming.ts` &
  `web/index.ts`):** Bundled with code splitting into `example/dist/public/` so
  `<script type="module" async src="/streaming.js">` installs the progressive
  `<boundary>` coordinator in `<head>` while `<script type="module" src="/index.js">`
  runs `startRuntime()` and `new WebUIRouter().start(...)` after `<body>`,
  sharing a single `@microsoft/webui-framework` chunk, while server-only
  `example/dist/protocol.bin` stays outside `example/dist/public/`.

## 1. Stage the Native WebUI SDK (`.webui/sdk`)

From the repository root:

- **Using a release SDK archive:**
  ```sh
  mkdir -p .webui/sdk
  tar -xzmf webui-sdk-<version>-<os>-<arch>.tar.gz -C .webui/sdk
  ```
- **Or from a locally built sibling `../webui` checkout (`cargo build --release -p microsoft-webui-cli -p microsoft-webui-ffi`):**
  ```sh
  dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui
  cp pubspec_overrides.yaml.example pubspec_overrides.yaml
  ```

Resolve Dart dependencies:

```sh
dart pub get
```

## 2. Build `example/dist/protocol.bin` and `example/dist/public/`

```sh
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
- **Stream (`/stream`):** Flushes `<app-shell>` immediately and streams each
  `BoundaryMode.finalMode` `<boundary>` slot as it resolves.
- **Live Session (`/stream/live`):** Commits an updatable `<boundary>`
  (`"Connecting..."`) and pushes live `slot.update(...)` state patches
  (`"Live Tick 1..."` → `"Live Tick 2..."` → `"Live Online..."`) in real time.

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
- **Progressive `<boundary>` HTML streaming (`streamHtml` and live `streamSession`):**
  ```sh
  curl -i -N http://127.0.0.1:8080/stream
  curl -i -N http://127.0.0.1:8080/stream/live
  ```
- **Server-artifact blocking (`404 Not Found`):**
  ```sh
  curl -i http://127.0.0.1:8080/protocol.bin
  ```
