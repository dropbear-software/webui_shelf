import { startRuntime } from '@microsoft/webui-framework/runtime.js';
import { staticHosts } from '@microsoft/webui-framework/static-hosts.js';
import { inlineStyles } from '@microsoft/webui-framework/styles/style.js';
import {
  WebUIRouter,
  navigationCache,
  routeBoundaries,
  viewTransitions,
} from '@microsoft/webui-delivery/router.js';
import './app-counter/app-counter.js';
import './telemetry-feed/telemetry-feed.js';

startRuntime({
  styles: inlineStyles,
  staticHosts,
});

const router = new WebUIRouter();
router.start({
  boundaries: routeBoundaries,
  cache: navigationCache(),
  excludePaths: ['/stream', '/stream/live', '/stream/defer'],
  transitions: viewTransitions,
});
