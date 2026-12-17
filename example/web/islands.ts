import { startRuntime } from '@microsoft/webui-framework/runtime.js';
import { staticHosts } from '@microsoft/webui-framework/static-hosts.js';
import { inlineStyles } from '@microsoft/webui-framework/styles/style.js';
import './app-counter/app-counter.js';
import './telemetry-feed/telemetry-feed.js';

startRuntime({
  styles: inlineStyles,
  staticHosts,
});
