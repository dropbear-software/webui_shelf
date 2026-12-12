declare module '@microsoft/webui-framework' {
  export class WebUIElement extends HTMLElement {
    readonly $hydratedFromSSR: boolean;
    static define(tagName: string): void;
    protected connectedCallback(): void;
    protected disconnectedCallback(): void;
    protected hydratedCallback(): void;
  }

  export function observable(target: object, propertyKey: string | symbol): void;

  export interface AttrOptions {
    attribute?: string;
    mode?: 'reflect' | 'boolean' | 'fromView';
  }
  export function attr(target: object, propertyKey: string | symbol): void;
  export function attr(
    options: AttrOptions,
  ): (target: object, propertyKey: string | symbol) => void;
}

declare module '@microsoft/webui-framework/runtime.js' {
  export function startRuntime(): void;
}

declare module '@microsoft/webui-framework/streaming.js' {}

declare module '@microsoft/webui-delivery/router.js' {
  export interface CacheConfig {
    staleTime?: number;
    gcTime?: number;
    maxEntries?: number;
    maxBytes?: number;
  }

  export interface NavigationCache {
    clear(): void;
    invalidate(path?: string): void;
    invalidateTags(tags: string[]): void;
  }

  export interface RouteBoundaries {
    readonly pending: unknown;
    readonly error: unknown;
    readonly create: () => unknown;
  }

  export interface RouteTransitions {
    supported(): boolean;
    install(): () => void;
    startViewTransition(commit: () => void | Promise<void>): unknown;
  }

  export interface RouterConfig {
    loaders?: Record<string, () => Promise<unknown>>;
    timeoutMs?: number;
    boundaries?: RouteBoundaries;
    transitions?: RouteTransitions;
    templateEndpoint?: string;
    excludePaths?: string[];
    ssrFresh?: boolean;
    cache?: NavigationCache;
  }

  export class WebUIRouter {
    readonly activeComponent: string;
    readonly activeParams: Record<string, string>;
    start(config?: RouterConfig): void;
    navigate(path: string): void;
    back(): void;
    invalidate(path?: string): void;
    invalidateTags(tags: string[]): void;
    ensureLoaded(...tags: string[]): Promise<void>;
    gc(): void;
    destroy(): void;
  }

  export function navigationCache(config?: CacheConfig): NavigationCache;
  export const routeBoundaries: RouteBoundaries;
  export const viewTransitions: RouteTransitions;
}
