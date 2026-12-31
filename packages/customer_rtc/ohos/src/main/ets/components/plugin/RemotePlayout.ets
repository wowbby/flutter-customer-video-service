import { Constants } from '@shengwang/rtc-full';

// One instance per selected peer. Packet loss, silence and a muted peer are
// not evidence of broken playout. Retry only a confirmed local failure.
export class RemotePlayout {
  private timer?: number;
  private paused: boolean = false;
  private muted: boolean = false;
  private failed: boolean = false;
  private unsubscribed: boolean = false;
  private retried: boolean = false;
  private readonly repair: () => boolean;

  constructor(repair: () => boolean) { this.repair = repair; }

  subscription(state: Constants.StreamSubscribeState): void {
    if (state === Constants.StreamSubscribeState.SUBSCRIBED) {
      this.unsubscribed = false;
      if (!this.failed) { this.cancel(); }
    } else if (state === Constants.StreamSubscribeState.NO_SUBSCRIBED && !this.muted) {
      this.unsubscribed = true;
      this.schedule();
    }
  }

  stream(state: Constants.RemoteAudioStreamState, reason: Constants.RemoteAudioStreamReason): void {
    const decoded = state === Constants.RemoteAudioStreamState.DECODING;
    if (decoded || reason === Constants.RemoteAudioStreamReason.REMOTE_MUTED ||
        reason === Constants.RemoteAudioStreamReason.REMOTE_OFFLINE) {
      this.cancel();
      this.muted = !decoded;
      this.failed = false;
      this.unsubscribed = false;
      this.retried = false;
      return;
    }
    if (reason === Constants.RemoteAudioStreamReason.REMOTE_UNMUTED) { this.muted = false; }
    if (this.muted) { return; }
    if (state === Constants.RemoteAudioStreamState.FAILED ||
        (state === Constants.RemoteAudioStreamState.STOPPED && reason === Constants.RemoteAudioStreamReason.LOCAL_MUTED)) {
      this.failed = true;
      this.schedule();
    }
  }

  pause(): void {
    this.paused = true;
    this.cancel();
  }

  resume(): void {
    this.paused = false;
    this.schedule();
  }

  private cancel(): void {
    if (this.timer !== undefined) { clearTimeout(this.timer); }
    this.timer = undefined;
  }

  private schedule(): void {
    if (this.paused || this.muted || this.retried || this.timer !== undefined || (!this.failed && !this.unsubscribed)) { return; }
    const task = setTimeout(() => {
      if (this.timer !== task) { return; }
      this.timer = undefined;
      this.retried = this.repair();
    }, 600);
    this.timer = task;
  }
}
