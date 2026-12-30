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
import './telemetry-feed/telemetry-feed.js';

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
