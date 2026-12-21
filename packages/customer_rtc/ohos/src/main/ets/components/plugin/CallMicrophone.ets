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
  private failures: number = 0;
  private failed: () => void;
  private interrupted: () => void;

  constructor(canStart: () => boolean, interrupted: () => void, failed: () => void) {
    this.interrupted = interrupted;
    this.failed = failed;
    this.pending = this.open(canStart).catch(() => false);
  }

  get running(): boolean {
    return !this.closed && this.capturer?.state === audio.AudioState.STATE_RUNNING;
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
    if (this.closed || !canStart()) { return false; }
    input.on('readData', this.consume);
    input.on('stateChange', state => {
      if (!this.closed && (state === audio.AudioState.STATE_STOPPED || state === audio.AudioState.STATE_PAUSED ||
          state === audio.AudioState.STATE_RELEASED)) {
        this.hold(true);
        this.interrupted();
      }
    });
    await input.start();
    return this.running;
  }

  // A phone interruption can suspend the system stream rather than just
  // muting its samples. Serialize any restart with destruction of this lease.
  resume(): Promise<boolean> {
    this.pending = this.pending.then(async () => {
      if (!this.closed && this.capturer && !this.running) { await this.capturer.start(); }
      return this.running;
    }).catch(() => false);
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

  private consume = (data: ArrayBuffer): void => {
    // Discard the whole buffer before inspecting its contents. In particular
    // nothing captured while waiting or muted can be replayed on unmute.
    if (this.closed || !this.joined || this.blocked || !this.target || this.trackId === undefined ||
        monotonicMs() < this.sendAfter) { return; }
    const size = CallMicrophone.FRAME_BYTES;
    if (!data.byteLength || data.byteLength % size !== 0) { this.rejectFrame(); return; }
    for (let offset = 0; offset < data.byteLength; offset += size) {
      try {
        const frame = data.byteLength === size ? data : data.slice(offset, offset + size);
        if (this.target.pushExternalAudioFrame(frame, 0, CallMicrophone.RATE, 1, 2, this.trackId) !== 0) {
          this.rejectFrame();
          return;
        }
        this.failures = 0;
      } catch (_) { this.rejectFrame(); return; }
    }
  };

  private rejectFrame(): void {
    if (++this.failures >= 10) {
      this.hold(true);
      this.failed();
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
    try { input.off('readData', this.consume); } catch (_) {}
    try { input.off('stateChange'); } catch (_) {}
    try {
      if (input.state === audio.AudioState.STATE_RUNNING) { await input.stop(); }
    } catch (_) {} // Release is authoritative even if a call already stopped it.
    if (input.state !== audio.AudioState.STATE_RELEASED) { await input.release(); }
  }
}
