import { audio } from '@kit.AudioKit';

function routeOf(type: audio.DeviceType): string {
  switch (type) {
    case audio.DeviceType.SPEAKER: return 'speaker';
    case audio.DeviceType.EARPIECE: return 'earpiece';
    case audio.DeviceType.WIRED_HEADPHONES:
    case audio.DeviceType.WIRED_HEADSET:
    case audio.DeviceType.USB_HEADSET: return 'wired';
    case audio.DeviceType.BLUETOOTH_A2DP:
    case audio.DeviceType.BLUETOOTH_SCO: return 'bluetooth';
    default: return 'other';
  }
}

export function isHeadset(route: string): boolean {
  return route === 'wired' || route === 'bluetooth';
}

// The renderer can be absent between stopping ringback and starting RTC.
// Never infer an active route from the connected-device inventory alone.
export class CallAudioOutput {
  private listener?: () => void;

  builtInOnly(): boolean {
    try {
      const outputs = audio.getAudioManager().getRoutingManager().getDevicesSync(audio.DeviceFlag.OUTPUT_DEVICES_FLAG);
      return outputs.length > 0 && outputs.every(device =>
        device.deviceType === audio.DeviceType.SPEAKER || device.deviceType === audio.DeviceType.EARPIECE);
    } catch (_) { return false; }
  }

  private preferred(usage: audio.StreamUsage): string {
    try {
      const outputs = audio.getAudioManager().getRoutingManager()
        .getPreferredOutputDeviceForRendererInfoSync({ usage, rendererFlags: 0 });
      return outputs.length === 1 ? routeOf(outputs[0].deviceType) : '';
    } catch (_) { return ''; }
  }

  read(sample?: audio.AudioRendererChangeInfoArray): string {
    const routes = new Set<string>();
    try {
      const streams = sample ?? audio.getAudioManager().getStreamManager().getCurrentAudioRendererInfoArraySync();
      for (const stream of streams) {
        if (stream.rendererInfo.usage !== audio.StreamUsage.STREAM_USAGE_VOICE_COMMUNICATION &&
            stream.rendererInfo.usage !== audio.StreamUsage.STREAM_USAGE_VIDEO_COMMUNICATION) { continue; }
        for (const device of stream.deviceDescriptors) { routes.add(routeOf(device.deviceType)); }
      }
    } catch (_) { /* Some systems expose only the routing manager during startup. */ }
    if (routes.size === 1) { return Array.from(routes)[0]; }

    const voice = this.preferred(audio.StreamUsage.STREAM_USAGE_VOICE_COMMUNICATION);
    const video = this.preferred(audio.StreamUsage.STREAM_USAGE_VIDEO_COMMUNICATION);
    for (const route of [voice, video]) {
      if (isHeadset(route) && (!routes.size || routes.has(route))) { return route; }
    }
    // The 4.4.2 SDK also observes the music preference. Use it only for an
    // accessory when no call renderer exists, never for a built-in selection.
    if (!routes.size) {
      const media = this.preferred(audio.StreamUsage.STREAM_USAGE_MUSIC);
      if (isHeadset(media)) { return media; }
    }
    // A preference is not confirmation of a requested speaker/earpiece change.
    return '';
  }

  // Recheck immediately before the OS request. A rejected call can fall
  // back to the SDK, but an ambiguous or external output must be left alone.
  async correctBuiltIn(speaker: boolean): Promise<void> {
    if (this.read() !== (speaker ? 'earpiece' : 'speaker') || !this.builtInOnly()) { return; }
    await audio.getAudioManager().getRoutingManager()
      .setCommunicationDevice(audio.CommunicationDeviceType.SPEAKER, speaker);
  }

  observe(changed: () => void): void {
    this.stop();
    this.listener = changed;
    try { audio.getAudioManager().getRoutingManager().on('deviceChange', audio.DeviceFlag.OUTPUT_DEVICES_FLAG, changed); }
    catch (_) { /* Periodic RTC statistics also trigger observation. */ }
    try { audio.getAudioManager().getStreamManager().on('audioRendererChange', changed); } catch (_) {}
  }

  stop(): void {
    const changed = this.listener;
    if (!changed) { return; }
    this.listener = undefined;
    try { audio.getAudioManager().getRoutingManager().off('deviceChange', changed); } catch (_) {}
    try { audio.getAudioManager().getStreamManager().off('audioRendererChange', changed); } catch (_) {}
  }
}
