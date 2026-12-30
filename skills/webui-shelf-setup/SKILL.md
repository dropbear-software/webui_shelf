---
name: webui-shelf-setup
description: >-
  Use when bootstrapping, configuring, building, testing, or deploying a Dart
  Shelf application with package:webui_shelf and Microsoft WebUI v3.7.0. Covers
  project layout, offline .webui/sdk 3.7.0 Native Assets setup, public-npm
  web/package.json setup, compiling WUP2 protocol.bin and AOT client modules
  (--modules-out web/.webui) into code-split index.ts and streaming.ts entries,
  standalone dart build cli AOT binaries, and multi-isolate shared-port scaling.
---

# `package:webui_shelf` Project Setup, Build Pipeline, and Deployment

## Disambiguation: What Microsoft WebUI Is

- **Microsoft WebUI (`https://github.com/microsoft/webui`, `v3.7.0`)** is an HTML-first web application platform consisting of:
  1. A Rust build-time compiler (`webui build`) that compiles `.html` templates and component `.css` files into a compact `WUP2` binary `protocol.bin` plus AOT browser template modules (`--modules-out web/.webui` emitting `aot/*.client.{mjs,d.mts}`).
  2. A zero-JS-engine Rust C-ABI renderer (`libwebui_ffi`), bound via Dart 3.14+ Native Assets in `package:microsoft_webui` (`ref: v3.7.0`) and delivered over HTTP by `package:webui_shelf`.
  3. Optional, tree-shakeable browser ES modules (`@microsoft/webui-framework@3.7.0` and `@microsoft/webui-delivery@3.7.0` on public npm) for AOT-hydrated client islands, soft partial-JSON routing (`X-WebUI-Style-Inventory`), and progressive `<boundary>` HTML streaming (including Light-DOM & routed `<outlet />` out-of-order Declarative Partial Updates).
- **Do not confuse Microsoft WebUI with `webui-dev/webui`** (an unrelated C/JS desktop webview wrapper). Never import desktop webview APIs or spawn a Node.js SSR server at request time.

## Dependency & Import Rules

- Declare **`webui_shelf` and `shelf`** in the application's `pubspec.yaml` (`environment: sdk: ^3.14.0`). Do **not** declare a duplicate `microsoft_webui` dependency unless calling low-level `WebUIStreamingSession` (`renderer.openStream`) directly.
- Import `package:webui_shelf/webui_shelf.dart` for pure-Shelf HTTP delivery (`WebUIDelivery`, `BoundaryResolution` and its six `final class` subtypes, `WebUIBoundaryHandler`, `WebUIBoundaryFallback`, `WebUIStreamLimiter`, `webuiCspMiddleware`, `webuiCspNonceOf`, `acceptsWebUIPartial`, `isImmutableWebUIAsset`, `WebUIStreamDiagnostic`) and re-exported `microsoft_webui` types (`WebUIRenderer`, `HydrationPlugin`, `RenderState`, `WebUIDocumentInjection`, `BoundaryDescriptor` carrying `deferrable`, `BoundaryKey`, `WebUIException`, `webuiSdkVersion`).
- Import `package:webui_shelf/io.dart` for filesystem static asset delivery (`createWebUIStaticHandler`).

## Canonical Project Layout

Keep server-only artifacts (`dist/protocol.bin`, `.webui/`) strictly outside the public static directory (`dist/public/`), and commit `web/package-lock.json` while gitignoring `web/node_modules/`:

```text
my_app/
├── .webui/
│   └── sdk/                 # Gitignored offline native SDK 3.7.0 (sdk.json + libwebui_ffi)
├── bin/
│   └── server.dart          # Shelf HTTP entrypoint
├── dist/                    # Gitignored build outputs
│   ├── protocol.bin         # Server-only WUP2 compiled WebUI protocol (NEVER serve publicly)
│   └── public/              # Public browser bundles served by createWebUIStaticHandler
├── tool/
│   └── build_frontend.dart  # Runs `webui build`, `tsc --noEmit`, and `esbuild --splitting`
├── web/                     # Authored WebUI templates, CSS, and TypeScript islands
│   ├── .webui/              # Gitignored AOT client codegen (`aot/*.client.{mjs,d.mts}`)
│   ├── package.json         # @microsoft/webui*@3.7.0, esbuild, typescript
│   ├── package-lock.json    # Committed lockfile (gitignore web/node_modules/ only)
│   ├── tsconfig.json        # Maps "#webui/aot/*": ["./.webui/aot/*"]
│   ├── index.html
│   ├── transitions.css
│   ├── streaming.ts         # startStreaming(...) <head> async coordinator (streamed pages)
│   ├── index.ts             # startRuntime(...) + WebUIRouter entry (buffered & streamed routes)
│   └── app-shell/
│       ├── app-shell.html
│       └── app-shell.css
└── pubspec.yaml
```

Add `.dart_tool/`, `.webui/`, `build/`, `dist/`, and `web/node_modules/` to `.gitignore` (an unanchored `.webui/` pattern ignores both `<root>/.webui/sdk/` and `web/.webui/`).

## Offline Native SDK Setup (`.webui/sdk` `3.7.0`)

`package:microsoft_webui`'s Native Assets build hook (`hook/build.dart`) is **strictly offline** and verifies `.webui/sdk/sdk.json` against `webuiSdkVersion` (`3.7.0`).

1. Download `webui-sdk-3.7.0-<os>-<arch>.tar.gz` (and its `.sha256` checksum) from `https://github.com/microsoft/webui/releases/tag/v3.7.0` (`linux-x64`, `linux-arm64`, `darwin-arm64`, `darwin-x64`, `win32-x64`, or `win32-arm64`).
2. Verify the SHA-256 checksum and extract into `<workspace_root>/.webui/sdk` using `-m` so archive timestamps are updated:
   ```sh
   rm -rf .webui/sdk && mkdir -p .webui/sdk
   tar -xzmf webui-sdk-3.7.0-<os>-<arch>.tar.gz -C .webui/sdk
   ```
3. Validate SDK integrity offline once `web/` npm dependencies (or global `webui`) are installed:
   ```sh
   npx --prefix web webui sdk check
   ```
4. **Custom SDK paths (optional):** `hooks_runner` strips ambient environment variables from build hooks. Configure non-default SDK locations in the application's root `pubspec.yaml` (never pass both `sdk_dir` and `lib_path`):
   ```yaml
   hooks:
     user_defines:
       microsoft_webui:
         sdk_dir: /opt/webui/sdk
         # Or for a locally built Rust library (skips sdk.json verification):
         # lib_path: ../webui/target/release/libwebui_ffi.so
   ```
5. **Linux container target rule:** `libwebui_ffi` requires GNU `glibc`. Alpine (`musl`) targets fail closed at build time with a `BuildError`. Use `debian:bookworm-slim` or `gcr.io/distroless/cc-debian12` for Linux containers.

## Frontend `package.json` & Build Pipeline (`v3.7.0`)

1. **Install public-npm `3.7.0` packages in `web/package.json`:**
   ```json
   {
     "name": "my-app-web",
     "private": true,
     "type": "module",
     "devDependencies": {
       "@microsoft/webui": "3.7.0",
       "@microsoft/webui-delivery": "3.7.0",
       "@microsoft/webui-framework": "3.7.0",
       "esbuild": "0.25.12",
       "typescript": "^5.8.0"
     },
     "allowScripts": {
       "@microsoft/webui@3.7.0": true,
       "esbuild@0.25.12": true
     }
   }
   ```
   Run `npm install --prefix web` (allowing `@microsoft/webui`'s platform CLI `postinstall` hook).

2. **Compile `WUP2` `protocol.bin` + AOT client modules (`--modules-out`), typecheck with `tsc --noEmit`, and bundle with `esbuild --splitting`:**
   - Configure `web/tsconfig.json` with WebUI's decorator semantics and `#webui/aot/*` subpath mapping to `./.webui/aot/*`:
     ```json
     {
       "compilerOptions": {
         "target": "ESNext",
         "module": "ESNext",
         "moduleResolution": "bundler",
         "lib": ["ESNext", "DOM", "DOM.Iterable"],
         "experimentalDecorators": true,
         "useDefineForClassFields": false,
         "strict": true,
         "skipLibCheck": true,
         "noEmit": true,
         "paths": {
           "#webui/aot/*": ["./.webui/aot/*"]
         }
       },
       "include": ["**/*.ts"]
     }
     ```
   - Run the three build steps (`--modules-out` must sit on the same drive and inside `web/` so `tsc` and `esbuild` resolve `@microsoft/webui-framework/aot-runtime.js`; note the leading `./` on `--alias:#webui/aot=./web/.webui/aot` so `esbuild` treats it as a filesystem directory rather than a bare npm specifier):
     ```sh
     npx --prefix web webui --format json build web \
       --out dist/protocol.bin \
       --modules-out web/.webui \
       --plugin webui \
       --css style \
       --minify

     npx --prefix web tsc --noEmit -p web/tsconfig.json

     npx --prefix web esbuild web/index.ts web/streaming.ts web/transitions.css \
       --bundle \
       --splitting \
       --format=esm \
       --target=es2022 \
       --alias:#webui/aot=./web/.webui/aot \
       --define:__WEBUI_DEV__=false \
       --tsconfig=web/tsconfig.json \
       --outdir=dist/public
     ```
   - `--splitting` shares one `@microsoft/webui-framework` module graph across `index.ts`, `streaming.ts`, and dynamically imported per-route AOT client chunks (`aot/routes/*.client.mjs`), and emits `startStreaming`'s non-Chromium `streaming-dpu-fallback` chunk as a same-origin module in `dist/public/`.

> **Note on running pre-build Dart scripts:** Running `dart run tool/...` inside the app workspace invokes Native Assets build hooks *before* `main()` runs. When writing a pure-stdlib Dart script that runs before `.webui/sdk` is staged, invoke it with an empty package config (`dart --packages=tool/empty_package_config.json tool/stage_sdk.dart` where `empty_package_config.json` contains `{"configVersion": 2, "packages": []}`).

## Standalone AOT Compilation & Multi-Isolate Scaling

### Compile a Standalone Native Executable (`dart build cli`)

```sh
dart build cli -t bin/server.dart -o build/out
```

`dart build cli` bundles the compiled Dart binary and `libwebui_ffi` into `build/out/bundle/`. Deploy `build/out/bundle/` alongside `dist/protocol.bin` and `dist/public/` (zero Node.js or Dart SDK needed in production).

### Scale Across CPU Cores (`Isolate.spawn` + `shared: true`)

`WebUIRenderer`, `WebUIDelivery`, and `WebUIStreamLimiter` are single-isolate and hold zero global locks. Spawn one worker isolate per CPU core, each opening its own `WebUIRenderer` and sharing the listening socket via `shared: true`:

```dart
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:webui_shelf/io.dart';
import 'package:webui_shelf/webui_shelf.dart';

Future<void> _serveWorker(int _) async {
  final renderer = WebUIRenderer.fromFileSync('dist/protocol.bin');
  final delivery = WebUIDelivery(renderer);
  final staticHandler = createWebUIStaticHandler('dist/public');

  final handler = const Pipeline()
      .addMiddleware(webuiCspMiddleware())
      .addHandler(
        Cascade(statusCodes: const <int>[404])
            .add(staticHandler)
            .add((req) => delivery.render(req))
            .handler,
      );

  final server = await HttpServer.bind(
    InternetAddress.anyIPv4,
    8080,
    shared: true,
  );
  shelf_io.serveRequests(server, handler);

  final stop = Completer<void>();
  final subs = <StreamSubscription<ProcessSignal>>[
    ProcessSignal.sigint.watch().listen((_) {
      if (!stop.isCompleted) stop.complete();
    }),
    if (!Platform.isWindows)
      ProcessSignal.sigterm.watch().listen((_) {
        if (!stop.isCompleted) stop.complete();
      }),
  ];

  try {
    await stop.future;
    server.idleTimeout = Duration.zero;
    await server.close(force: false);
  } finally {
    for (final sub in subs) {
      await sub.cancel();
    }
    renderer.close();
  }
}

Future<void> main() async {
  final workers = Platform.numberOfProcessors;
  await Future.wait(<Future<Isolate>>[
    for (var i = 1; i < workers; i++) Isolate.spawn(_serveWorker, i),
  ]);
  await _serveWorker(0);
}
```
