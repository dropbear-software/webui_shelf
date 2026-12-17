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

const EXCLUDE_PATHS = ['/stream', '/stream/live', '/stream/defer'];
const isStreamingOrExcluded =
  document.querySelector('meta[name="webui-streaming"][content="1"]') !==
    null ||
  EXCLUDE_PATHS.some(
    (path) =>
      window.location.pathname === path ||
      window.location.pathname.startsWith(`${path}/`),
  );

if (!isStreamingOrExcluded) {
  const router = new WebUIRouter();
  router.start({
    boundaries: routeBoundaries,
    cache: navigationCache(),
    excludePaths: EXCLUDE_PATHS,
    transitions: viewTransitions,
  });
}
