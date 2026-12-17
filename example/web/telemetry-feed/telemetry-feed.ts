import { WebUIElement, observable } from '@microsoft/webui-framework';

export class TelemetryFeed extends WebUIElement {
  @observable reading = '';
}

TelemetryFeed.define('telemetry-feed');
