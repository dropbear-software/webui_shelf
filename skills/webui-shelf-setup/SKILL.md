---
name: webui-shelf-setup
description: >-
  Use when bootstrapping, configuring, building, testing, or deploying a Dart
  Shelf application with package:webui_shelf and Microsoft WebUI. Covers
  project layout, offline .webui/sdk Native Assets setup, compiling
  protocol.bin with the webui CLI, bundling separate streaming.ts and index.ts
  browser entries, standalone dart build cli AOT binaries, and multi-isolate
  shared-port scaling.
---

# `package:webui_shelf` Project Setup, Build Pipeline, and Deployment

## Disambiguation: What Microsoft WebUI Is

- **Microsoft WebUI (`https://github.com/microsoft/webui`)** is an HTML-first web application platform consisting of:
  1. A Rust build-time compiler (`webui build`) that compiles `.html` templates and component `.css` files into a compact binary `protocol.bin`.
  2. A zero-JS-engine Rust C-ABI renderer (`libwebui_ffi`), bound via Dart 3.14+ Native Assets in `package:microsoft_webui` and delivered over HTTP by `package:webui_shelf`.
  3. Optional, tree-shakeable browser ES modules (`@microsoft/webui-framework` and `@microsoft/webui-delivery`) for client islands, soft partial-JSON routing, and progressive `<boundary>` streaming.
- **Do not confuse Microsoft WebUI with `webui-dev/webui`** (an unrelated C/JS desktop webview wrapper). Never import desktop webview APIs or spawn a Node.js SSR server at request time.

## Dependency & Import Rules

- Declare **`webui_shelf` and `shelf`** in the application's `pubspec.yaml` (`environment: sdk: ^3.14.0`). Do **not** declare a duplicate `microsoft_webui` dependency unless calling low-level `WebUIStreamingSession` (`renderer.openStream`) directly.
- Import `package:webui_shelf/webui_shelf.dart` for pure-Shelf HTTP delivery (`WebUIDelivery`, `WebUIStreamLimiter`, `webuiCspMiddleware`, `webuiCspNonceOf`, `acceptsWebUIPartial`, `isImmutableWebUIAsset`, `WebUIStreamDiagnostic`) and re-exported `microsoft_webui` types (`WebUIRenderer`, `HydrationPlugin`, `RenderState`, `WebUIDocumentInjection`, `BoundaryDescriptor`, `BoundaryKey`, `BoundaryResolver`, `WebUIException`, `webuiSdkVersion`).
- Import `package:webui_shelf/io.dart` for filesystem static asset delivery (`createWebUIStaticHandler`).

## Canonical Project Layout

Keep server-only artifacts (`dist/protocol.bin`, `.webui/`) strictly outside the public static directory (`dist/public/`):

```text
my_app/
├── .webui/
│   └── sdk/                 # Gitignored offline native SDK (sdk.json + libwebui_ffi)
├── bin/
│   └── server.dart          # Shelf HTTP entrypoint
├── dist/                    # Gitignored build outputs
│   ├── protocol.bin         # Server-only compiled WebUI protocol (NEVER serve publicly)
│   └── public/              # Public browser bundles served by createWebUIStaticHandler
├── tool/
│   └── build_frontend.dart  # Runs `webui build` + browser bundler (esbuild/Vite/Rollup)
├── web/                     # Authored WebUI templates, CSS, and TypeScript islands
│   ├── index.html
│   ├── transitions.css
│   ├── streaming.ts
│   ├── index.ts
│   ├── tsconfig.json
│   └── app-shell/
│       ├── app-shell.html
│       └── app-shell.css
└── pubspec.yaml
```

Add `.dart_tool/`, `.webui/`, `build/`, and `dist/` to `.gitignore`.

## Offline Native SDK Setup (`.webui/sdk`)

`package:microsoft_webui`'s Native Assets build hook (`hook/build.dart`) is **strictly offline** and never downloads binaries over the network.

1. Match the standalone SDK archive version to `webuiSdkVersion` (`linux-x64`, `linux-arm64`, `darwin-arm64`, `darwin-x64`, `win32-x64`, or `win32-arm64`).
2. Extract into `<workspace_root>/.webui/sdk` using `-m` so archive timestamps are updated:
   ```sh
   mkdir -p .webui/sdk
   tar -xzmf webui-sdk-<version>-<os>-<arch>.tar.gz -C .webui/sdk
   ```
3. If the `webui` CLI is installed, validate SDK integrity offline:
   ```sh
   webui sdk check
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

## Two-Step Frontend Build Pipeline

`webui build` compiles HTML templates and component CSS into `dist/protocol.bin`; your application bundler compiles browser `.ts` entries into `dist/public/`.

1. **Compile `protocol.bin` (use `--format json` so build errors emit machine-readable JSON diagnostics):**
   ```sh
   webui --format json build web \
     --out dist/protocol.bin \
     --plugin webui \
     --css style \
     --minify
   ```
   Inspect compiled routes, components, and boundaries at any time with `webui inspect dist/protocol.bin`.

2. **Bundle split browser entries (`index.ts` and `streaming.ts`) into `dist/public/`:**
   - Configure `web/tsconfig.json` without deprecated TypeScript 6 `baseUrl` (`"paths"` resolves relative `./` and `../` paths directly) and enable WebUI's decorator semantics:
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
         "noEmit": true
       },
       "include": ["**/*.ts"]
     }
     ```
   - Bundle with `--splitting` so `streaming.ts` (`<head>` `async` coordinator) and `index.ts` (end-of-`<body>` runtime + router) share a single `@microsoft/webui-framework` module instance:
     ```sh
     npx esbuild web/index.ts web/streaming.ts web/transitions.css \
       --bundle \
       --splitting \
       --format=esm \
       --target=es2022 \
       --define:__WEBUI_DEV__=false \
       --tsconfig=web/tsconfig.json \
       --outdir=dist/public
     ```

> **Note on running pre-build Dart scripts:** Running `dart run tool/...` inside the app workspace invokes Native Assets build hooks *before* `main()` runs. When writing a pure-stdlib Dart script that stages `.webui/sdk` before the SDK exists, invoke it with an empty package config (`dart --packages=tool/empty_package_config.json tool/stage_sdk.dart` where `empty_package_config.json` contains `{"configVersion": 2, "packages": []}`).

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
