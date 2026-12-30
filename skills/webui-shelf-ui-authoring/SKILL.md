---
name: webui-shelf-ui-authoring
description: >-
  Use when authoring, editing, or reviewing Microsoft WebUI v3.7.0 frontend
  files (.html, .css, .ts) in a package:webui_shelf project. Covers loading the
  version-matched offline reference via webui reference --path, HTML-first
  templates, scriptless vs WebUIElement islands, Light vs Shadow DOM,
  per-component CSS strategy overrides, directives (<if>, <for>, <route>,
  <outlet>, <boundary>, <fallback>), AOT client modules (#webui/aot/*), opt-in
  startRuntime/startStreaming capabilities, and webui --format json validation.
---

# Canonical Microsoft WebUI Frontend Authoring

## Step 0: Load the Version-Matched Offline Reference When Available

The `webui` CLI embeds the full version-matched WebUI authoring reference and `docs/` guides offline inside the binary itself. Before authoring non-trivial templates or components:

1. Materialize the project-matched offline guides from `web/node_modules/.bin/webui` (or `webui` if installed globally on `PATH`):
   ```sh
   npx --prefix web webui reference --path
   # Or when `webui` is on PATH:
   webui reference --path
   ```
2. If that command succeeds, read the printed `.../reference/ai.md` file first, then open only the topic guides in the adjacent `docs/` directory needed for your task (such as `learn/directives/`, `learn/interactivity.md`, `build/hydration.md`, `build/routing.md`, or `reference/best-practices.md`).
3. If `webui` is not yet installed, follow the canonical rules below and consult [references/authoring-cheatsheet.md](references/authoring-cheatsheet.md) for complete directive, binding, truthiness, and decorator syntax.

## Three Non-Negotiable WebUI Laws

1. **The `.html` template is the entire UI structure:**
   - Express conditionals with `<if condition="...">` (keeping `<if lazy>` boundaries coarse-grained at `>= 1-2 KiB` gz), lists with `<for each="item in items" key="{{item.id}}">`, layouts with `<route>` + `<outlet />`, and progressive checkpoints with `<boundary name="...">` (plus optional `<fallback>` or `defer` in Light-DOM scope).
   - **Never** call `document.createElement()`, `innerHTML`, `insertAdjacentHTML()`, `appendChild()`, or `DOMParser` in JavaScript to construct UI.
2. **All styling, theming, and animation live in `.css`:**
   - Use `color-scheme: light dark` and `light-dark(...)` custom properties, CSS transitions/animations, and `@media (prefers-reduced-motion: reduce)` whenever motion is used.
   - Use `<tag-name>.css` to inherit the build-wide `--css` strategy, or override delivery per component (`v3.6.1+`) with `<tag-name>.link.css`, `<tag-name>.style.css`, or `<tag-name>.module.css` (at most one stylesheet file per component).
   - **Never** mutate `element.style.*`, `classList`, `setAttribute('style', ...)`, or `adoptedStyleSheets` in TypeScript. Toggle state via data or boolean attributes in HTML (`?data-active="{{isActive}}"`) and match them in CSS (`button[data-active] { ... }`).
3. **Start scriptless; add `.ts` only for browser behavior:**
   - Place each custom element in `web/<tag-name>/<tag-name>.html` (with optional stylesheet). Component tag names must contain a hyphen.
   - Layouts, server-rendered pages, error views, and display cards (`app-shell`, `home-page`, `user-page`, `route-error`, `metric-card`) require **no `.ts` file**.
   - Create `<tag-name>.ts` (`extends WebUIElement`) **only** when the component handles `@event` bindings, accesses an imperative browser API via `w-ref="{el}"` (`dialogEl.showModal()`, `inputEl.focus()`), performs client `fetch()`, or mutates/receives reactive `@observable` / `@attr` fields (including live `session.update` streaming patches).
   - `<for>` skips unchanged row object references via `Object.is(prevItem, nextItem)` — always replace modified row objects immutably (`this.items = this.items.map(it => it.id === id ? { ...it, done: true } : it)`).

## Light DOM vs. Shadow DOM

- **Shadow DOM (default):** Any component `.html` without a sole top-level `<template>` wrapper renders in Shadow DOM. Styles are scoped (`:host { display: block; }` and native `<slot>` work here; theme across the shadow boundary via inherited CSS custom properties rather than non-Baseline `:host-context()`).
- **Light DOM (explicit):** Wrap layout shells and route pages in a **sole bare top-level `<template>...</template>`**:
  ```html
  <!-- web/app-shell/app-shell.html (Light DOM) -->
  <template>
    <header class="site-header">
      <a class="brand" href="/">My App</a>
      <nav aria-label="Primary navigation">
        <a href="/">Home</a>
        <a href="/users/42">Profile</a>
        <a href="/stream">Stream</a>
        <a href="/stream/defer">Out-of-Order</a>
      </nav>
    </header>
    <main id="main" class="route-surface" tabindex="-1">
      <outlet />
    </main>
  </template>
  ```
- `:host`, `::slotted`, and runtime `<slot>` are compile-time errors in regular Light DOM components; wrap a scriptless Light DOM primitive in `<template w-inline>` (or `<template w-inline="host">`) when you need compile-time static `<slot>` projection without Shadow DOM.

## Document Entry (`index.html`), `<boundary>` Scope & `v3.7.0` Browser Entries

### Critical CSP3 & `<boundary>` Placement Rules

- **Never author `<style nonce="{{cspNonce}}">` inside `index.html`.** WebUI's parser treats authored `<style>` blocks in `index.html` as raw verbatim HTML and does **not** evaluate `{{...}}` attribute bindings on `<style>`, failing `webuiCspMiddleware`'s `style-src-elem 'self' 'nonce-<N>'` policy. Put document-root rules in an external stylesheet (`<link rel="stylesheet" href="/transitions.css">`), and put component styles in paired `<tag>.css` files. `nonce="{{cspNonce}}"` **is** evaluated on `<script>` tags in `index.html`.
- **Light-DOM (`deferrable == true`) vs. Shadow-DOM (`deferrable == false`) `<boundary>` scope (`v3.6.1+`):** Out-of-order deferral (`<fallback>` and boolean `defer`) is supported in any Document TreeScope (Light DOM) HTML parent outside ShadowRoots — including entry `<body>`/`<if>`, Light-DOM `<template>` component templates, and child routes mounted inside a Light-DOM `<outlet />` shell (pass `spans: streamingSpans` to `startStreaming`). Authoring `<fallback>` or `defer` directly or transitively inside a ShadowRoot fails `webui build` with `boundary-not-deferrable`; Shadow-DOM `<boundary>` slots (without `<fallback>` or `defer`) stream sequentially in order.

### Canonical `web/index.html`, `web/streaming.ts`, and `web/index.ts` (`v3.7.0`)

```html
<!-- web/index.html -->
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light dark">
  <base href="/">
  <title>{{title}}</title>
  <link rel="stylesheet" href="/transitions.css">
  <if condition="streaming">
    <script type="module" async src="/streaming.js" nonce="{{cspNonce}}"></script>
  </if>
</head>
<body>
  <route path="/" component="app-shell">
    <route path="" component="home-page" exact />
    <route path="users/:id" component="user-page" error="route-error" exact />
    <route path="stream/defer" component="defer-stream-page" exact />
  </route>
  <script type="module" src="/index.js" nonce="{{cspNonce}}"></script>
</body>
</html>
```

```html
<!-- web/defer-stream-page/defer-stream-page.html (Light DOM routed child) -->
<template>
  <h1>{{pageTitle}}</h1>
  <boundary name="slow-report" defer>
    <fallback><div aria-busy="true">Loading report…</div></fallback>
    <metric-card label="{{slowReport}}"></metric-card>
  </boundary>
</template>
```

```ts
// web/streaming.ts — Early <head> async coordinator entry (streamed pages)
import { startStreaming } from '@microsoft/webui-framework/streaming-runtime.js';
import { streamingSpans } from '@microsoft/webui-framework/streaming/spans.js';
import { streamingStaticHosts } from '@microsoft/webui-framework/streaming/static-hosts.js';
import { streamingStyles } from '@microsoft/webui-framework/streaming/styles.js';

// Omit `spans` if <boundary> is only in entry-document HTML; omit `styles` for
// --css link / external <head> CSS; omit `staticHosts` if no scriptless hosts stream.
startStreaming({
  spans: streamingSpans,
  styles: streamingStyles,
  staticHosts: streamingStaticHosts(() =>
    Promise.all([
      import('@microsoft/webui-framework/styles/style.js'),
      import('@microsoft/webui-framework/static-hosts.js'),
    ]).then(([{ inlineStyles }, { staticHosts }]) => {
      inlineStyles();
      staticHosts();
    }),
  ),
});
```

```ts
// web/index.ts — Parser-deferred end-of-<body> runtime & router entry
import { startRuntime } from '@microsoft/webui-framework/runtime.js';
import { staticHosts } from '@microsoft/webui-framework/static-hosts.js';
import { inlineStyles } from '@microsoft/webui-framework/styles/style.js';
import {
  WebUIRouter,
  navigationCache,
  routeBoundaries,
  viewTransitions,
} from '@microsoft/webui-delivery/router.js';
import { registerAotClient } from '#webui/aot/entry.client.mjs';
import { loadRouteAotClient } from '#webui/aot/routes.client.mjs';
import './app-counter/app-counter.js';

// `registerAotClient` and `loadRouteAotClient` register compiled AOT templates only —
// import eager authored WebUIElement modules explicitly. For route-scoped lazy component
// definitions, define tag-keyed `const loaders = { 'admin-panel': () => import('./admin-panel/admin-panel.js') }`,
// pass `aotRoutes: withRouteLoaders(loadRouteAotClient, loaders)` (`withRouteLoaders` from
// `@microsoft/webui-framework/runtime.js`) to `startRuntime(...)`, and pass `loaders` alongside
// `aotRoutes: loadRouteAotClient` to `router.start(...)`.
// Match `styles` to your `webui build --css` flag (`inlineStyles` for `--css style`,
// `linkStyles` from `styles/link.js` for `--css link`, `moduleStyles` for `--css module`,
// or an array `[inlineStyles, linkStyles]` when per-component `*.link.css` / `*.style.css`
// / `*.module.css` overrides mix strategies), and pass `staticHosts` when routes render
// scriptless components.
startRuntime({
  client: registerAotClient,
  aotRoutes: loadRouteAotClient,
  styles: inlineStyles,
  staticHosts,
});

const router = new WebUIRouter();
router.start({
  aotRoutes: loadRouteAotClient,
  boundaries: routeBoundaries,
  cache: navigationCache(),
  excludePaths: ['/stream'],
  transitions: viewTransitions,
});
```

### Canonical Interactive Island (`WebUIElement`)

```html
<!-- web/app-counter/app-counter.html (Shadow DOM) -->
<p>Count: <output aria-live="polite" aria-atomic="true">{{count}}</output></p>
<button type="button" @click="{increment()}">Increment</button>
```

```ts
// web/app-counter/app-counter.ts
import { WebUIElement, observable } from '@microsoft/webui-framework';

export class AppCounter extends WebUIElement {
  @observable count = 0;

  increment(): void {
    this.count += 1;
  }
}

AppCounter.define('app-counter');
```

## Validate Every Authoring Change

After editing any `.html`, `.css`, or `.ts` file under `web/`, validate both template/AOT client module compilation and TypeScript types before running the Dart server:

```sh
npx --prefix web webui --format json build web --out dist/protocol.bin --modules-out web/.webui --plugin webui --css style
npx --prefix web tsc --noEmit -p web/tsconfig.json
```

Read [references/authoring-cheatsheet.md](references/authoring-cheatsheet.md) for the complete directive grammar, `<if>` truthiness and `<if lazy>` sizing rules, `<for>` immutable row replacement, `@observable` updates, and pre-flight checklist.
