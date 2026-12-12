import { startRuntime } from '@microsoft/webui-framework/runtime.js';
import {
  WebUIRouter,
  navigationCache,
  routeBoundaries,
  viewTransitions,
} from '@microsoft/webui-delivery/router.js';
import './app-counter/app-counter.js';

startRuntime();

const router = new WebUIRouter();
router.start({
  boundaries: routeBoundaries,
  cache: navigationCache(),
  excludePaths: ['/stream'],
  transitions: viewTransitions,
});
