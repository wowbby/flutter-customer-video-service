import { systemDateTime } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { MethodCall } from '@ohos/flutter_ohos';

// App/Engine scope. Only the foreground native route mounts an overlay.
// Store a sanitized snapshot so a newly mounted route can restore it immediately.
export function monotonicMs(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
}

export function formatCallDuration(ms: number): string {
  const seconds = Math.floor(Math.max(0, ms) / 1000);
  const minutes = Math.floor(seconds / 60);
  const clock = (minutes % 60).toString().padStart(2, '0') + ':' + (seconds % 60).toString().padStart(2, '0');
  return minutes < 60 ? clock : Math.floor(minutes / 60).toString().padStart(2, '0') + ':' + clock;
}

// Sensor axes use the device's natural orientation. Hold the last direction
// near the diagonal and when the phone is lying flat.
export function remoteViewingAngle(x: number, y: number, previous: number): number {
  if (Math.abs(x) >= 6 && Math.abs(x) > Math.abs(y) * 1.3) { return x > 0 ? 90 : -90; }
  if (Math.abs(y) >= 6 && Math.abs(y) > Math.abs(x) * 1.3) { return y > 0 ? 0 : 180; }
  return previous;
}

// Keep the SDK surface in source proportions. Only the crop window and a
// uniform scale change when the same stream moves between the two slots.
export class VideoPlacement {
  width: number;
  height: number;
  angle: number;
  scale: number;

  constructor(aspect: number, canvasWidth: number, canvasHeight: number, slotWidth: number, slotHeight: number,
    angle: number) {
    const w = Math.max(1, canvasWidth);
    const h = Math.max(1, canvasHeight);
    const swapAxes = angle % 180 !== 0;
    const ratio = aspect > 0 ? aspect : (swapAxes ? h / w : w / h);
    const edge = Math.max(w, h);
    this.width = Math.max(1, edge * Math.min(1, ratio));
    this.height = Math.max(1, edge / Math.max(1, ratio));
    this.angle = angle;
    this.scale = Math.max(slotWidth / (swapAxes ? this.height : this.width),
      slotHeight / (swapAxes ? this.width : this.height));
  }
}

export class HostSnapshot {
  sessionId: string = '';
  mode: string = 'mini';
  phase: string = '';
  admissionPending: boolean = false;
  admissionLoading: boolean = false;
  probe: boolean = false;
  backgroundAudio: boolean = false;
  waitingAudio: boolean = false;
  accepted: boolean = false;
  get retainAudio(): boolean { return this.waitingAudio || this.backgroundAudio; }
  primaryVideo: string = 'remote';
  localAvatarPath: string = '';
  canSwapVideo: boolean = false;
  localWeak: boolean = false;
  remoteWeak: boolean = false;
  restartRequired: boolean = false;
  errorCode: string = '';
  controlErrorLabel: string = '';
  needsToken: boolean = false;
  canRefreshToken: boolean = false;
  canControl: boolean = false;
  muted: boolean = false;
  cameraEnabled: boolean = true;
  microphoneCaptureFailed: boolean = false;
  cameraCaptureFailed: boolean = false;
  speaker: boolean = true;
  quality: string = '';
  bindingFailed: boolean = false;

  awaitingAnswer: boolean = false;
  answeredMiniCard: boolean = false;
  previewMiniCard: boolean = false;
  showsCallSurface: boolean = false;
  rotated: boolean = false;
  // Undefined until the user picks a direction. The window controls the default.
  requestedLandscape?: boolean;
  canToggleOrientation: boolean = false;
  queueLabel: string = '';
  remoteVideo: boolean = false;
  miniRemoteVideo: boolean = false;
  audioRoute: string = '';
  connectedDurationMs: number = -1;
  miniElapsedMs: number = -1;
  sampledAt: number = monotonicMs();

  // An authoritative business duration replaces the media preview sample as
  // soon as the host accepts the call. Both surfaces use the same clock.
  get displayDurationMs(): number {
    return this.connectedDurationMs >= 0 ? this.connectedDurationMs : this.miniElapsedMs;
  }

  private elapsedAt(now: number): number {
    const delta = this.phase === 'ending' ? 0 : Math.max(0, now - this.sampledAt);
    return this.displayDurationMs + delta;
  }

  durationLabel(now: number): string { return formatCallDuration(this.elapsedAt(now)); }

  nextTickMs(now: number): number {
    return 1000 - Math.floor(this.elapsedAt(now)) % 1000;
  }

  get weakNotice(): string {
    if (!this.sessionId || this.probe || this.phase === 'ending') { return ''; }
    if (this.localWeak && this.remoteWeak) { return '当前双方网络不佳'; }
    if (this.localWeak) { return '当前你的网络不佳'; }
    return this.remoteWeak ? '当前对方网络不佳' : '';
  }

  get compactCard(): boolean {
    if (this.timedCard) { return true; }
    return this.mode === 'mini' && (this.previewMiniCard || (!this.probe && this.awaitingAnswer)) &&
      !this.restartRequired && !this.bindingFailed && !this.errorCode &&
      this.phase !== 'ending' && this.phase !== 'reconnecting';
  }

  get timedCard(): boolean {
    return this.mode === 'mini' && !this.probe && this.miniElapsedMs >= 0;
  }

  get cardShowsVideo(): boolean {
    return this.timedCard && this.miniRemoteVideo;
  }

  showsCameraOffBackground(role: string): boolean {
    return this.mode === 'full' && this.showsCallSurface && role === this.primaryVideo &&
      (role === 'local' ? !this.cameraEnabled : !this.miniRemoteVideo);
  }

  get cardAvatarRole(): string | undefined {
    if (this.mode === 'mini') return this.cardShowsVideo ? undefined : 'remote';
    if (this.primaryVideo === 'remote') return this.cameraEnabled ? undefined : 'local';
    return this.miniRemoteVideo ? undefined : 'remote';
  }

  constructor(call?: MethodCall) {
    if (!call) { return; }
    this.sessionId = call.argument('sessionId') as string ?? '';
    this.mode = call.argument('mode') === 'full' ? 'full' : 'mini';
    this.phase = call.argument('phase') as string ?? '';
    this.admissionPending = call.argument('admissionPending') === true;
    this.admissionLoading = call.argument('admissionLoading') === true;
    this.probe = call.argument('probe') === true;
    this.backgroundAudio = !this.probe && this.phase !== 'ending' && call.argument('backgroundAudio') === true;
    this.waitingAudio = !this.probe && !this.admissionPending && !this.admissionLoading &&
      this.phase !== 'ending' && call.argument('waitingAudio') === true;
    this.accepted = call.argument('businessState') === 'accepted';
    this.primaryVideo = call.argument('primaryVideo') === 'local' ? 'local' : 'remote';
    const path = call.argument('localAvatarPath') as string | null;
    this.localAvatarPath = typeof path === 'string' && path.startsWith('/') ? path : '';
    this.canSwapVideo = call.argument('canSwapVideo') === true;
    this.awaitingAnswer = call.argument('awaitingAnswer') === true;
    this.answeredMiniCard = call.argument('answeredMiniCard') === true;
    this.previewMiniCard = call.argument('previewMiniCard') === true;
    this.showsCallSurface = call.argument('showsCallSurface') === true;
    this.rotated = call.argument('rotated') === true;
    this.canToggleOrientation = call.argument('canToggleOrientation') === true;
    this.queueLabel = call.argument('queueLabel') as string ?? '';
    this.remoteVideo = call.argument('remoteVideo') === true;
    this.miniRemoteVideo = call.argument('miniRemoteVideo') as boolean ?? this.remoteVideo;
    this.connectedDurationMs = call.argument('connectedDurationMs') as number ?? -1;
    this.miniElapsedMs = call.argument('miniElapsedMs') as number ?? (this.answeredMiniCard ? this.connectedDurationMs : -1);
    this.audioRoute = call.argument('audioRoute') as string ?? '';
    this.localWeak = call.argument('localWeak') === true;
    this.remoteWeak = call.argument('remoteWeak') === true;
    this.restartRequired = call.argument('restartRequired') === true;
    this.canControl = call.argument('canControl') === true;
    this.muted = call.argument('muted') === true;
    this.cameraEnabled = call.argument('cameraEnabled') !== false;
    this.microphoneCaptureFailed = call.argument('microphoneCaptureFailed') === true;
    this.cameraCaptureFailed = call.argument('cameraCaptureFailed') === true;
    this.speaker = call.argument('speaker') !== false;
    this.quality = call.argument('quality') as string ?? '';
    this.bindingFailed = call.argument('bindingFailed') === true;
    this.needsToken = call.argument('needsToken') === true;
    this.canRefreshToken = call.argument('canRefreshToken') === true;
    this.errorCode = call.argument('errorCode') as string ?? '';
    this.controlErrorLabel = call.argument('controlErrorLabel') as string ?? '';
  }
}

export interface HostDelegate {
  presentationAction(sessionId: string, action: string): void;
  readonly activeSessionId: string;
  readonly establishedSessionId: string;
  protectsPhoneBackground(sessionId: string): boolean;
  resumePhoneAudio(): void;
  beginAudioBackground(sessionId: string): boolean;
  endAudioBackground(sessionId: string): void;
  stopForBackground(): void;
  didBackground(sessionId: string): boolean;
  handoff(role: string, renderId: string): void;
}

export class CustomerRtcHost {
  static readonly shared: CustomerRtcHost = new CustomerRtcHost();
  private delegate: HostDelegate | null = null;
  private observer: ((snapshot: HostSnapshot) => void) | null = null;
  private localId: string = '';
  private remoteId: string = '';
  private appBackground: boolean = false;
  private lastFullRotation: boolean = false;
  private pendingLandscape?: boolean;
  private backgroundTransitions: number = 0;
  private phoneBackgroundId: string = '';
  private audioBackgroundId: string = '';
  private checkingBackgroundId: string = '';
  private backgroundTimer?: number;
  private interruptedSessions: Set<string> = new Set();
  private pendingBackground: Set<string> = new Set();
  private sequence: number = 0;
  private full: boolean = false;
  private presenter?: window.Window;
  private fullObservers: Set<(full: boolean, presenter?: window.Window) => void> = new Set();
  observeFullscreen(observer: (full: boolean, presenter?: window.Window) => void): () => void {
    this.fullObservers.add(observer);
    observer(this.full, this.presenter);
    return () => { this.fullObservers.delete(observer); };
  }
  setFullscreen(full: boolean): void {
    this.full = full;
    this.fullObservers.forEach((observer) => observer(full, this.presenter));
  }
  snapshot: HostSnapshot = new HostSnapshot();
  // Native frame metadata outlives individual Flutter presentation updates,
  // but never crosses sessions. A frame callback must not rebind the canvas.
  localAspect: number = 0;
  remoteAspect: number = 0;

  setVideoSize(id: string, local: boolean, width: number, height: number, rotation: number, first: boolean = false): void {
    if (!id || this.snapshot.sessionId !== id || !(width > 0 && height > 0) ||
        !Number.isFinite(width) || !Number.isFinite(height) || rotation % 90 !== 0) { return; }
    const before = local ? this.localAspect : this.remoteAspect;
    const ratio = rotation % 180 === 0 ? width / height : height / width;
    if (before === ratio || (first && before > 0)) { return; }
    if (local) { this.localAspect = ratio; } else { this.remoteAspect = ratio; }
    this.observer?.(this.snapshot);
  }

  clearRemoteSize(id: string): void {
    if (!id || this.snapshot.sessionId !== id || !this.remoteAspect) { return; }
    this.remoteAspect = 0;
    this.observer?.(this.snapshot);
  }

  private weakNoticeUntil: number = 0;
  get weakNoticeRemainingMs(): number { return Math.max(0, this.weakNoticeUntil - monotonicMs()); }

  connect(delegate: HostDelegate): void { this.delegate = delegate; }
  disconnect(delegate: HostDelegate): void {
    if (this.delegate !== delegate) { return; }
    this.clearBackgroundCheck();
    this.phoneBackgroundId = '';
    this.audioBackgroundId = '';
    this.delegate = null;
    this.pendingBackground.clear();
    this.update(new HostSnapshot());
  }
  update(snapshot: HostSnapshot): void {
    const newSession = snapshot.sessionId !== this.snapshot.sessionId;
    // The Dart flag flips per tap and is forced off in mini mode. A fold can
    // change the window shape between that tap and the presentation update.
    if (newSession) {
      this.lastFullRotation = false;
      this.pendingLandscape = undefined;
      this.localAspect = 0;
      this.remoteAspect = 0;
      this.clearSurfaces();
    }
    snapshot.requestedLandscape = newSession ? undefined : this.snapshot.requestedLandscape;
    if (snapshot.mode === 'full' && snapshot.rotated !== this.lastFullRotation) {
      snapshot.requestedLandscape = this.pendingLandscape ?? snapshot.rotated;
      this.lastFullRotation = snapshot.rotated;
      this.pendingLandscape = undefined;
    }
    if (newSession || snapshot.weakNotice !== this.snapshot.weakNotice) {
      const newWeakSide = newSession || (snapshot.localWeak && !this.snapshot.localWeak) ||
        (snapshot.remoteWeak && !this.snapshot.remoteWeak);
      this.weakNoticeUntil = newWeakSide && snapshot.weakNotice && this.observer && !this.appBackground ? monotonicMs() + 3000 : 0;
    }
    this.snapshot = snapshot;
    // Pending admission owns a session for background/phone events, but the
    // page underneath still owns the system bars and back navigation.
    this.setFullscreen(!!snapshot.sessionId && !snapshot.admissionPending && snapshot.mode === 'full');
    this.observer?.(snapshot);
    if (this.appBackground && snapshot.sessionId && this.audioBackgroundId !== snapshot.sessionId &&
        this.phoneBackgroundId !== snapshot.sessionId &&
        this.checkingBackgroundId !== snapshot.sessionId) {
      this.interrupt(snapshot.sessionId);
    }
  }

  attach(observer: (snapshot: HostSnapshot) => void, presenter?: window.Window): number {
    this.clearSurfaces();
    this.observer?.(new HostSnapshot());
    this.observer = observer;
    this.presenter = presenter;
    this.setFullscreen(this.full);
    observer(this.snapshot);
    return ++this.sequence;
  }
  detach(ticket: number): void {
    if (ticket !== this.sequence) { return; }
    this.weakNoticeUntil = 0;
    this.observer = null;
    this.presenter = undefined;
    this.setFullscreen(this.full);
    this.clearSurfaces();
  }
  private clearSurfaces(): void {
    if (this.localId) { this.localId = ''; this.delegate?.handoff('local', ''); }
    if (this.remoteId) { this.remoteId = ''; this.delegate?.handoff('remote', ''); }
  }
  surface(ticket: number, session: string, role: string, id: string, ready: boolean): void {
    if (ticket !== this.sequence || !this.observer || !session || session !== this.snapshot.sessionId) { return; }
    const current = role === 'local' ? this.localId : this.remoteId;
    if (!ready && current !== id) { return; }
    const next = ready ? id : '';
    if (next === current) { return; }
    if (role === 'local') { this.localId = next; } else { this.remoteId = next; }
    this.delegate?.handoff(role, next);
  }
  renderId(role: string, session: string): string {
    if (this.snapshot.sessionId !== session) { return ''; }
    return role === 'local' ? this.localId : this.remoteId;
  }
  action(ticket: number, session: string, action: string, targetLandscape?: boolean): void {
    if (ticket === this.sequence && this.observer && session && this.snapshot.sessionId === session) {
      if (action === 'toggleOrientation') { this.pendingLandscape = targetLandscape; }
      this.delegate?.presentationAction(session, action);
    }
  }
  back(): boolean {
    if (!this.observer || !this.snapshot.sessionId || this.snapshot.admissionPending ||
      this.snapshot.mode !== 'full') { return false; }
    this.action(this.sequence, this.snapshot.sessionId, 'minimize');
    return true;
  }
  get isBackground(): boolean { return this.appBackground; }
  keepsBackgroundAudio(id: string): boolean {
    return this.appBackground && id !== '' && id === this.audioBackgroundId &&
      this.snapshot.sessionId === id && this.snapshot.retainAudio;
  }
  get backgroundEpoch(): number { return this.backgroundTransitions; }
  blocksJoin(id: string, waiting: boolean = false): boolean {
    return this.interruptedSessions.has(id) ||
      (this.appBackground && !(waiting && this.keepsBackgroundAudio(id) && this.snapshot.waitingAudio));
  }
  replayBackground(): void {
    const delegate = this.delegate;
    if (!delegate) { return; }
    Array.from(this.pendingBackground).forEach((id: string) => {
      this.pendingBackground.delete(id);
      if (!delegate.didBackground(id)) { this.pendingBackground.add(id); }
    });
  }
  private interrupt(id: string): void {
    if (!id || this.interruptedSessions.has(id)) { return; }
    this.interruptedSessions.add(id);
    this.pendingBackground.add(id);
    this.replayBackground();
  }
  private clearBackgroundCheck(): void {
    if (this.backgroundTimer !== undefined) { clearTimeout(this.backgroundTimer); this.backgroundTimer = undefined; }
    this.checkingBackgroundId = '';
  }
  phoneOwnsBackground(id: string): void {
    if (this.appBackground && id && (id === this.checkingBackgroundId ||
        id === this.delegate?.activeSessionId || id === this.snapshot.sessionId)) {
      this.phoneBackgroundId = id;
      this.clearBackgroundCheck();
    }
  }
  phoneReleasedAudio(id: string): void {
    // After a declined call has handed audio back to an active VoIP task,
    // subsequent revocation of that task must take the normal terminal path.
    if (this.keepsBackgroundAudio(id) && id === this.phoneBackgroundId) { this.phoneBackgroundId = ''; }
  }
  private finishBackgroundCheck(id: string): void {
    if (id !== this.checkingBackgroundId) { return; }
    this.clearBackgroundCheck();
    if (id === this.phoneBackgroundId || this.delegate?.protectsPhoneBackground(id)) {
      this.phoneBackgroundId = id;
    } else if (id === (this.delegate?.activeSessionId || this.snapshot.sessionId)) {
      this.stopForBackground();
    }
  }
  foreground(): void {
    if (this.checkingBackgroundId) { this.finishBackgroundCheck(this.checkingBackgroundId); }
    this.appBackground = false;
    this.phoneBackgroundId = '';
    const id = this.audioBackgroundId;
    this.audioBackgroundId = '';
    if (id && id === this.delegate?.activeSessionId && id === this.snapshot.sessionId &&
        this.snapshot.retainAudio) {
      this.delegate.endAudioBackground(id);
    }
    this.observer?.(this.snapshot);
    this.delegate?.resumePhoneAudio();
  }
  audioTaskLost(id: string): void {
    if (!this.appBackground || !id || id !== this.audioBackgroundId ||
        id !== this.delegate?.activeSessionId || id === this.phoneBackgroundId) { return; }
    this.stopForBackground();
  }
  background(): void {
    if (this.appBackground) { return; }
    ++this.backgroundTransitions;
    this.interruptedSessions.clear();
    this.appBackground = true;
    this.weakNoticeUntil = 0;
    this.observer?.(this.snapshot);
    const id = this.delegate?.activeSessionId || this.snapshot.sessionId;
    const phone = id && this.delegate?.protectsPhoneBackground(id);
    if (phone) { this.phoneBackgroundId = id; }
    if (id && id === this.snapshot.sessionId && this.snapshot.retainAudio &&
        id === this.delegate?.activeSessionId && this.delegate.beginAudioBackground(id)) {
      this.audioBackgroundId = id;
      // The process lifecycle and phone idle callbacks may precede this one.
      this.delegate.resumePhoneAudio();
      return;
    }
    if (phone) { return; }
    if (id && (this.delegate?.establishedSessionId === id ||
        (this.snapshot.sessionId === id && !this.snapshot.probe && this.snapshot.phase === 'waiting'))) {
      // A queued call already owns its waiting window before an RTC engine exists.
      // The dialer can hide that window, or an established call, before TelephonyKit reports ringing.
      this.checkingBackgroundId = id;
      this.backgroundTimer = setTimeout(() => this.finishBackgroundCheck(id), 400);
    } else { this.stopForBackground(); }
  }
  destroy(): void {
    this.clearBackgroundCheck();
    this.phoneBackgroundId = '';
    this.appBackground = true;
    this.observer?.(this.snapshot);
    this.stopForBackground();
  }
  private stopForBackground(): void {
    this.audioBackgroundId = '';
    try {
      this.interrupt(this.snapshot.sessionId);
      this.interrupt(this.delegate?.activeSessionId ?? '');
    } finally {
      this.delegate?.stopForBackground();
    }
  }
}
