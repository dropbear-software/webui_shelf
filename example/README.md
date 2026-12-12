# `package:webui_shelf` Runnable Example

This directory contains a complete single-root `package:shelf` + `shelf_router`
server rendering compiled Microsoft WebUI templates over `libwebui_ffi`.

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

## 2. Compile `example/app` Templates

Compile the HTML templates and scoped component styles into `example/dist/protocol.bin`:

```sh
webui build example/app --out example/dist --plugin webui --css style
```

## 3. Run the Server

```sh
dart run example/main.dart --port=8080
```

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
