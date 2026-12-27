# WebUI `v3.6.2` Template, Directive, & Component Cheatsheet

## 1. Bindings & Attributes

| Syntax | Purpose | Example |
| --- | --- | --- |
| `{{path.to.val}}` | HTML-escaped text or attribute value (path lookup only) | `<h1>{{user.name}}</h1>` |
| `{{{trustedHtml}}}` | Unescaped raw HTML (trusted server markup only) | `<div>{{{renderedMarkdown}}}</div>` |
| `?attr="{{bool}}"` | Boolean attribute presence (`true` adds `attr`, `false` omits it) | `<button ?disabled="{{isSaving}}">Save</button>` |
| `aria-*="{{bool}}"` | Literal `"true"` / `"false"` ARIA string value (do **not** prefix with `?`) | `<button aria-pressed="{{isActive}}">Pin</button>` |
| `@event="{call($event)}"` | Event listener invoking a `WebUIElement` method | `<button @click="{save()}">Save</button>` |
| `w-ref="{fieldEl}"` | Braced element reference assigned before `hydratedCallback()` | `<dialog w-ref="{dialogEl}" @close="{onClose()}">` |

### Unsupported Expressions (Compile Errors)

- **No ternaries:** `{{ok ? 'Yes' : 'No'}}` is invalid — use `<if condition="ok">` / `<if condition="!ok">` or precompute on the Dart server.
- **No function calls or arithmetic in `{{...}}`:** `{{formatDate(d)}}` and `{{index + 1}}` are invalid in text bindings — precompute in Dart state or update an `@observable`.
- **No mixed `&&` and `||` or parentheses `(...)` in `<if condition="...">`:** Split mixed logic into nested `<if>` elements; at most 5 logical operators per condition.
- **Non-braced `w-ref="el"` fails the build:** Always write `w-ref="{el}"`.

## 2. `<if>` Truthiness, Coarse `<if lazy>` Regions & `<template w-inline>`

Unlike JavaScript, **empty arrays `[]` and empty objects `{}` are falsy** in WebUI on both the Rust server and browser runtime:

| Value | Truthy? |
| --- | --- |
| `true`, non-zero number, non-empty string (including `"false"` and `"0"`) | **Yes** |
| Non-empty array `[1]` or non-empty object `{"a": 1}` | **Yes** |
| `false`, `0`, `""`, `null`, missing key, `[]`, `{}` | **No** |

- **Supported operators in `condition`:** `path`, `!path`, `==`, `!=`, `<`, `<=`, `>`, `>=`, `&&` (alone), `||` (alone).
- **Demand-loaded `<if lazy>` packs & boundary sizing (`v3.6.2`):** Bare `<if condition="showDetails" lazy>` is demand-loaded (`lazy="intent"` warms on interaction; `$prefetch(path?)` or `prefetchLazy(...)` warms selectively) and emits `_webui/packs/<owner>.<16-lower-hex>.json` plus deduplicated `_webui/packs/shared.<16-lower-hex>.json` packs (both served as immutable by `createWebUIStaticHandler`, while bundler-only `lazy.webui.js` and `lazy.<owner>.webui.js` sidecars are blocked with `404`). Place one `<if lazy>` at coarse-grained boundaries (`>= 1-2 KiB` gz, consolidating sibling notices/modals under one wrapper within the 5-logical-operator limit), avoid same-action nested `<if lazy>` waterfalls, keep SSR-initially-`true` regions inline, and never statically value-import `<if lazy>`-only components from eager modules (`lazy-static-import-defeat`).
- **Compile-time Light DOM `<slot>` (`<template w-inline>`):** Wrap a scriptless Light DOM primitive in `<template w-inline>` (or `<template w-inline="host">`) to project static `<slot>` / `<slot name="...">` children at build time with zero Shadow DOM or custom-element registration.

## 3. `<for>` Repeats, Keys & `Object.is` Row Identity

```html
<ul>
  <for each="item in items" key="{{item.id}}">
    <li>
      <item-row item-id="{{item.id}}" label="{{item.label}}"></item-row>
    </li>
  </for>
</ul>
```

- Always provide a stable unique key (`key="{{item.id}}"` or property name `key="id"`).
- **Immutable row replacement:** `<for>` skips re-evaluating rows when `Object.is(prevItem, nextItem)` is `true`. Never mutate `item.done = true` in place before `this.items = [...this.items]`; replace the changed row object (`this.items = this.items.map(it => it.id === id ? { ...it, done: true } : it)`).
- **Child custom elements inside `<for>` do NOT inherit loop variables implicitly** — pass needed fields explicitly as attributes on the child element (`label="{{item.label}}"`).
- **Never place `<boundary>` inside a `<for>` body** (rejected with `boundary-in-repeat`). Wrap the entire `<for>` inside one `<boundary>` instead.

## 4. `<route>`, `<outlet />` & `<boundary>` Scope Rules

- Child `<route path="...">` paths inside a parent `<route>` are **relative** (no leading `/`: `""`, `"users/:id"`, `"stream/defer"`). Every `<route>` requires `component="..."`.
- Add `exact` on every leaf `<route>` (routes without `<outlet />`); **omit** `exact` on parent routes that render `<outlet />`.
- Query parameters are **deny-by-default**: declare `query="tab,filter"` on `<route>` and `@attr tab = ''` on the component to receive `?tab=...`.
- `pending="loading-card"` (>150 ms threshold) and `error="route-error"` are validated at build time and require `boundaries: routeBoundaries` in `router.start(...)`.
- **Light-DOM vs. Shadow-DOM `<boundary>` streaming (`v3.6.2`):** Any `<boundary>` inside a Document TreeScope (Light DOM) HTML parent — entry-document HTML (`<body>` / `<if>`), Light-DOM `<template>` component templates, and child routes mounted inside a Light-DOM `<outlet />` shell — has `boundary.deferrable == true` and supports `<fallback>` and `defer` out-of-order DPU `<template for="wb{id}">` patches (pass `spans: streamingSpans` to `startStreaming`). Enclosing Light-DOM `<app-shell>` layouts hydrate immediately on Chunk 1, and `WebUIRouter` adopts streamed `window.__webui.chain` so outbound links soft-navigate once `webui:streaming:terminal` settles (keep streaming URL prefixes in `excludePaths: ['/stream']` so inbound clicks perform direct streaming document navigations). Only ShadowRoot-enclosed `<boundary>` slots have `boundary.deferrable == false` (where `<fallback>` and `defer` fail `webui build` with `boundary-not-deferrable`, and `webui_shelf` auto-downgrades deferred `BoundaryResolution` variants to inline cursor commits).

## 5. Per-Component CSS Overrides, `WebUIElement` Reactivity & Runtime Opt-Ins

- **Per-component CSS delivery overrides (`v3.6.1+`):** Keep at most one stylesheet per component: `<tag>.css` (inherits build `--css`), `<tag>.link.css` (`link`), `<tag>.style.css` (`style`), or `<tag>.module.css` (`module`; requires `allowCssModuleDataUris: true` on `WebUICspConfig`). When mixing strategies, pass an array of only the needed installers to `startRuntime({ styles: [inlineStyles, linkStyles] })`.
- **tsconfig requirements:** `"experimentalDecorators": true` and `"useDefineForClassFields": false` (no `"paths"` stubs needed when `@microsoft/webui-framework@3.6.2` and `@microsoft/webui-delivery@3.6.2` are installed in `web/package.json`).
- **Opt-in runtime capabilities:** Pass explicit capabilities to `startRuntime({ styles: inlineStyles, staticHosts })` (`@microsoft/webui-framework/runtime.js`, `styles/style.js`, `static-hosts.js`) and `startStreaming({ spans: streamingSpans, styles: streamingStyles, staticHosts: streamingStaticHosts(...) })` (`@microsoft/webui-framework/streaming-runtime.js`). When boundaries stream styled Shadow DOM scriptless hosts before `index.js` runs, invoke your matching CSS engine (`inlineStyles()` / `linkStyles()` / `moduleStyles()`) inside the `streamingStaticHosts(...)` loader before calling `staticHosts()`.
- **Constructors & SSR guard:** Never touch host DOM attributes or children in `constructor()`. Perform imperative `w-ref` setup in `protected override hydratedCallback(): void`, and check `if (this.$hydratedFromSSR) return;` before client mount fetches when initial data was rendered by Dart.
- **Boolean `@attr` & change callbacks:** Use `@attr({ mode: 'boolean' }) disabled = false;` (never string `"false"`). `<prop>Changed(oldValue, newValue)` runs once after refs wire (`oldValue === undefined`) and synchronously on subsequent assignments.

## 6. Pre-Flight Checklist

- [ ] Every `{{binding}}`, `<if>`, and `<for>` path in initial render templates is present in the Dart `RenderState` / `partialState` map (the Rust renderer does not execute TypeScript field initializers).
- [ ] Zero `createElement`, `innerHTML`, `appendChild`, `.style.*`, `classList`, or `element.animate()` calls in `.ts`.
- [ ] Only interactive or live-streamed reactive components have `.ts` files; static layouts/pages/cards are `.html` + `.css` only (at most one stylesheet file per component).
- [ ] `index.html` has zero `<style nonce="{{...}}">` blocks (document-level rules use `<link rel="stylesheet">`).
- [ ] `<fallback>` and `defer` on `<boundary>` appear only in Document TreeScope (Light DOM) HTML parents — never inside ShadowRoots.
- [ ] `prefers-reduced-motion: reduce` disables or shortens animations wherever motion is defined.
- [ ] `webui --format json build` and `tsc --noEmit` both exit `0` with zero diagnostics.
