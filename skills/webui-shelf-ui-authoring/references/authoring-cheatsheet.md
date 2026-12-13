# WebUI Template, Directive, & Component Cheatsheet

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

## 2. `<if>` Truthiness & Lazy Regions

Unlike JavaScript, **empty arrays `[]` and empty objects `{}` are falsy** in WebUI on both the Rust server and browser runtime:

| Value | Truthy? |
| --- | --- |
| `true`, non-zero number, non-empty string (including `"false"` and `"0"`) | **Yes** |
| Non-empty array `[1]` or non-empty object `{"a": 1}` | **Yes** |
| `false`, `0`, `""`, `null`, missing key, `[]`, `{}` | **No** |

- **Supported operators in `condition`:** `path`, `!path`, `==`, `!=`, `<`, `<=`, `>`, `>=`, `&&` (alone), `||` (alone).
- **Deferred `<if lazy>` packs:** `<if condition="showDetails" lazy>` defers template/style payloads into `_webui/packs/<owner>.<hash>.json` (served as immutable by `createWebUIStaticHandler`) and requires importing `@microsoft/webui-framework/lazy.js` in the browser entry.

## 3. `<for>` Repeats & Child Component Scope

```html
<ul>
  <for each="item in items" key="id">
    <li>
      <item-row item-id="{{item.id}}" label="{{item.label}}"></item-row>
    </li>
  </for>
</ul>
```

- Always provide a stable `key` property name (`key="id"`).
- **Child custom elements inside `<for>` do NOT inherit loop variables implicitly** — pass needed fields explicitly as attributes on the child element (`label="{{item.label}}"`).
- **Never place `<boundary>` inside a `<for>` body** (rejected with `boundary-in-repeat`). Wrap the entire `<for>` inside one `<boundary>` instead.

## 4. `<route>` & `<outlet />` Rules

- Child `<route path="...">` paths inside a parent `<route>` are **relative** (no leading `/`: `""`, `"users/:id"`).
- Add `exact` on every leaf `<route>` (routes without `<outlet />`); **omit** `exact` on parent routes that render `<outlet />`.
- Query parameters are **deny-by-default**: declare `query="tab,filter"` on `<route>` and `@attr tab = ''` on the component to receive `?tab=...`.
- `pending="loading-card"` (>150 ms threshold) and `error="route-error"` are validated at build time and require `boundaries: routeBoundaries` in `router.start(...)`.
- **Streaming route rule:** Never nest a `<boundary>`-bearing route inside a boundary-free `<outlet />` parent shell; declare streaming routes as top-level spanning routes (`<route path="/stream" component="stream-page" exact />`) and add `excludePaths: ['/stream']` to `router.start(...)`.

## 5. `WebUIElement` Reactivity & Lifecycle

- **tsconfig requirements:** `"experimentalDecorators": true` and `"useDefineForClassFields": false`.
- **Constructors:** Never touch host DOM attributes or children in `constructor()`. Perform imperative `w-ref` setup in `protected override hydratedCallback(): void`.
- **Skip duplicate initial client fetches:** Check `if (this.$hydratedFromSSR) return;` for island-level mount fetches when initial data was already rendered by the Dart server.
- **Array & object updates:** `@observable` tracks property assignment, not deep in-place mutation. Reassign after mutating (`this.items = [...this.items];`).
- **Boolean `@attr`:** Use `@attr({ mode: 'boolean' }) disabled = false;` (never string `"false"`).
- **Change callbacks:** `<prop>Changed(oldValue, newValue)` runs once after refs wire for initial state (`oldValue === undefined`) and synchronously on subsequent assignments.

## 6. Pre-Flight Checklist

- [ ] Every `{{binding}}`, `<if>`, and `<for>` path in initial render templates is present in the Dart `RenderState` / `partialState` map (the Rust renderer does not execute TypeScript field initializers).
- [ ] Zero `createElement`, `innerHTML`, `appendChild`, `.style.*`, `classList`, or `element.animate()` calls in `.ts`.
- [ ] Only interactive components have `.ts` files; static layouts/pages/cards are `.html` + `.css` only.
- [ ] `index.html` has zero `<style nonce="{{...}}">` blocks (document-level `::view-transition-*` rules use `<link rel="stylesheet">`).
- [ ] `prefers-reduced-motion: reduce` disables or shortens animations wherever motion is defined.
- [ ] `webui --format json build` exits `0` with zero diagnostics.
