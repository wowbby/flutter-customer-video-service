import { AbilityAware, AbilityPluginBinding, Any, FlutterManager, EventChannel, EventSink, FlutterPlugin,
  FlutterPluginBinding, MethodCall, MethodCallHandler, MethodChannel, MethodResult, StreamHandler } from '@ohos/flutter_ohos';
import { abilityAccessCtrl, ApplicationStateChangeCallback, common, Permissions } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { audio } from '@kit.AudioKit';
import { HostDelegate, HostSnapshot, CustomerRtcHost, monotonicMs } from './HostPresentation';
import { CameraCapturerConfiguration, CaptureFormat, VideoEncoderConfiguration, VideoDimensions, ChannelMediaOptions, Constants, IRtcEngineEventHandler, LogConfig, RtcEngine,
  RtcEngineConfig, VideoCanvas } from '@shengwang/rtc-full';
import { CustomerVideoFactory, CustomerVideoView, VideoViewOwner } from './CustomerViews';
import { DEBUG } from '../../../../../BuildProfile';
import { CallWindowBars } from './CallWindowBars';
import { SystemCallMonitor } from './SystemCallMonitor';
import { CleanupPolicy } from './CleanupPolicy';
import { VoipAudioTask } from './VoipAudioTask';
import { CallMicrophone } from './CallMicrophone';
import { RemotePlayout } from './RemotePlayout';
import { CallAudioOutput, isHeadset } from './CallAudioOutput';

class RtcOperationError extends Error {
  readonly sdkCode: number;
  constructor(code: number) { super('Native RTC operation failed'); this.sdkCode = code; }
}

/** One native engine per active session. Views never own the engine or leave the channel. */
export default class CustomerRtcPlugin implements FlutterPlugin, MethodCallHandler, StreamHandler, AbilityAware, VideoViewOwner, HostDelegate {
  // Agora's destroy is process-global and asynchronous. Keep the lease until
  // it fulfills, even when Flutter has already constructed the next plugin.
  private static owner: CustomerRtcPlugin | null = null;
  private static releaseUnconfirmed: boolean = false;
  private releaseLease(confirmed: boolean): void {
    if (CustomerRtcPlugin.owner === this) {
      CustomerRtcPlugin.releaseUnconfirmed = !confirmed;
      CustomerRtcPlugin.owner = null;
    }
  }
  private channel: MethodChannel | null = null;
  private events: EventChannel | null = null;
  private sink: EventSink | null = null;
  private context: common.UIAbilityContext | null = null;
  private engine: RtcEngine | null = null;
  private session: string | null = null;
  private pending: MethodResult | null = null;
  private generation: number = 0;
  private remoteUid: number = 0;
  private expectedPeerUid: number = 0;
  private playout?: RemotePlayout;
  private output: CallAudioOutput = new CallAudioOutput();
  private lastAudioRoute: string = '';
  private awaitingRenderer: boolean = false;
  private routeCheckEpoch: number = 0;
  private routeTimer?: number;
  private phone: SystemCallMonitor = new SystemCallMonitor();
  private phoneEndedId: string = '';
  private pendingPhoneEnd: string = '';
  private phoneRang: boolean = false;
  private audioRestorePending: boolean = false;
  private audioAppBackground: boolean = false;
  private audioAppContext?: common.ApplicationContext;
  // Flutter-only hosts need this even when they do not wire CustomerRtcHost.
  private audioLifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => { this.audioAppBackground = true; },
    onApplicationForeground: () => {
      this.audioAppBackground = false;
      this.resumePhoneAudio();
    }
  };
  private captureInterrupted: boolean = false;
  private captureCheck?: number;
  private nextCaptureRetry: number = 0;
  private sdkRestartAfter: number = 0;
  private sdkRestarted: boolean = false;
  private sdkStatsStarted: boolean = false;
  private userMuted: boolean = false;
  private userCamera: boolean = true;
  private previewStopped: boolean = false;
  private voiceTask?: VoipAudioTask;
  private microphone?: CallMicrophone;
  private deferredVideo: boolean = false;
  private restoringCapture: boolean = false;
  private retiredWaitingId: string = '';
  private pendingAudioVisibility: string = '';
  private userSpeaker: boolean = true;
  private host: CustomerRtcHost = CustomerRtcHost.shared;
  private cleanup: Promise<string> | null = null;
  private cleanupSession: string | null = null;
  private lastReleasedId: string | null = null;
  private lastReleaseStatus: string = 'released';
  private cleanupFailed: boolean = false;
  private videos: Map<number, CustomerVideoView> = new Map();

  private callBars: CallWindowBars = new CallWindowBars();
  private stopWindowObserver?: () => void;
  getUniqueClassName(): string { return 'CustomerRtcPlugin'; }
  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.host.connect(this);
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'customer_rtc');
    this.channel.setMethodCallHandler(this);
    this.events = new EventChannel(binding.getBinaryMessenger(), 'customer_rtc/events');
    this.events.setStreamHandler(this);
    binding.getPlatformViewRegistry().registerViewFactory('customer_rtc/video', new CustomerVideoFactory(this));
  }
  onAttachedToAbility(binding: AbilityPluginBinding): void {
    const ability = binding.getAbility();
    this.context = ability.context;
    if (!this.audioAppContext) {
      try {
        const app = ability.context.getApplicationContext();
        app.on('applicationStateChange', this.audioLifecycle);
        this.audioAppContext = app;
      } catch (_) {} // An explicitly wired native host also supplies visibility.
    }
    this.stopWindowObserver?.();
    this.stopWindowObserver = this.host.observeFullscreen((full: boolean, presenter?: window.Window) => {
      if (full) {
        try {
          const stage = FlutterManager.getInstance().getWindowStage(ability);
          if (stage) { this.callBars.show(stage.getMainWindowSync(), presenter); }
        } catch (_) { /* The window stage can disappear during Ability teardown. */ }
      } else { this.callBars.show(); }
    });
  }
  onDetachedFromAbility(): void {
    this.stopWindowObserver?.();
    this.stopWindowObserver = undefined;
    this.callBars.show();
    this.context = null;
    // Permission results belong to the detached Ability. Established engines survive host handoff.
    if ((this.pending !== null || this.microphone) && this.engine === null) {
      this.stopSession().catch(() => {});
    }
  }
  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(null);
    this.events?.setStreamHandler(null);
    this.sink = null;
    this.stopWindowObserver?.();
    this.stopWindowObserver = undefined;
    this.callBars.show();
    try { this.audioAppContext?.off('applicationStateChange', this.audioLifecycle); } catch (_) {}
    this.audioAppContext = undefined;
    this.phone.stop();
    this.host.disconnect(this);
    this.stopSession().catch(() => {});
    this.videos.clear();
  }
  onListen(args: Any, events: EventSink): void {
    this.sink = events;
    if (this.pendingPhoneEnd) { this.sendPhoneEnd(this.pendingPhoneEnd); }
    this.host.replayBackground();
    if (this.session && this.pendingAudioVisibility) { this.audioVisibility(this.session, this.pendingAudioVisibility); }
  }
  onCancel(args: Any): void { this.sink = null; }
  emit(event: Map<string, Object>): void { this.sink?.success(event); }
  private rtcEvent(id: string, generation: number, type: string, extra?: Map<string, Object>): void {
    // SDK callbacks arrive through its ArkTS dispatcher. Queue onto this UI JS loop and recheck identity.
    setTimeout(() => {
      if (this.session !== id || this.generation !== generation) { return; }
      const event = extra ?? new Map<string, Object>();
      event.set('type', type); event.set('sessionId', id);
      this.emit(event);
    }, 0);
  }
  private current(id: string, generation: number): boolean { return this.session === id && this.generation === generation; }
  private check(code: number): void { if (code !== 0) { throw new RtcOperationError(code); } }
  private errorDetails(operation: string, recovery: string, sdkCode?: number): Map<string, Object> {
    const operations = ['setVideoQuality', 'rebindVideo', 'join', 'leave', 'setMuted', 'setCameraEnabled', 'switchCamera', 'setSpeaker', 'renewToken', 'event'];
    const details = new Map<string, Object>([['operation', operations.indexOf(operation) >= 0 ? operation : 'event'], ['recovery', recovery]]);
    if (sdkCode !== undefined) { details.set('sdkCode', sdkCode); }
    return details;
  }
  private releaseResult(status: string): Map<string, Object> {
    return new Map<string, Object>([['releaseStatus', status]]);
  }
  // Debug-only numeric media telemetry. No SDK objects, identities or credentials.
  private mediaDiagnostic(id: string, generation: number, message: string): void {
    if (DEBUG && this.current(id, generation)) { console.info(`CustomerRtcDiag ${message}`); }
  }
  private handlers(id: string, generation: number): IRtcEngineEventHandler {
    return {
      onNetworkQuality: (uid, txQuality, rxQuality) => {
        if (uid === 0 || uid === this.remoteUid) {
          this.rtcEvent(id, generation, 'networkQuality', new Map<string, Object>([['uid', uid], ['txQuality', txQuality], ['rxQuality', rxQuality]]));
        }
      },
      onRtcStats: () => {
        if (this.current(id, generation) && !this.phoneRang && !this.audioRestorePending) {
          this.reportAudioRoute(id, generation);
        }
      },
      onVideoSizeChanged: (source, uid, width, height, rotation) => {
        if (!this.current(id, generation)) { return; }
        if (uid === 0 && source === Constants.VideoSourceType.CAMERA_PRIMARY) {
          this.host.setVideoSize(id, true, width, height, rotation);
        } else if (uid > 0 && uid === this.remoteUid) {
          this.host.setVideoSize(id, false, width, height, rotation);
        }
      },
      onFirstLocalVideoFrame: (source, width, height) => {
        if (this.current(id, generation) && source === Constants.VideoSourceType.CAMERA_PRIMARY) {
          this.host.setVideoSize(id, true, width, height, 0, true);
        }
      },
      onLocalVideoStateChanged: (source, state, reason) => {
        if (source === Constants.VideoSourceType.CAMERA_PRIMARY) {
          this.rtcEvent(id, generation, 'mediaTrackState', new Map<string, Object>([['track', 'localVideo'], ['state', state], ['reason', reason]]));
        }
      },
      onLocalAudioStateChanged: (state, reason) => {
        if (!this.current(id, generation) || this.microphone) { return; }
        if (reason === Constants.LocalAudioStreamReason.INTERRUPTED ||
            reason === Constants.LocalAudioStreamReason.DEVICE_BUSY ||
            reason === Constants.LocalAudioStreamReason.CAPTURE_FAILURE) {
          this.captureInterrupted = true;
          this.sdkStatsStarted = false;
          this.watchCapture(id, generation);
        } else if (reason === Constants.LocalAudioStreamReason.DEVICE_NO_PERMISSION ||
            (reason === Constants.LocalAudioStreamReason.OK && state === Constants.LocalAudioStreamState.ENCODING &&
            !this.phoneRang && !this.audioRestorePending && !this.userMuted)) {
          this.clearCaptureCheck();
        } else if (this.captureInterrupted && reason === Constants.LocalAudioStreamReason.OK) {
          // STOPPED and RECORDING can both be transient callbacks of enableLocalAudio.
          return;
        }
        const observed = this.captureInterrupted ? Constants.LocalAudioStreamState.FAILED : state;
        this.rtcEvent(id, generation, 'mediaTrackState', new Map<string, Object>([['track', 'localAudio'], ['state', observed], ['reason', reason]]));
      },
      onLocalAudioStats: stats => {
        if (!this.current(id, generation) || this.microphone || !this.captureInterrupted ||
            this.userMuted || this.phoneRang || this.audioRestorePending) { return; }
        // The first sample can include pre-interruption packets. Only a full
        // subsequent interval with traffic is positive evidence, never the inverse.
        if (!this.sdkStatsStarted) { this.sdkStatsStarted = true; return; }
        if (Number.isFinite(stats.sentBitrate) && stats.sentBitrate > 0) {
          this.clearCaptureCheck();
          this.reportMicrophone(id, generation);
        }
      },
      onAudioSubscribeStateChanged: (_channel, uid, _old, state) => {
        if (!this.current(id, generation) || !uid || uid !== this.remoteUid) { return; }
        this.mediaDiagnostic(id, generation, `audioSubscription state=${state}`);
        this.playout?.subscription(state);
      },
      onRemoteAudioStateChanged: (uid, state, reason) => {
        if (!this.current(id, generation) || !uid || uid !== this.remoteUid) { return; }
        this.playout?.stream(state, reason);
        this.rtcEvent(id, generation, 'mediaTrackState', new Map<string, Object>([
          ['track', 'remoteAudio'], ['uid', uid], ['state', state], ['reason', reason]]));
      },
      onRemoteAudioStats: stats => {
        if (this.current(id, generation) && stats.uid && this.remoteUid === stats.uid) {
          this.mediaDiagnostic(id, generation, `remoteAudio kbps=${stats.receivedBitrate}`);
        }
      },
      onRemoteVideoStateChanged: (uid, state, reason) => {
        if (uid !== 0 && this.remoteUid === uid) {
          this.rtcEvent(id, generation, 'mediaTrackState', new Map<string, Object>([['track', 'remoteVideo'], ['uid', uid], ['state', state], ['reason', reason]]));
        }
      },
      onLocalVideoStats: (_source, stats) => {
        this.mediaDiagnostic(id, generation, `localStats capture=${stats.captureFrameRate} encode=${stats.encoderOutputFrameRate} send=${stats.sentFrameRate} kbps=${stats.sentBitrate} loss=${stats.txPacketLossRate}`);
      },
      onRemoteVideoStats: (stats) => {
        if (this.current(id, generation) && this.remoteUid === stats.uid) {
          this.mediaDiagnostic(id, generation, `remoteStats kbps=${stats.receivedBitrate} decode=${stats.decoderOutputFrameRate} render=${stats.rendererOutputFrameRate} loss=${stats.packetLossRate}`);
          this.rtcEvent(id, generation, 'remoteVideoStats', new Map<string, Object>([['uid', stats.uid], ['rendererOutputFrameRate', stats.rendererOutputFrameRate]]));
        }
      },
      onJoinChannelSuccess: (_channel: string, uid: number) => {
        if (!this.current(id, generation)) { return; }
        if (this.microphone) {
          if (this.host.snapshot.sessionId !== id || !this.host.snapshot.accepted) {
            this.captureFailed(id, generation);
            return;
          }
          this.microphone.connected();
          this.voiceTask?.connected();
          this.watchCapture(id, generation);
        }
        this.rtcEvent(id, generation, 'joined', new Map<string, Object>([['uid', uid]]));
        this.output.observe(() => {
          if (this.current(id, generation) && !this.phoneRang && !this.audioRestorePending) {
            this.reportAudioRoute(id, generation);
          }
        });
        this.applyCallOutput(id, generation);
      },
      onUserJoined: (uid: number) => {
        if (!this.current(id, generation) || !this.engine || this.remoteUid !== 0 || uid <= 0 ||
          (this.expectedPeerUid !== 0 && uid !== this.expectedPeerUid)) { return; }
        try {
          this.check(this.engine.muteRemoteAudioStream(uid, false));
          const video = this.deferredVideo ? 0 : this.engine.muteRemoteVideoStream(uid, false);
          if (video !== 0) {
            this.engine.muteRemoteAudioStream(uid, true);
            throw new RtcOperationError(video);
          }
        } catch (error) {
          const code = error instanceof RtcOperationError ? error.sdkCode : undefined;
          // Notify before invalidating the original session, then close immediately:
          // another peer callback must not be able to subscribe before Dart handles the error.
          try {
            this.emit(new Map<string, Object>([['type', 'error'], ['sessionId', id], ['code', 'sdkError'],
              ['details', this.errorDetails('event', 'retryCall', code)]]));
          } finally {
            this.stopSession().catch(() => {});
          }
          return;
        }
        this.remoteUid = uid;
        this.playout = new RemotePlayout(() => this.restorePlayout(id, generation, uid, true));
        if (this.phoneRang || this.audioRestorePending) { this.playout.pause(); }
        this.restorePlayout(id, generation, uid, false);
        this.bindVideos();
        this.rtcEvent(id, generation, 'remoteJoined', new Map<string, Object>([['uid', uid]]));
      },
      onUserOffline: (uid: number) => {
        if (!this.current(id, generation) || this.remoteUid !== uid) { return; }
        this.playout?.pause();
        this.playout = undefined;
        this.remoteUid = 0;
        this.host.clearRemoteSize(id);
        // A departing UID can rejoin after we have selected another member.
        // The SDK may already have removed its streams; attempt both releases independently.
        try { this.engine?.muteRemoteAudioStream(uid, true); } catch (_) {}
        try { this.engine?.muteRemoteVideoStream(uid, true); } catch (_) {}
        this.unbindRemote(uid);
        this.rtcEvent(id, generation, 'remoteLeft', new Map<string, Object>([['uid', uid]]));
      },
      onFirstRemoteVideoFrame: (uid, width, height) => {
        if (this.current(id, generation) && this.remoteUid === uid) {
          this.host.setVideoSize(id, false, width, height, 0, true);
          this.rtcEvent(id, generation, 'remoteVideo', new Map<string, Object>([['uid', uid]]));
        }
      },
      onConnectionStateChanged: (state: Constants.ConnectionState, reason: Constants.ConnectionChangedReason) => {
        const states: string[] = ['disconnected', 'disconnected', 'connecting', 'connected', 'reconnecting', 'failed'];
        this.rtcEvent(id, generation, 'connection', new Map<string, Object>([['state', states[state] ?? 'failed'], ['reason', reason]]));
      },
      onTokenPrivilegeWillExpire: () => this.rtcEvent(id, generation, 'tokenRequired'),
      onRequestToken: () => this.rtcEvent(id, generation, 'tokenRequired'),
      onError: (code: Constants.ErrorCode) => {
        this.rtcEvent(id, generation, 'error', new Map<string, Object>([['code', 'sdkError'], ['message', 'RTC SDK reported an error.'], ['details', this.errorDetails('event', 'retryCall', code)]]));
      }
    };
  }
  presentationAction(id: string, action: string): void {
    if (this.host.snapshot.sessionId === id) {
      this.emit(new Map<string, Object>([['type', 'presentationAction'], ['sessionId', id], ['action', action]]));
    }
  }
  get activeSessionId(): string { return this.session ?? ''; }
  get establishedSessionId(): string { return this.engine && !this.pending ? this.activeSessionId : ''; }
  private authorized(context: common.UIAbilityContext): boolean {
    try {
      const manager = abilityAccessCtrl.createAtManager();
      const token = context.applicationInfo.accessTokenId;
      return manager.checkAccessTokenSync(token, 'ohos.permission.MICROPHONE') === 0 &&
        manager.checkAccessTokenSync(token, 'ohos.permission.CAMERA') === 0;
    } catch (_) { return false; }
  }
  private prepareWaitingAudio(snapshot: HostSnapshot): void {
    const id = snapshot.sessionId;
    const context = this.context;
    if (!snapshot.waitingAudio || snapshot.phase !== 'waiting' || snapshot.accepted || !id || !context ||
        this.host.blocksJoin(id) || this.audioAppBackground || id === this.retiredWaitingId ||
        this.session || this.cleanup || this.cleanupFailed || CustomerRtcPlugin.owner ||
        CustomerRtcPlugin.releaseUnconfirmed || this.phoneEndedId === id || !this.authorized(context)) { return; }
    this.watchPhone(id);
    const state = this.phone.read();
    if (state === 'active' || state === 'ringing' || this.phoneRang) { return; }
    // Reserve the very same owner that will later create the SDK engine. No
    // credentials, RTC engine or channel are needed to enter this state.
    CustomerRtcPlugin.owner = this;
    this.session = id;
    const generation = ++this.generation;
    this.userMuted = snapshot.muted;
    this.userCamera = snapshot.cameraEnabled;
    this.audioRestorePending = false;
    this.captureInterrupted = false;
    this.beginVoiceTask(id, true);
    const mic = new CallMicrophone(() => this.current(id, generation) && this.context === context &&
      !this.host.isBackground && !this.audioAppBackground && !this.phoneRang && this.authorized(context),
      () => {
        if (!this.current(id, generation)) { return; }
        if (!this.engine) { this.watchCapture(id, generation); }
        this.noteCaptureLoss(id, generation);
      }, () => {
        if (!this.current(id, generation)) { return; }
        this.captureInterrupted = false;
        this.nextCaptureRetry = 0;
        this.reportMicrophone(id, generation);
      });
    this.microphone = mic;
    mic.hold(this.userMuted);
    mic.ready().then(running => {
      if (!this.current(id, generation) || running || this.microphone !== mic) { return; }
      // Foreground joins can still use SDK capture. A failed reservation
      // must never authorize a background join.
      this.host.audioTaskLost(id);
    });
  }
  private reportMicrophone(id: string, generation: number): void {
    if (this.engine && (!this.microphone || this.microphone.running)) {
      this.rtcEvent(id, generation, 'mediaTrackState',
        new Map<string, Object>([['track', 'localAudio'], ['state', Constants.LocalAudioStreamState.RECORDING], ['reason', 0]]));
    }
  }
  private noteCaptureLoss(id: string, generation: number): void {
    if (!this.engine || this.captureInterrupted) { return; }
    this.captureInterrupted = true;
    this.rtcEvent(id, generation, 'mediaTrackState', new Map<string, Object>([
      ['track', 'localAudio'], ['state', Constants.LocalAudioStreamState.FAILED],
      ['reason', Constants.LocalAudioStreamReason.INTERRUPTED]]));
  }
  private clearCaptureCheck(): void {
    if (this.captureCheck !== undefined) { clearInterval(this.captureCheck); }
    this.captureCheck = undefined;
    this.captureInterrupted = false;
    this.nextCaptureRetry = 0;
    this.sdkRestarted = false;
    this.resetSdkObservation();
  }
  private resetSdkObservation(): void {
    this.sdkRestartAfter = 0;
    this.sdkStatsStarted = false;
  }
  private watchCapture(id: string, generation: number): void {
    if (this.captureCheck !== undefined) { return; }
    this.captureCheck = setInterval(() => {
      if (!this.current(id, generation)) { return; }
      // Background retention permits resuming a stopped, granted capturer only.
      if ((this.audioAppBackground || this.host.isBackground) &&
          (!this.microphone || this.microphone.running || !this.canRestorePhoneAudio(id))) { return; }
      if (!this.engine && !this.restoringCapture && this.microphone?.running &&
          !this.microphone.suspended && !this.microphone.stalled) {
        this.clearCaptureCheck();
        return;
      }
      this.recoverCapture(id, generation);
    }, 1000);
  }
  private canResumeCapture(id: string, generation: number): boolean {
    return this.current(id, generation) && !this.phoneRang && !this.audioRestorePending &&
      !this.userMuted && this.canRestorePhoneAudio(id) && !this.protectsPhoneBackground(id);
  }
  private recoverCapture(id: string, generation: number): void {
    const mic = this.microphone;
    const engine = this.engine;
    if (this.restoringCapture || this.userMuted || this.phoneRang || this.audioRestorePending) { return; }
    if (mic ? mic.suspended || (mic.running && !mic.stalled) : !engine || !this.captureInterrupted) { return; }
    const now = monotonicMs();
    if (now < this.nextCaptureRetry || !this.canResumeCapture(id, generation)) { return; }
    // Repeated interruption callbacks do not extend or reset the retry window.
    const repeat = this.nextCaptureRetry > 0;
    this.nextCaptureRetry = now + (repeat ? 6000 : 3000);
    if (mic) {
      this.noteCaptureLoss(id, generation);
      this.restoringCapture = true;
      mic.resume(() => this.canResumeCapture(id, generation),
        () => !!this.context && !this.host.isBackground && !this.audioAppBackground && this.authorized(this.context))
        .then(running => {
          if (!this.current(id, generation) || this.microphone !== mic) { return; }
          this.restoringCapture = false;
          if (!running && this.host.isBackground && !this.phoneRang && !this.userMuted) { this.host.audioTaskLost(id); }
        });
    } else if (engine) {
      // Only cycle capture once after an accepted command and multiple stats
      // intervals without recovery. Contention alone must not cycle the device.
      if (!this.sdkRestarted && this.sdkRestartAfter > 0 && now >= this.sdkRestartAfter) {
        this.sdkRestarted = true;
        this.sdkStatsStarted = false;
        try { engine.enableLocalAudio(false); } catch (_) {}
      }
      try {
        if (engine.enableLocalAudio(true) === 0 && this.captureInterrupted && !this.sdkRestartAfter) {
          this.sdkRestartAfter = now + 6000;
        }
      } catch (_) {} // Keep the interruption pending until a recording callback.
    }
  }
  private captureFailed(id: string, generation: number): void {
    if (!this.current(id, generation)) { return; }
    try {
      this.emit(new Map<string, Object>([['type', 'error'], ['sessionId', id], ['code', 'sdkError'],
        ['details', this.errorDetails('event', 'retryCall')]]));
    } finally { this.stopSession().catch(() => {}); }
  }
  private prepareBackgroundAudio(snapshot: HostSnapshot): void {
    const id = snapshot.sessionId;
    if (!snapshot.backgroundAudio || !id || this.establishedSessionId !== id) { return; }
    if (this.voiceTask) { this.voiceTask.connected(); return; }
    if (!this.host.isBackground) { this.beginVoiceTask(id, false); }
  }
  private beginVoiceTask(id: string, dialing: boolean): void {
    if (!this.context) { return; }
    const generation = this.generation;
    this.voiceTask = new VoipAudioTask(this.context, this.userMuted || this.phoneRang,
      () => {
        if (!this.current(id, generation)) { return; }
        // The OS action may arrive while Flutter is suspended. Close the
        // local microphone immediately, even when no listener is attached.
        try { this.presentationAction(id, 'hangup'); }
        finally { this.stopSession().catch(() => {}); }
      }, () => {
        if (this.current(id, generation)) { this.resumePhoneAudio(); }
      }, () => {
        if (this.current(id, generation)) { this.host.audioTaskLost(id); }
      }, dialing);
  }
  private audioVisibility(id: string, type: string): void {
    this.pendingAudioVisibility = type;
    if (!this.sink) { return; }
    try {
      this.emit(new Map<string, Object>([['type', type], ['sessionId', id]]));
      this.pendingAudioVisibility = '';
    } catch (_) {} // Replay the latest visibility when the listener returns.
  }
  beginAudioBackground(id: string): boolean {
    const engine = this.engine;
    if (id !== this.session || !this.voiceTask?.available) { return false; }
    if (!engine) {
      if (!this.host.snapshot.waitingAudio || !this.microphone?.running) { return false; }
      this.audioVisibility(id, 'hostAudioBackground');
      return true;
    }
    if (id !== this.establishedSessionId) { return false; }
    if (this.deferredVideo) {
      this.audioVisibility(id, 'hostAudioBackground');
      return true;
    }
    // Stop physical capture as well as preview. Local video muting alone
    // would keep the camera occupied outside the application.
    try { engine.stopPreview(); } catch (_) {}
    this.previewStopped = true;
    try {
      this.check(engine.enableLocalVideo(false));
    } catch (_) { return false; }
    this.audioVisibility(id, 'hostAudioBackground');
    return true;
  }
  endAudioBackground(id: string): void {
    if (id !== this.session || this.host.isBackground) { return; }
    this.audioVisibility(id, 'hostAudioForeground');
    if (this.microphone && !this.microphone.running) { this.audioRestorePending = true; }
    if (!this.engine) { return; }
    if (this.userCamera) {
      try {
        this.enableCamera(this.engine, true);
      } catch (_) {
        this.rtcEvent(id, this.generation, 'mediaTrackState', new Map<string, Object>(
          [['track', 'localVideo'], ['state', Constants.LocalVideoStreamState.FAILED],
            ['reason', Constants.LocalVideoStreamReason.FAILURE]]));
      }
    }
    this.bindVideos();
  }
  private enableCamera(engine: RtcEngine, enabled: boolean): void {
    if (this.deferredVideo) {
      if (!enabled) { return; }
      this.check(engine.enableVideo());
      const publish = new ChannelMediaOptions();
      publish.publishCameraTrack = true;
      this.check(engine.updateChannelMediaOptions(publish));
      if (this.remoteUid) { this.check(engine.muteRemoteVideoStream(this.remoteUid, false)); }
      this.deferredVideo = false;
      this.bindVideos();
    }
    this.check(engine.enableLocalVideo(enabled));
    if (enabled && this.previewStopped) {
      this.check(engine.startPreview());
      this.previewStopped = false;
    }
  }
  stopForBackground(): void {
    if (this.session !== null) { this.stopSession('host_background').catch(() => {}); }
  }
  didBackground(id: string): boolean {
    if (!this.sink) { return false; }
    try {
      this.emit(new Map<string, Object>([['type', 'hostBackground'], ['sessionId', id]]));
      return true;
    } catch (_) {
      // A torn-down messenger can reject a send before onCancel is delivered.
      return false;
    }
  }
  private watchPhone(id: string): void {
    if (id !== this.phone.sessionId) { this.phoneRang = false; }
    this.phone.watch(id, (sessionId, state) => this.phoneChanged(sessionId, state));
  }
  private phoneEvent(id: string, state: string): void {
    this.emit(new Map<string, Object>([['type', 'systemCallState'], ['sessionId', id], ['state', state]]));
  }
  private sendPhoneEnd(id: string): void {
    this.pendingPhoneEnd = id;
    try {
      if (this.sink) { this.phoneEvent(id, 'active'); this.pendingPhoneEnd = ''; }
    } catch (_) {}
  }
  private phoneChanged(id: string, state: string): void {
    if (state === 'active' || state === 'ringing') { this.host.phoneOwnsBackground(id); }
    if (state === 'active') {
      this.phoneEndedId = id;
      try { this.sendPhoneEnd(id); }
      finally {
        if (this.session === id) { this.stopSession('system_call_busy').catch(() => {}); }
        else { this.phone.stop(); }
      }
    } else if (state === 'ringing') {
      this.cancelRouteCheck();
      this.playout?.pause();
      this.resetSdkObservation();
      this.phoneRang = true;
      if (this.session === id && this.pending) {
        this.stopSession('system_call_busy').catch(() => {});
      } else {
        this.applyPhoneAudio(id, this.generation, true, 2);
        this.phoneEvent(id, state);
      }
    } else if (state === 'idle' && this.phoneRang) {
      this.phoneRang = false;
      this.applyPhoneAudio(id, this.generation, false, 2);
      this.phoneEvent(id, state);
    }
  }
  private canRestorePhoneAudio(id: string): boolean {
    if (!this.audioAppBackground && !this.host.isBackground) { return true; }
    // The dialer alone can hide a waiting window or an ordinary call. Only
    // an explicitly retained session with a live grant may reopen its mic.
    return this.host.keepsBackgroundAudio(id) && this.voiceTask?.granted === true;
  }
  resumePhoneAudio(): void {
    const id = this.session;
    if (!this.audioRestorePending || !id || !this.canRestorePhoneAudio(id)) { return; }
    const state = this.phone.read();
    if (state === 'active' || state === 'ringing') {
      if (state !== this.phone.state) {
        this.phone.state = state;
        this.phoneChanged(id, state);
      }
      return;
    }
    if (!this.phoneRang) { this.applyPhoneAudio(id, this.generation, false, 2); }
  }
  private applyPhoneAudio(id: string, generation: number, ringing: boolean, retries: number): void {
    const engine = this.engine;
    if (!this.current(id, generation) || this.phoneRang !== ringing) { return; }
    const mic = this.microphone;
    if (!engine && !mic) { return; }
    if (!ringing) {
      this.audioRestorePending = !this.canRestorePhoneAudio(id);
      if (this.audioRestorePending) { return; }
      this.host.phoneReleasedAudio(id);
      this.playout?.resume();
    }
    if (mic) {
      const muted = ringing || this.userMuted;
      mic.hold(muted);
      this.voiceTask?.updateMuted(muted);
    }
    if (!ringing) { this.recoverCapture(id, generation); }
    if (!engine || !this.current(id, generation) || this.phoneRang !== ringing) { return; }
    // Focus can return just after the phone's idle event. Never open capture
    // for a muted user, or override a connected headset during a route change.
    let retry = false;
    try {
      if (engine.muteLocalAudioStream(ringing || this.userMuted) !== 0) { retry = true; }
      else { this.voiceTask?.updateMuted(ringing || this.userMuted); }
    } catch (_) { retry = true; }
    try { if (engine.adjustPlaybackSignalVolume(ringing ? 0 : 100) !== 0) { retry = true; } }
    catch (_) { retry = true; }
    if (!ringing && this.reportAudioRoute(id, generation)) {
      try {
        if (this.output.builtInOnly() && engine.setEnableSpeakerphone(this.userSpeaker) !== 0) { retry = true; }
      } catch (_) { retry = true; }
    }
    if (retry && retries > 0) {
      setTimeout(() => this.applyPhoneAudio(id, generation, ringing, retries - 1), 400);
    }
  }
  protectsPhoneBackground(id: string): boolean {
    if (id === '') { return false; }
    if (id === this.phoneEndedId) { return true; }
    if (id !== this.phone.sessionId) { return false; }
    const state = this.phone.read();
    if (state === 'active') { this.phoneChanged(id, state); return true; }
    if (state === 'ringing' && !this.phoneRang) {
      this.phone.state = state;
      this.phoneChanged(id, state);
    }
    return state === 'ringing' || this.phoneRang;
  }
  private restorePlayout(id: string, generation: number, uid: number, retry: boolean): boolean {
    const engine = this.engine;
    if (!this.current(id, generation) || !engine || this.remoteUid !== uid || this.phoneRang ||
        this.audioRestorePending || !this.canRestorePhoneAudio(id) || this.protectsPhoneBackground(id)) { return false; }
    // Restore only the RTC playback gain. Do not change system volume, the
    // local microphone, or the selective subscription policy of this channel.
    try {
      const result = engine.adjustPlaybackSignalVolume(100);
      this.mediaDiagnostic(id, generation, `playout volumeResult=${result}`);
    } catch (_) {}
    if (retry) {
      try {
        const result = engine.muteRemoteAudioStream(uid, false);
        this.mediaDiagnostic(id, generation, `playout subscribeResult=${result}`);
      } catch (_) {}
      this.applyCallOutput(id, generation);
    }
    return true;
  }
  private currentRouteCheck(id: string, generation: number, epoch: number): boolean {
    return this.current(id, generation) && epoch === this.routeCheckEpoch && !this.phoneRang && !this.audioRestorePending;
  }
  private cancelRouteCheck(): void {
    ++this.routeCheckEpoch;
    if (this.routeTimer !== undefined) { clearTimeout(this.routeTimer); }
    this.routeTimer = undefined;
  }
  // A default set before joining can be lost when the audio module starts.
  // Apply the desired built-in output only after confirming no headset owns it.
  private applyCallOutput(id: string, generation: number): void {
    if (!this.current(id, generation) || !this.engine || this.phoneRang || this.audioRestorePending) { return; }
    const route = this.output.read();
    this.awaitingRenderer = !route;
    this.publishRoute(id, generation, route);
    if (isHeadset(route) || this.host.isBackground || this.audioAppBackground ||
        !this.output.builtInOnly() || this.protectsPhoneBackground(id)) { return; }
    this.cancelRouteCheck();
    try {
      const result = this.engine.setEnableSpeakerphone(this.userSpeaker);
      this.mediaDiagnostic(id, generation, `callOutput sdkResult=${result}`);
    } catch (_) { /* A confirmed mismatch can still be corrected via AudioKit. */ }
    this.refreshSpeakerRoute(id, generation, this.routeCheckEpoch);
  }
  // Observe at 0, 40, 120 and 280 ms. Retry once only for a confirmed built-in
  // mismatch, then check the device again. Periodic stats remain the fallback.
  private async refreshSpeakerRoute(id: string, generation: number, epoch: number, attempt: number = 0): Promise<void> {
    if (!this.currentRouteCheck(id, generation, epoch)) { return; }
    try {
      const sample = await audio.getAudioManager().getStreamManager().getCurrentAudioRendererInfoArray();
      if (!this.currentRouteCheck(id, generation, epoch)) { return; }
      const mismatch = this.reportAudioRoute(id, generation, sample);
      if (epoch !== this.routeCheckEpoch || attempt >= 4) { return; }
      if (attempt === 3) {
        if (!mismatch || this.host.isBackground || this.audioAppBackground ||
            !this.output.builtInOnly() || this.protectsPhoneBackground(id)) { return; }
        try {
          await this.output.correctBuiltIn(this.userSpeaker);
        } catch (_) {
          if (!this.currentRouteCheck(id, generation, epoch) || this.host.isBackground || this.audioAppBackground ||
              !this.output.builtInOnly() || this.protectsPhoneBackground(id) ||
              this.output.read() !== (this.userSpeaker ? 'earpiece' : 'speaker')) { return; }
          if (this.engine?.setEnableSpeakerphone(this.userSpeaker) !== 0) { return; }
        }
        if (!this.currentRouteCheck(id, generation, epoch)) { return; }
      }
      this.routeTimer = setTimeout(() => {
        this.refreshSpeakerRoute(id, generation, epoch, attempt + 1);
      }, 40 << attempt);
    } catch (_) {} // AudioKit observation is optional, independent of the SDK command result.
  }
  private publishRoute(id: string, generation: number, route: string): void {
    if (!route || (route === 'other' && !isHeadset(this.lastAudioRoute))) { return; }
    if (route === (this.userSpeaker ? 'speaker' : 'earpiece') || isHeadset(route)) {
      this.cancelRouteCheck();
    }
    if (route !== this.lastAudioRoute) {
      this.lastAudioRoute = route;
      this.rtcEvent(id, generation, 'audioRoute', new Map<string, Object>([['route', route]]));
    }
  }

  private reportAudioRoute(id: string, generation: number, sample?: audio.AudioRendererChangeInfoArray): boolean {
    const route = this.output.read(sample);
    const disconnected = isHeadset(this.lastAudioRoute) && !isHeadset(route) && this.output.builtInOnly();
    if (disconnected) {
      this.userSpeaker = true;
      this.publishRoute(id, generation, route || 'other');
      this.applyCallOutput(id, generation);
      return false;
    }
    this.publishRoute(id, generation, route);
    const mismatch = route === (this.userSpeaker ? 'earpiece' : 'speaker');
    if (route && this.awaitingRenderer) {
      // A remote peer may start sending after the initial checks have ended.
      // Observe the first renderer once. Do not keep enforcing the default.
      this.awaitingRenderer = false;
      if (!sample && mismatch) {
        this.cancelRouteCheck();
        this.refreshSpeakerRoute(id, generation, this.routeCheckEpoch);
      }
    }
    return mismatch;
  }
  private encoder(quality: string): VideoEncoderConfiguration {
    if (quality !== 'hd' && quality !== 'sd') { throw new Error('invalid_arguments'); }
    const encoder = new VideoEncoderConfiguration();
    encoder.dimensions = quality === 'hd' ? new VideoDimensions(1280, 720) : new VideoDimensions(640, 360);
    encoder.frameRate = 15;
    return encoder;
  }
  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'setFlutterCallFullscreen') {
      this.host.setFullscreen(call.argument('fullscreen') === true);
      result.success(null); return;
    }
    if (call.method === 'updatePresentation') {
      const snapshot = new HostSnapshot(call);
      if (snapshot.sessionId && snapshot.sessionId === this.retiredWaitingId && snapshot.waitingAudio) {
        result.success(null); return;
      }
      if (this.microphone && (snapshot.sessionId !== this.session || !snapshot.retainAudio ||
          ((this.pending || this.engine) && !snapshot.accepted))) {
        this.stopSession().catch(() => {});
      }
      if (!snapshot.sessionId && !this.session && this.host.snapshot.sessionId === this.phone.sessionId) {
        this.phone.stop();
      }
      this.host.update(snapshot);
      this.prepareWaitingAudio(snapshot);
      this.prepareBackgroundAudio(snapshot);
      result.success(null); return;
    }
    if (call.method === 'endSystemCallObservation') {
      const id = call.argument('sessionId') as string;
      if (id && id === this.session && this.microphone && !this.engine) {
        this.stopSession().then(() => result.success(null)).catch(() =>
          result.error('cleanup_failed', 'Microphone cleanup failed.', this.errorDetails('leave', 'restartRequired')));
        return;
      }
      if (id && id === this.cleanupSession && this.cleanup) {
        this.cleanup.then(() => result.success(null)).catch(() =>
          result.error('cleanup_failed', 'Microphone cleanup failed.', this.errorDetails('leave', 'restartRequired')));
        return;
      }
      if (id && id === this.retiredWaitingId && this.cleanupFailed) {
        result.error('cleanup_failed', 'Microphone cleanup failed.', this.errorDetails('leave', 'restartRequired'));
        return;
      }
      if (id && id === this.phone.sessionId && this.session !== id) { this.phone.stop(); }
      result.success(null); return;
    }
    if (call.method === 'getSystemCallState') {
      const id = call.argument('sessionId') as string;
      let state = this.phone.read();
      if (id && state !== 'active' && state !== 'ringing' && (!this.session || this.session === id)) {
        this.watchPhone(id);
        if (this.phone.state === 'active' || this.phone.state === 'ringing') { state = this.phone.state; }
      }
      result.success(state); return;
    }
    if (call.method === 'getPlatformVersion') { result.success('HarmonyOS / Agora 4.4.2'); return; }
    if (call.method === 'join') { this.join(call, result); return; }
    if (call.method === 'leave') {
      const id = call.argument('sessionId') as string;
      if (typeof id !== 'string' || id.length === 0) { result.error('invalid_arguments', 'sessionId is required.', null); return; }
      if (id === this.phone.sessionId) { this.phone.stop(); }
      if (this.cleanupFailed || CustomerRtcPlugin.releaseUnconfirmed) {
        result.error('cleanup_failed', 'RTC cleanup remains unconfirmed; restart the app.', this.errorDetails('leave', 'restartRequired')); return;
      }
      if (this.session !== id) {
        // A second leave during cleanup must await that cleanup, but may never touch a new session.
        if (this.cleanupSession === id && this.cleanup !== null) {
          this.cleanup.then((status) => result.success(this.releaseResult(status))).catch(() => result.error('cleanup_failed', 'RTC cleanup failed.', this.errorDetails('leave', 'restartRequired')));
        } else { result.success(this.releaseResult(this.lastReleasedId === id ? this.lastReleaseStatus : 'released')); }
        return;
      }
      this.stopSession().then((status) => result.success(this.releaseResult(status))).catch(() => result.error('cleanup_failed', 'RTC cleanup failed.', this.errorDetails('leave', 'restartRequired')));
      return;
    }
    const methods = ['rebindVideo', 'setVideoQuality', 'setMuted', 'setCameraEnabled', 'switchCamera', 'setSpeaker', 'renewToken'];
    if (methods.indexOf(call.method) < 0) { result.notImplemented(); return; }
    const id = call.argument('sessionId') as string;
    const engine = this.engine;
    if (id !== this.session || !engine || this.cleanup !== null) {
      result.error('no_active_session', 'No matching active session.', null); return;
    }
    try {
      switch (call.method) {
        case 'rebindVideo': {
          const failure = this.bindVideos();
          if (failure !== undefined) { throw failure; }
          break;
        }
        case 'setVideoQuality': this.check(engine.setVideoEncoderConfiguration(this.encoder(call.argument('quality') as string))); break;
        case 'setMuted': {
          const muted = this.booleanArgument(call, 'muted');
          const held = this.phoneRang || this.audioRestorePending;
          this.check(engine.muteLocalAudioStream(held || muted));
          this.microphone?.hold(held || muted);
          this.userMuted = muted;
          if (muted) { this.resetSdkObservation(); }
          if (!held && !muted) { this.recoverCapture(id, this.generation); }
          this.voiceTask?.updateMuted(held || muted);
          break;
        }
        case 'setCameraEnabled': {
          const enabled = this.booleanArgument(call, 'enabled');
          if (!this.host.isBackground) { this.enableCamera(engine, enabled); }
          this.userCamera = enabled;
          break;
        }
        case 'switchCamera':
          if (this.host.isBackground) { throw new Error('host_background'); }
          this.check(engine.switchCamera()); break;
        case 'setSpeaker': {
          const speaker = this.booleanArgument(call, 'enabled');
          const held = this.phoneRang || this.audioRestorePending;
          // Also guard bridge calls and a tap queued just before headset takeover.
          const output = this.output.read();
          if (isHeadset(output) || (!output && isHeadset(this.lastAudioRoute))) {
            this.publishRoute(id, this.generation, output);
            break;
          }
          if (!held && isHeadset(this.lastAudioRoute)) { this.publishRoute(id, this.generation, output); }
          this.awaitingRenderer = false;
          this.cancelRouteCheck();
          if (!held) { this.check(engine.setEnableSpeakerphone(speaker)); }
          this.userSpeaker = speaker;
          if (!held) { this.refreshSpeakerRoute(id, this.generation, this.routeCheckEpoch); }
          break;
        }
        case 'renewToken': {
          const token = call.argument('token') as string;
          if (typeof token !== 'string' || token.length === 0) { throw new Error('invalid_arguments'); }
          this.check(engine.renewToken(token)); break;
        }
      }
      result.success(null);
    } catch (error) {
      if (error instanceof RtcOperationError) {
        result.error('sdkError', 'RTC operation failed.', this.errorDetails(call.method, 'retryOperation', error.sdkCode));
      } else {
        result.error('rtc_operation_failed', 'RTC operation failed or arguments were invalid.', this.errorDetails(call.method, 'retryOperation'));
      }
    }
  }
  private booleanArgument(call: MethodCall, key: string): boolean {
    const value = call.argument(key) as boolean;
    if (typeof value !== 'boolean') { throw new Error('invalid_arguments'); }
    return value;
  }
  private async join(call: MethodCall, result: MethodResult): Promise<void> {
    if (CustomerRtcPlugin.releaseUnconfirmed) {
      result.error('cleanup_failed', 'RTC cleanup remains unconfirmed; restart the app.', this.errorDetails('join', 'restartRequired'));
      return;
    }
    const id = call.argument('sessionId') as string;
    const snapshot = this.host.snapshot;
    const waiting = !!this.microphone && this.session === id && !this.engine && !this.pending;
    const requested = call.argument('waitingAudio') === true;
    if (id && (this.host.blocksJoin(id, waiting && requested) || this.retiredWaitingId === id)) {
      const state = this.phone.read();
      if (this.phoneEndedId === id || state === 'active' || state === 'ringing') {
        result.error('system_call_busy', 'A system phone call is in progress.', null);
      } else {
        result.error('host_background', 'App backgrounded during this session.', null);
      }
      return;
    }
    if (!waiting && (this.session !== null || this.cleanup !== null || this.cleanupFailed || CustomerRtcPlugin.owner !== null)) {
      result.error('busy', 'An active session or native cleanup is pending.', null); return;
    }
    if ((waiting || requested || (snapshot.sessionId === id && snapshot.waitingAudio)) &&
        (!requested || snapshot.sessionId !== id || !snapshot.waitingAudio || !snapshot.accepted)) {
      result.error('invalid_arguments', 'Audio handoff requires an accepted waiting session.', null); return;
    }
    const appId = call.argument('appId') as string;
    const room = call.argument('channel') as string;
    const token = call.argument('token') as string;
    const uid = call.argument('uid') as number;
    const expected = call.argument('expectedPeerUid') as number;
    const camera = call.argument('cameraFacing') as string;
    const quality = call.argument('videoQuality') as string;
    if (typeof id !== 'string' || !id || typeof appId !== 'string' || !/^[0-9a-fA-F]{32}$/.test(appId) ||
      typeof room !== 'string' || !room.trim() || typeof token !== 'string' ||
      (expected != null && (!Number.isInteger(expected) || expected <= 0 || expected > 4294967295 || expected === uid)) ||
      (camera != null && camera !== 'front' && camera !== 'rear') ||
      (quality != null && quality !== 'sd' && quality !== 'hd') ||
      typeof uid !== 'number' || !Number.isInteger(uid) || uid < 1 || uid > 4294967295) {
      result.error('invalid_arguments', 'Invalid session, App ID, channel, token or UID.', null); return;
    }
    this.watchPhone(id);
    const state = this.phone.read();
    if (id === this.phoneEndedId || state === 'active' || state === 'ringing' ||
        this.phone.state === 'active' || this.phone.state === 'ringing') {
      this.phone.stop();
      result.error('system_call_busy', 'A system phone call is in progress.', null); return;
    }
    const backgroundEpoch = this.host.backgroundEpoch;
    const context = this.context;
    if (!context) { this.phone.stop(); result.error('missing_activity', 'No foreground ability.', null); return; }
    if (this.lastReleasedId === id) { this.lastReleasedId = null; }
    this.session = id;
    CustomerRtcPlugin.owner = this;
    this.expectedPeerUid = expected ?? 0;
    this.lastAudioRoute = '';
    this.awaitingRenderer = false;
    this.userMuted = waiting && snapshot.muted;
    this.userCamera = !waiting || snapshot.cameraEnabled;
    this.previewStopped = false;
    this.deferredVideo = false;
    this.userSpeaker = true;
    this.phoneRang = false;
    this.captureInterrupted = false;
    this.audioRestorePending = false;
    const generation = waiting ? this.generation : ++this.generation;
    this.pending = result;
    try {
      let granted = false;
      if (waiting && this.microphone) {
        const mic = this.microphone;
        if (!await mic.ready()) {
          if (!this.current(id, generation)) { return; }
          await mic.close();
          if (!this.current(id, generation)) { return; }
          this.microphone = undefined;
          this.clearCaptureCheck();
        }
        granted = this.authorized(context);
      } else {
        const permissions: Permissions[] = ['ohos.permission.CAMERA', 'ohos.permission.MICROPHONE'];
        const permission = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(context, permissions);
        granted = permission.authResults.length === 2 && permission.authResults.every((value) => value === 0);
      }
      if (!this.current(id, generation)) { return; }
      const afterPermission = this.phone.read();
      if (afterPermission === 'ringing' || afterPermission === 'active') {
        await this.stopSession('system_call_busy');
        return;
      }
      const retained = waiting && !!this.microphone?.running && !!this.voiceTask?.available;
      if (this.host.blocksJoin(id, retained) || (!retained && this.host.backgroundEpoch !== backgroundEpoch) ||
          (waiting && this.host.isBackground && !retained)) {
        await this.stopSession('host_background');
        return;
      }
      if (!granted) {
        await this.stopSession('permission_denied');
        return;
      }
      const config = new RtcEngineConfig();
      config.mContext = context;
      config.mAppId = appId;
      config.mEventHandler = this.handlers(id, generation);
      const logs = new LogConfig(); logs.level = Constants.LogLevel.NONE; config.mLogConfig = logs;
      const engine = RtcEngine.create(config);
      this.engine = engine;
      if (quality) { this.check(engine.setVideoEncoderConfiguration(this.encoder(quality))); }
      if (camera) {
        const capture = new CameraCapturerConfiguration();
        capture.cameraDirection = camera === 'rear' ? Constants.CameraDirection.REAR : Constants.CameraDirection.FRONT;
        capture.cameraFormat = new CaptureFormat();
        // SDK 4.4.2 requires this call before enabling local video. Capture
        // enough detail for either encoder preset without restarting the camera.
        capture.cameraFormat.width = 1280;
        capture.cameraFormat.height = 720;
        capture.cameraFormat.fps = 15;
        capture.followEncodeDimensionRatio = true;
        this.check(engine.setCameraCapturerConfiguration(capture));
      }
      this.deferredVideo = this.host.isBackground || (waiting && this.audioAppBackground) || !this.userCamera;
      if (!this.deferredVideo) { this.check(engine.enableVideo()); }
      this.check(engine.enableAudio());
      this.check(engine.setDefaultAudioRoutetoSpeakerphone(true));
      this.previewStopped = this.deferredVideo;
      if (!this.deferredVideo) {
        this.bindVideos();
        this.check(engine.startPreview());
      }
      const options = new ChannelMediaOptions();
      options.channelProfile = Constants.ChannelProfile.COMMUNICATION;
      options.publishCameraTrack = !this.deferredVideo; options.publishMicrophoneTrack = true;
      options.autoSubscribeAudio = false; options.autoSubscribeVideo = false;
      options.enableAudioRecordingOrPlayout = true;
      if (this.microphone) {
        this.microphone.hold(this.userMuted);
        this.microphone.attach(engine, options);
        this.check(engine.enableLocalAudio(false));
      }
      this.check(engine.joinChannelWithOptions(token, room, uid, options));
      if (!this.current(id, generation)) { return; }
      this.pending = null;
      result.success(null);
    } catch (error) {
      if (!this.current(id, generation)) { return; }
      this.pending = null;
      try { await this.stopSession(); } catch (_) {}
      if (error instanceof RtcOperationError) {
        result.error('sdkError', 'RTC initialization failed.', this.errorDetails('join', 'retryCall', error.sdkCode));
      } else {
        result.error('join_failed', 'Permission request or RTC initialization failed.', this.errorDetails('join', 'retryCall'));
      }
    }
  }
  private async stopSession(pendingCode: string = 'cancelled'): Promise<string> {
    if (this.cleanupFailed) { throw new Error('cleanup_failed'); }
    if (this.cleanup !== null) { return this.cleanup; }
    const id = this.session;
    if (id === this.phone.sessionId) { this.phone.stop(); }
    ++this.generation;
    this.output.stop();
    this.playout?.pause();
    this.playout = undefined;
    this.session = null;
    this.clearCaptureCheck();
    this.cancelRouteCheck();
    this.pendingAudioVisibility = '';
    this.audioRestorePending = false;
    this.pending?.error(pendingCode, 'Join was cancelled.', null);
    this.pending = null;
    const engine = this.engine;
    this.engine = null;
    const mic = this.microphone;
    this.microphone = undefined;
    this.restoringCapture = false;
    if (id && mic) { this.retiredWaitingId = id; }
    const remoteUid = this.remoteUid;
    this.remoteUid = 0;
    if (!engine && !mic && !this.voiceTask) {
      this.releaseLease(true);
      if (id !== null) { this.lastReleasedId = id; this.lastReleaseStatus = 'released'; }
      return 'released';
    }
    this.cleanupSession = id;
    const voiceTask = this.voiceTask;
    this.voiceTask = undefined;
    const cleanup = this.destroyEngine(engine, remoteUid, voiceTask, mic);
    this.cleanup = cleanup;
    try {
      const status = await cleanup;
      this.lastReleasedId = id;
      this.lastReleaseStatus = status;
      this.releaseLease(true);
      return status;
    } catch (_) {
      this.cleanupFailed = true;
      this.releaseLease(false);
      throw new Error('cleanup_failed');
    } finally {
      this.cleanup = null;
      this.cleanupSession = null;
    }
  }
  private async destroyEngine(engine: RtcEngine | null, remoteUid: number, voiceTask?: VoipAudioTask,
    mic?: CallMicrophone): Promise<string> {
    const input = mic?.close().then(() => true, () => false);
    const release = voiceTask?.close();
    let status = 'released';
    let released = true;
    try {
      if (engine) { status = await this.releaseEngine(engine, remoteUid, mic); }
    } finally {
      if (release) { released = await release; }
      if (input && !await input) { throw new Error('microphone_release_failed'); }
    }
    return released ? status : 'releasedWithWarnings';
  }
  private async releaseEngine(engine: RtcEngine, remoteUid: number, mic?: CallMicrophone): Promise<string> {
    const policy = new CleanupPolicy();
    // Intermediate failures are warnings once async destruction has fulfilled.
    policy.stop(() => engine.stopPreview());
    policy.stop(() => engine.enableLocalVideo(false));
    policy.stop(() => engine.enableLocalAudio(false));
    policy.stop(() => engine.setupLocalVideo(new VideoCanvas('')));
    if (remoteUid !== 0) {
      policy.stop(() => {
        const canvas = new VideoCanvas(''); canvas.uid = remoteUid;
        return engine.setupRemoteVideo(canvas);
      });
    }
    policy.stop(() => engine.leaveChannel());
    if (mic) { policy.stop(() => mic.detach(engine)); }
    return policy.destroy(() => RtcEngine.destroy());
  }
  addVideo(view: CustomerVideoView): void { this.videos.set(view.id, view); }
  videoReady(view: CustomerVideoView): void {
    if (view.probe || view.disposed) { return; }
    this.videos.set(view.id, view);
    this.bindVideo(view);
  }
  removeVideo(view: CustomerVideoView): void {
    if (!this.videos.has(view.id)) { return; }
    this.videos.delete(view.id);
    this.bindRole(view.role);
  }
  handoff(role: string, _renderId: string): void { this.bindRole(role); }
  private unbindRemote(uid: number): void {
    if (uid === 0) { return; }
    const canvas = new VideoCanvas(''); canvas.uid = uid;
    try { this.engine?.setupRemoteVideo(canvas); } catch (_) {}
  }
  private bindVideos(): Error | undefined {
    const localError = this.bindRole('local');
    const remoteError = this.bindRole('remote');
    return localError ?? remoteError;
  }
  private bindVideo(view: CustomerVideoView): void { this.bindRole(view.role); }
  private bindRole(role: string): Error | undefined {
    const engine = this.engine, id = this.session;
    if (!engine || !id || this.deferredVideo || (role === 'remote' && this.remoteUid === 0)) { return undefined; }
    let renderId = this.host.renderId(role, id);
    if (!renderId) {
      this.videos.forEach((view) => {
        if (view.role === role && view.ready && !view.disposed && !view.probe) { renderId = view.renderId; }
      });
    }
    const canvas = new VideoCanvas(renderId);
    canvas.uid = role === 'local' ? 0 : this.remoteUid;
    canvas.renderMode = VideoCanvas.RENDER_MODE_HIDDEN;
    try {
      this.check(role === 'local' ? engine.setupLocalVideo(canvas) : engine.setupRemoteVideo(canvas));
      if (renderId) { this.rtcEvent(id, this.generation, 'videoBound', new Map<string, Object>([['role', role]])); }
    } catch (error) {
      const code = error instanceof RtcOperationError ? error.sdkCode : undefined;
      this.rtcEvent(id, this.generation, 'videoBindingError', new Map<string, Object>([['role', role],
        ['details', this.errorDetails('rebindVideo', 'retryOperation', code)]]));
      return error instanceof RtcOperationError ? error : new Error('canvas_binding_failed');
    }
    return undefined;
  }
}
