import { startStreaming } from '@microsoft/webui-framework/streaming-runtime.js';
import { streamingSpans } from '@microsoft/webui-framework/streaming/spans.js';
import { streamingStaticHosts } from '@microsoft/webui-framework/streaming/static-hosts.js';
import { streamingStyles } from '@microsoft/webui-framework/streaming/styles.js';

startStreaming({
  spans: streamingSpans,
  styles: streamingStyles,
  staticHosts: streamingStaticHosts(() =>
    import('@microsoft/webui-framework/static-hosts.js').then((m) =>
      m.staticHosts(),
    ),
  ),
});
