import { audio } from '@kit.AudioKit';
import { AudioTrackConfig, ChannelMediaOptions, Constants, RtcEngine } from '@shengwang/rtc-full';
import { monotonicMs } from './HostPresentation';

// AudioKit must begin capture in the foreground. While dialing, there is no
// RTC connection, custom track or PCM queue. Retain the same system stream
// when the response arrives with the Ability in the background.
export class CallMicrophone {
  private static readonly RATE: number = 16000;
  private static readonly FRAME_BYTES: number = 320; // 10 ms, mono signed 16-bit
  private capturer?: audio.AudioCapturer;
  private target?: RtcEngine;
  private trackId?: number;
  private closed: boolean = false;
  private joined: boolean = false;
  private blocked: boolean = false;
  private sendAfter: number = 0;
  private pending: Promise<boolean>;
  private releasing?: Promise<void>;
  private lastPush: number = 0;
  private awaitingFrame: boolean = true;
  private paused: boolean = false;
  private systemMuted: boolean = false;
  private interruptedStop: boolean = false;
  private restarting: boolean = false;
  private flowing: () => void;
  private interrupted: () => void;

  constructor(canStart: () => boolean, interrupted: () => void, flowing: () => void) {
    this.interrupted = interrupted;
    this.flowing = flowing;
    this.pending = this.open(canStart).catch(() => false);
  }

  get running(): boolean {
    return !this.closed && this.capturer?.state === audio.AudioState.STATE_RUNNING;
  }

  get suspended(): boolean { return this.paused || this.systemMuted; }
  get stalled(): boolean {
    return this.interruptedStop || (this.joined && !this.blocked && !this.suspended &&
      monotonicMs() - Math.max(this.lastPush, this.sendAfter) >= 3000);
  }

  async ready(): Promise<boolean> {
    return await this.pending && this.running;
  }

  private async open(canStart: () => boolean): Promise<boolean> {
    const stream: audio.AudioStreamInfo = {
      channels: audio.AudioChannel.CHANNEL_1,
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE
    };
    const input = await audio.createAudioCapturer({
      streamInfo: stream,
      capturerInfo: { source: audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION, capturerFlags: 0 }
    });
    this.capturer = input;
    if (this.closed || !canStart()) {
      await input.release();
      this.capturer = undefined;
      return false;
    }
    input.on('readData', data => {
      if (input === this.capturer) { this.consume(data); }
    });
    input.on('stateChange', state => {
      if (!this.closed && input === this.capturer &&
          (state === audio.AudioState.STATE_STOPPED || state === audio.AudioState.STATE_PAUSED ||
          state === audio.AudioState.STATE_RELEASED)) {
        this.awaitingFrame = true;
        this.interrupted();
      }
    });
    try {
      input.on('audioInterrupt', event => {
        if (this.closed || input !== this.capturer) { return; }
        const hint = event.hintType;
        // A pause and a mute can overlap. STOP may have no matching end.
        switch (hint) {
          case audio.InterruptHint.INTERRUPT_HINT_PAUSE: this.paused = true; break;
          case audio.InterruptHint.INTERRUPT_HINT_MUTE: this.systemMuted = true; break;
          case audio.InterruptHint.INTERRUPT_HINT_STOP: this.interruptedStop = true; break;
          case audio.InterruptHint.INTERRUPT_HINT_RESUME: this.paused = false; break;
          case audio.InterruptHint.INTERRUPT_HINT_UNMUTE: this.systemMuted = false; break;
          default: return;
        }
        this.awaitingFrame = true;
        if (this.suspended || this.interruptedStop) { this.interrupted(); }
        else { this.sendAfter = monotonicMs() + 300; }
      });
    } catch (_) {} // State and frame progress remain available without focus events.
    await input.start();
    return this.running;
  }

  // Serialize restart with destruction. Keep the same granted stream whenever
  // possible. A replacement needs the original foreground authorization again.
  resume(canStart: () => boolean, canOpen: () => boolean): Promise<boolean> {
    this.awaitingFrame = true;
    this.restarting = true;
    this.pending = this.pending.then(async () => {
      if (this.closed || this.suspended || !canStart()) { return false; }
      const input = this.capturer;
      if (!input || input.state === audio.AudioState.STATE_RELEASED) {
        if (!canOpen()) { return false; }
        this.capturer = undefined;
        this.interruptedStop = false;
        return this.open(() => canOpen() && canStart());
      }
      if (this.running && this.stalled) { await input.stop(); }
      if (this.closed || this.suspended || !canStart()) { return false; }
      this.interruptedStop = false;
      if (!this.running) { await input.start(); }
      return this.running;
    }).catch(() => false).finally(() => {
      this.sendAfter = monotonicMs() + 300;
      this.restarting = false;
    });
    return this.pending;
  }

  attach(engine: RtcEngine, options: ChannelMediaOptions): void {
    if (!this.running || this.trackId !== undefined) { throw new Error('microphone_unavailable'); }
    const settings = new AudioTrackConfig();
    settings.enableLocalPlayback = false;
    const track = engine.createCustomAudioTrack(Constants.AudioTrackType.DIRECT, settings);
    if (!Number.isInteger(track) || track < 0 || track >= 0xffffffff) { throw new Error('audio_track_failed'); }
    this.trackId = track;
    this.target = engine;
    options.publishMicrophoneTrack = false;
    options.publishCustomAudioTrack = true;
    options.publishCustomAudioTrackId = track;
    options.enableAudioRecordingOrPlayout = true;
  }

  connected(): void {
    if (this.closed || this.joined || !this.target) { return; }
    this.joined = true;
    this.sendAfter = monotonicMs() + 300;
  }

  hold(value: boolean): void {
    if (this.blocked === value) { return; }
    this.blocked = value;
    if (!value) { this.sendAfter = monotonicMs() + 300; }
  }

  private consume(data: ArrayBuffer): void {
    // Discard the whole buffer before inspecting its contents. In particular
    // nothing captured while waiting or muted can be replayed on unmute.
    if (!this.joined || this.blocked || this.suspended || this.interruptedStop || this.restarting || !this.running ||
        !this.target || this.trackId === undefined ||
        monotonicMs() < this.sendAfter) { return; }
    const size = CallMicrophone.FRAME_BYTES;
    if (!data.byteLength || data.byteLength % size !== 0) { return; }
    for (let offset = 0; offset < data.byteLength; offset += size) {
      try {
        const frame = data.byteLength === size ? data : data.slice(offset, offset + size);
        if (this.target.pushExternalAudioFrame(frame, 0, CallMicrophone.RATE, 1, 2, this.trackId) !== 0) {
          return;
        }
      } catch (_) { return; }
    }
    // A successful live push, including a silent frame, is the progress signal.
    this.lastPush = monotonicMs();
    if (this.awaitingFrame) {
      this.awaitingFrame = false;
      this.flowing();
    }
  }

  detach(engine: RtcEngine): number {
    this.target = undefined;
    const track = this.trackId;
    this.trackId = undefined;
    return track === undefined ? 0 : engine.destroyCustomAudioTrack(track);
  }

  close(): Promise<void> {
    this.closed = true;
    this.target = undefined;
    if (!this.releasing) { this.releasing = this.release(); }
    return this.releasing;
  }

  private async release(): Promise<void> {
    await this.pending;
    const input = this.capturer;
    if (!input) { return; }
    this.capturer = undefined;
    try { input.off('readData'); } catch (_) {}
    try { input.off('audioInterrupt'); } catch (_) {}
    try { input.off('stateChange'); } catch (_) {}
    try {
      if (input.state === audio.AudioState.STATE_RUNNING) { await input.stop(); }
    } catch (_) {} // Release is authoritative even if a call already stopped it.
    if (input.state !== audio.AudioState.STATE_RELEASED) { await input.release(); }
  }
}
