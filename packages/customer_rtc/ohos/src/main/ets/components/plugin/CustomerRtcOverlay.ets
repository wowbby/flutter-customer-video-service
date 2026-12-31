import { display, window } from '@kit.ArkUI';
import { sensor } from '@kit.SensorServiceKit';
import { fileUri } from '@kit.CoreFileKit';
import { Constants } from '@shengwang/rtc-full';
import { CustomerRtcHost, HostSnapshot, monotonicMs, remoteViewingAngle, VideoPlacement } from './HostPresentation';

@Component
struct HostVideo {
  role: string = '';
  session: string = '';
  ticket: number = 0;
  private surfaceId(): string { return `customer_host_${this.ticket}_${this.session}_${this.role}`; }
  build() {
    XComponent({ id: this.surfaceId(), type: 'surface', libraryname: Constants.AGORA_LIB_NAME })
      .width('100%').height('100%')
      .onLoad(() => CustomerRtcHost.shared.surface(this.ticket, this.session, this.role, this.surfaceId(), true))
      .onDestroy(() => CustomerRtcHost.shared.surface(this.ticket, this.session, this.role, this.surfaceId(), false))
  }
}

// Place as the last child of the host's top-level Stack above native navigation/Web.
@Component
export struct CustomerRtcOverlay {
  @State private state: HostSnapshot = new HostSnapshot();
  @State private x: number = 8;
  @State private y: number = 24;
  @State private miniDragged: boolean = false;
  @State private widthVp: number = 190;
  @State private heightVp: number = 250;
  @State private insetX: number = 0;
  @State private insetY: number = 0;
  @State private now: number = monotonicMs();
  @State private qualityMenuOpen: boolean = false;
  @State private localAspect: number = 0;
  @State private remoteAspect: number = 0;
  @State private landscapeSide: number = 90;
  @State private heldAngle: number = Number.NaN;
  @State private displayAngle: number = 0;
  private onGravity?: (data: sensor.GravityResponse) => void;
  private onDisplay?: () => void;
  @State private cameraNotice: boolean = false;
  private cameraNoticeTimer?: number;
  private clock: number = -1;
  @State private weakNotice: string = '';
  private noticeTimer?: number;
  // The exported controls are white alpha masks. Scale RGB without changing alpha.
  private darkIcon: ColorFilter = new ColorFilter([
    39 / 255, 0, 0, 0, 0,
    0, 48 / 255, 0, 0, 0,
    0, 0, 46 / 255, 0, 0,
    0, 0, 0, 1, 0
  ]);
  private whiteIcon: ColorFilter = new ColorFilter([
    1, 0, 0, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0
  ]);
  @State private viewportWidth: number = 190;
  @State private viewportHeight: number = 250;
  @State private layoutReady: boolean = false;
  @State private systemBottom: number = 0;
  private viewportX: number = 0;
  private viewportY: number = 0;
  private hostWindow?: window.Window;
  private onInsets = () => this.updateViewport();
  private updateViewport(): void {
    let left = 0, top = 0, right = this.viewportWidth, bottom = this.viewportHeight;
    let systemBottom = 0;
    const w = this.hostWindow;
    if (w) {
      const ui = this.getUIContext();
      const rect = w.getWindowProperties().windowRect;
      for (const type of [window.AvoidAreaType.TYPE_SYSTEM, window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR,
        window.AvoidAreaType.TYPE_CUTOUT, window.AvoidAreaType.TYPE_KEYBOARD]) {
        const area = w.getWindowAvoidArea(type);
        left = Math.max(left, ui.px2vp(area.leftRect.width) - this.viewportX);
        top = Math.max(top, ui.px2vp(area.topRect.height) - this.viewportY);
        right = Math.min(right, ui.px2vp(rect.width - area.rightRect.width) - this.viewportX);
        bottom = Math.min(bottom, ui.px2vp(rect.height - area.bottomRect.height) - this.viewportY);
        if (type !== window.AvoidAreaType.TYPE_KEYBOARD) {
          systemBottom = Math.max(systemBottom, this.viewportHeight - bottom);
        }
      }
    }
    this.onDisplay?.();
    this.systemBottom = systemBottom;
    this.insetX = left; this.insetY = top;
    this.widthVp = Math.max(0, right - left); this.heightVp = Math.max(0, bottom - top);
  }
  private originX: number = 0;
  private originY: number = 0;
  private ticket: number = 0;

  aboutToAppear(): void {
    // UIContext identifies this component's own window even if a different
    // window was opened more recently in the same Ability.
    const name = this.getUIContext().getWindowName();
    if (name) {
      try {
        this.hostWindow = window.findWindow(name);
        this.hostWindow.on('avoidAreaChange', this.onInsets);
        this.updateViewport();
      } catch (_) { /* The presenter may already be closing. */ }
    }
    this.ticket = CustomerRtcHost.shared.attach((state: HostSnapshot) => {
      if (this.state.sessionId !== state.sessionId) {
        this.stopRemoteTracking();
        this.landscapeSide = 90;
        this.heldAngle = Number.NaN;
        this.displayAngle = 0;
        this.miniDragged = false;
        this.x = 8; this.y = 24;
      }
      if (this.state.sessionId !== state.sessionId || !state.canControl || state.mode !== 'full' ||
          state.probe || !state.showsCallSurface || state.phase === 'ending') {
        this.qualityMenuOpen = false;
      }
      if (this.state.sessionId !== state.sessionId || state.mode !== 'full' || state.phase === 'ending' ||
          !state.showsCallSurface || state.cameraEnabled) { this.clearCameraNotice(); }
      this.localAspect = CustomerRtcHost.shared.localAspect;
      this.remoteAspect = CustomerRtcHost.shared.remoteAspect;
      this.updateWeakNotice(state);
      this.state = state;
      this.syncRemoteTracking(state);
      this.updateLandscapeSide();
      this.updateClock();
    }, this.hostWindow);
  }
  aboutToDisappear(): void {
    this.stopRemoteTracking();
    this.qualityMenuOpen = false;
    this.stopClock();
    this.clearCameraNotice();
    this.updateWeakNotice(new HostSnapshot());
    try { this.hostWindow?.off('avoidAreaChange', this.onInsets); } catch (_) {}
    this.hostWindow = undefined;
    CustomerRtcHost.shared.detach(this.ticket);
  }
  private mini(): boolean { return this.state.mode === 'mini'; }
  private syncRemoteTracking(state: HostSnapshot): void {
    // A remote avatar replaces the video when the peer turns off their camera.
    if (!state.sessionId || state.mode !== 'full' || !state.showsCallSurface || state.probe ||
        state.admissionPending || state.phase === 'ending' || CustomerRtcHost.shared.isBackground) {
      this.stopRemoteTracking();
      return;
    }
    if (this.onGravity) { return; }
    const listener = (data: sensor.GravityResponse): void => {
      if (this.onGravity !== listener) { return; }
      const next = remoteViewingAngle(data.x, data.y, this.heldAngle);
      if (Number.isFinite(next) && this.heldAngle !== next) {
        this.heldAngle = next;
        this.updateLandscapeSide();
      }
    };
    this.onGravity = listener;
    try {
      sensor.on(sensor.SensorId.GRAVITY, listener);
    } catch (_) {
      this.onGravity = undefined;
      return;
    }
    const update = (): void => {
      if (this.onGravity !== listener) { return; }
      try {
        const id = this.hostWindow?.getWindowProperties().displayId;
        const screen = id === undefined ? display.getDefaultDisplaySync() : display.getDisplayByIdSync(id);
        this.displayAngle = screen.rotation * 90;
        this.updateLandscapeSide();
      } catch (_) { /* Keep the last known angle during a display handoff. */ }
    };
    update();
    try {
      display.on('change', update);
      this.onDisplay = update;
    } catch (_) { /* A locked display does not require change notifications. */ }
  }
  private stopRemoteTracking(): void {
    const listener = this.onGravity;
    const update = this.onDisplay;
    this.onGravity = undefined;
    this.onDisplay = undefined;
    if (listener) { try { sensor.off(sensor.SensorId.GRAVITY, listener); } catch (_) {} }
    if (update) { try { display.off('change', update); } catch (_) {} }
  }
  private viewingAngle(): number {
    // OHOS reports rotation 3 when the device top points left (+90°).
    // With no stable sample yet, stay upright in the current window.
    return Number.isFinite(this.heldAngle) ? (this.heldAngle + this.displayAngle + 540) % 360 - 180 : 0;
  }
  private updateLandscapeSide(): void {
    if (!this.state.requestedLandscape) { this.landscapeSide = 90; return; }
    const angle = this.viewingAngle();
    if (Math.abs(angle) === 90) { this.landscapeSide = angle; }
  }
  private landscapeMode(): boolean {
    return this.state.requestedLandscape ?? (this.viewportWidth > this.viewportHeight);
  }
  private panelAngle(): number {
    if (this.mini() || this.state.requestedLandscape === undefined ||
      this.state.requestedLandscape === (this.viewportWidth > this.viewportHeight)) { return 0; }
    if (this.state.requestedLandscape) { return this.landscapeSide; }
    return this.displayAngle === 90 ? 90 : -90;
  }
  private streamAngle(role: string): number {
    if (this.mini()) { return 0; }
    // The SDK owns the local camera's orientation. Only the remote image
    // needs the viewer's direction. Both cancel the surrounding panel turn.
    const target = role === 'local' ? 0 : this.viewingAngle();
    return (target - this.panelAngle() + 540) % 360 - 180;
  }
  private label(): string {
    if (this.state.restartRequired) { return '请退出并重新打开 App'; }
    if (this.state.errorCode === 'cleanupFailed') { return '通话尚未结束，请重试'; }
    if (this.state.canRefreshToken || this.state.errorCode === 'tokenRefreshFailed') { return '通话连接异常'; }
    if (this.state.bindingFailed) { return '视频画面加载失败'; }
    if (this.state.errorCode) { return this.state.controlErrorLabel || '操作未成功'; }
    if (this.state.probe) { return '窗口测试 · 无媒体'; }
    if (this.state.phase === 'ending') { return '正在结束通话'; }
    if (this.state.phase === 'connected') { return '视频通话'; }
    if (this.state.phase === 'reconnecting') { return '网络重连中'; }
    return '等待连接';
  }
  private clamp(value: number, max: number): number { return Math.max(0, Math.min(value, max)); }
  private stopClock(): void {
    if (this.clock >= 0) { clearTimeout(this.clock); this.clock = -1; }
  }
  private updateClock(): void {
    this.stopClock();
    this.now = monotonicMs();
    if (this.state.phase === 'ending' || !this.state.sessionId || this.state.displayDurationMs < 0) { return; }
    if (this.state.mode !== 'full' && !this.state.timedCard) { return; }
    this.clock = setTimeout(() => this.updateClock(), this.state.nextTickMs(this.now));
  }
  private updateWeakNotice(state: HostSnapshot): void {
    if (this.noticeTimer !== undefined) { clearTimeout(this.noticeTimer); this.noticeTimer = undefined; }
    const remaining = CustomerRtcHost.shared.weakNoticeRemainingMs;
    this.weakNotice = remaining > 0 ? state.weakNotice : '';
    if (this.weakNotice) {
      this.noticeTimer = setTimeout(() => { this.weakNotice = ''; this.noticeTimer = undefined; }, remaining);
    }
  }
  private panelWidth(): number {
    return this.mini() ? Math.min(this.state.compactCard ? 84 : 190, this.widthVp) : (this.panelAngle() !== 0 ? this.heightVp : this.widthVp);
  }
  private panelHeight(): number {
    return this.mini() ? Math.min(this.state.compactCard ? 150 : 250, this.heightVp) : (this.panelAngle() !== 0 ? this.widthVp : this.heightVp);
  }
  // The media canvas includes the system bars. Interactive controls and the
  // floating inset use the intersection with the window's reported safe area.
  private canvasWidth(): number {
    return this.mini() ? this.panelWidth() : (this.panelAngle() !== 0 ? this.viewportHeight : this.viewportWidth);
  }
  private canvasHeight(): number {
    return this.mini() ? this.panelHeight() : (this.panelAngle() !== 0 ? this.viewportWidth : this.viewportHeight);
  }
  private safeX(): number {
    if (this.mini()) { return 0; }
    if (this.panelAngle() === 0) { return this.insetX; }
    return this.panelAngle() < 0 ? this.viewportHeight - this.insetY - this.heightVp : this.insetY;
  }
  private safeY(): number {
    if (this.mini()) { return 0; }
    if (this.panelAngle() === 0) { return this.insetY; }
    return this.panelAngle() < 0 ? this.insetX : this.viewportWidth - this.insetX - this.widthVp;
  }
  private secondaryWidth(): number {
    if (this.state.compactCard) { return this.panelWidth(); }
    if (this.mini()) { return Math.min(84, this.panelWidth() * 0.24); }
    return Math.min(84, Math.max(0, this.panelWidth() - 32), this.panelHeight() * 0.28 * 84 / 150);
  }
  private secondaryHeight(): number {
    if (this.state.compactCard) { return this.panelHeight(); }
    return this.mini() ? Math.min(150, this.panelHeight() * 0.28) : this.secondaryWidth() * 150 / 84;
  }
  private secondaryX(): number {
    return this.safeX() + Math.max(0, this.panelWidth() - this.secondaryWidth() - (this.mini() ? 10 : 16));
  }
  private secondaryY(): number {
    return this.mini() ? Math.max(0, this.panelHeight() - 44 - this.secondaryHeight()) :
      this.safeY() + Math.min(this.panelHeight() / 4, Math.max(48, 105 - this.safeY()));
  }
  private isInset(role: string): boolean {
    return !this.state.compactCard && role !== this.state.primaryVideo;
  }
  private panelX(): number {
    if (!this.mini()) { return (this.viewportWidth - this.canvasWidth()) / 2; }
    const room = this.widthVp - this.panelWidth();
    const x = this.state.compactCard && !this.miniDragged ? room - 16 : this.x;
    return this.insetX + this.clamp(x, room);
  }
  private panelY(): number {
    if (!this.mini()) { return (this.viewportHeight - this.canvasHeight()) / 2; }
    const room = this.heightVp - this.panelHeight();
    const y = this.state.compactCard && !this.miniDragged ? 105 - this.viewportY - this.insetY : this.y;
    return this.insetY + this.clamp(y, room);
  }
  private send(action: string): void {
    CustomerRtcHost.shared.action(this.ticket, this.state.sessionId, action,
      action === 'toggleOrientation' ? !this.landscapeMode() : undefined);
  }
  private clearCameraNotice(): void {
    if (this.cameraNoticeTimer !== undefined) {
      clearTimeout(this.cameraNoticeTimer);
      this.cameraNoticeTimer = undefined;
    }
    this.cameraNotice = false;
  }
  private tapControl(action: string): void {
    if (!this.controlEnabled(action)) { return; }
    if (action === 'switchCamera' && !this.state.cameraEnabled) {
      if (!this.cameraNotice) {
        this.cameraNotice = true;
        this.cameraNoticeTimer = setTimeout(() => this.clearCameraNotice(), 1800);
      }
      return;
    }
    this.send(action);
  }
  private endLabel(): string {
    if (this.state.errorCode === 'cleanupFailed' && !this.state.restartRequired) { return '再次挂断'; }
    if (this.state.probe) { return '结束测试'; }
    return this.state.showsCallSurface ? '挂断' : '取消';
  }
  private headsetActive(): boolean {
    return this.state.audioRoute === 'bluetooth' || this.state.audioRoute === 'wired';
  }
  private speakerLabel(): string {
    if (this.headsetActive()) { return this.state.audioRoute === 'bluetooth' ? '蓝牙设备' : '有线耳机'; }
    return this.state.speaker ? '扬声器已开' : '扬声器已关';
  }
  private hasNotice(): boolean {
    return this.state.restartRequired || this.state.canRefreshToken || !!this.state.errorCode || this.state.bindingFailed ||
      this.state.phase === 'reconnecting' || this.state.phase === 'ending';
  }
  private activeControl(action: string): boolean {
    if (action === 'toggleMuted') { return !this.state.muted && !this.state.microphoneCaptureFailed; }
    if (action === 'toggleSpeaker') { return !this.headsetActive() && this.state.speaker; }
    return action === 'toggleCamera' && this.state.cameraEnabled && !this.state.cameraCaptureFailed;
  }
  private controlLabel(action: string): string {
    switch (action) {
      case 'toggleMuted':
        return this.state.microphoneCaptureFailed ? '麦克风异常' : (this.state.muted ? '麦克风已关' : '麦克风已开');
      case 'toggleSpeaker': return this.speakerLabel();
      case 'toggleCamera':
        return this.state.cameraCaptureFailed ? '摄像头异常' : (this.state.cameraEnabled ? '摄像头已开' : '摄像头已关');
      case 'toggleOrientation': return this.landscapeMode() ? '切换竖屏' : '切换横屏';
      case 'switchCamera': return '翻转摄像头';
      default: return this.endLabel();
    }
  }
  private controlEnabled(action: string): boolean {
    if (action === 'toggleSpeaker' && this.headsetActive()) { return false; }
    if (action === 'toggleOrientation') { return this.state.canToggleOrientation; }
    if (action === 'hangup') {
      return !this.state.restartRequired && (this.state.phase !== 'ending' || this.state.errorCode === 'cleanupFailed');
    }
    return this.state.canControl;
  }
  private controlsWidth(): number { return Math.min(327, this.panelWidth()); }
  private controlDiameter(): number { return this.panelHeight() < 340 ? 36 : 55; }
  private controlIconSize(): number { return this.panelHeight() < 340 ? 20 : 27.5; }
  private controlBottom(): number {
    return this.panelHeight() < 340 ? 4 : Math.max(6, 39 - (this.viewportHeight - this.insetY - this.heightVp));
  }
  @Builder
  actionButton(icon: Resource, action: string) {
    // Keep the same column and icon bounds across route, mute and camera changes.
    Column({ space: this.panelHeight() < 340 ? 3 : 8 }) {
      Stack({alignContent: Alignment.Center}) {
        Image(icon).width(this.controlIconSize()).height(this.controlIconSize())
          .objectFit(ImageFit.Contain).colorFilter(this.activeControl(action) ? this.darkIcon : this.whiteIcon)
      }.width(this.controlDiameter()).height(this.controlDiameter())
        .linearGradient({ angle: 149, colors: action === 'hangup'
          ? [['#E6FF5360', 0.17], ['#FFFF3141', 0.87]] : (this.activeControl(action) ? [['#F0FFFFFF', 0], ['#F0FFFFFF', 1]] : [['#4DFFFFFF', 0], ['#4DFFFFFF', 1]]) }).borderRadius(33)
      Text(this.controlLabel(action)).width('100%').height(18).textAlign(TextAlign.Center)
        .fontColor(Color.White).maxFontSize(13).minFontSize(10).lineHeight(18).maxLines(1)
    }.width(this.controlsWidth() / 3).alignItems(HorizontalAlign.Center)
      .enabled(this.controlEnabled(action)).accessibilityText(this.controlLabel(action))
      .stateStyles({
        normal: { .opacity(action === 'switchCamera' && !this.state.cameraEnabled ? 0.52 : 1) },
        pressed: { .opacity(0.72) },
        disabled: { .opacity(0.52) }
      })
      .onClick(() => this.tapControl(action))
  }
  @Builder
  endControl() {
    this.actionButton($r('app.media.call_end'), 'hangup')
  }
  private serviceAvatarDiameter(): number {
    return Math.min(100, this.panelHeight() * 0.19);
  }
  @Builder
  avatar(fixedDiameter?: number) {
    // The subwindow can still be zero-sized when the builder runs. Read the
    // panel size in the image attributes so ArkUI tracks subsequent resizes.
    Image($r('app.media.service_avatar'))
      .width((fixedDiameter ?? this.serviceAvatarDiameter()) * 1.295)
      .height((fixedDiameter ?? this.serviceAvatarDiameter()) * 1.295)
      .objectFit(ImageFit.Contain).accessibilityText('客服头像')
  }
  @Builder
  personalAvatar(diameter: number) {
    Stack({alignContent: Alignment.Center}) {
      Circle().width(diameter).height(diameter).fill('#647974')
      Circle().width(diameter * 0.33).height(diameter * 0.33).fill('#DEEBE7')
        .position({x: diameter * 0.335, y: diameter * 0.2})
      Ellipse().width(diameter * 0.75).height(diameter * 0.68).fill('#DEEBE7')
        .position({x: diameter * 0.125, y: diameter * 0.6})
      if (this.state.localAvatarPath) {
        Image(fileUri.getUriFromPath(this.state.localAvatarPath)).width(diameter).height(diameter).objectFit(ImageFit.Cover)
      }
    }.width(diameter).height(diameter).borderRadius(diameter / 2).clip(true).accessibilityText('用户头像')
  }
  @Builder
  waiting() {
    Stack({ alignContent: Alignment.Center }) {
      // Reserve the entire 259px export instead of scaling beyond a clipped
      // 200px box. Split the extra margin evenly to keep the queue label fixed.
      Column({ space: 20 - this.serviceAvatarDiameter() * 0.1475 }) {
        this.avatar()
        Text(this.state.queueLabel || '已成功进入视频客服，即将开始视频通话').fontSize(15).lineHeight(21).fontColor(Color.White)
          .textAlign(TextAlign.Center).width(Math.min(216, this.panelWidth() * 0.86))
      }.position({ x: '50%', y: (this.panelHeight() < 360 ? 48 : Math.max(54, this.viewportHeight * 250 / 812 - this.insetY))
        - this.serviceAvatarDiameter() * 0.1475 })
        .markAnchor({ x: '50%', y: 0 })
      Column() { this.endControl() }.position({ x: '50%', y: this.panelHeight() - this.controlBottom() })
        .markAnchor({ x: '50%', y: '100%' })
    }.width('100%').height('100%')
  }
  private headerTop(): number {
    const height = this.panelAngle() !== 0 ? this.viewportWidth : this.viewportHeight;
    const safeTop = this.panelAngle() !== 0 ? this.safeY() : this.viewportY + this.insetY;
    return height < 400 ? 0 : Math.max(0, 44 - safeTop);
  }
  @Builder
  qualityItem(label: string, quality: string) {
    Button(label, { type: ButtonType.Normal })
      .width('100%').height(53).padding(0).backgroundColor(Color.White)
      .fontSize(15).fontColor(this.state.quality === quality ? '#008781' : '#22292A')
      .fontWeight(this.state.quality === quality ? 600 : 400)
      .accessibilitySelected(this.state.quality === quality)
      .onClick(() => {
        if (!this.qualityMenuOpen) { return; }
        this.qualityMenuOpen = false;
        if (this.state.canControl && this.state.quality !== quality) {
          this.send(quality === 'hd' ? 'setQualityHd' : 'setQualitySd');
        }
      })
  }
  @Builder
  qualityMenu() {
    Stack().width('100%').height('100%').backgroundColor(Color.Transparent)
      .accessibilityLevel('no').hitTestBehavior(HitTestMode.Block)
      .onClick(() => { this.qualityMenuOpen = false; })
    Stack({ alignContent: Alignment.Center }) {
      Column() {
        this.qualityItem('标清', 'sd')
        this.qualityItem('高清', 'hd')
      }.width('100%')
      Divider().strokeWidth(0.5).color('#12000000').width(Math.max(0, Math.min(120, this.panelWidth()) - 40))
        .hitTestBehavior(HitTestMode.None)
    }.width(Math.min(120, this.panelWidth())).backgroundColor(Color.White)
      .borderRadius(20).clip(true).shadow({ radius: 4, offsetY: 2, color: '#33000000' })
      .position({
        x: Math.max(0, this.panelWidth() - 132),
        y: Math.min(this.headerTop() + Math.min(60, this.panelHeight() / 3), Math.max(0, this.panelHeight() - 106))
      })
  }
  @Builder
  controls() {
    Column({ space: this.panelHeight() < 340 ? 3 : 20 }) {
      Row() {
        this.actionButton($r('app.media.call_mic'), 'toggleMuted')
        this.actionButton($r('app.media.call_speaker'), 'toggleSpeaker')
        this.actionButton($r('app.media.call_camera'), 'toggleCamera')
      }.width('100%')
      Row() {
        this.actionButton($r('app.media.call_rotate'), 'toggleOrientation')
        this.endControl()
        this.actionButton($r('app.media.call_flip'), 'switchCamera')
      }.width('100%')
    }.width(this.controlsWidth()).padding({ top: 8, bottom: this.controlBottom() })
  }
  @Builder
  fullChrome() {
    if (!this.state.showsCallSurface) {
      this.waiting()
    } else {
      if (this.state.probe) {
        Column() { this.endControl() }.position({x: '50%', y: this.panelHeight() - 20}).markAnchor({x: '50%', y: '100%'})
      } else {
        Column() { this.controls() }.position({ x: '50%', y: '100%' }).markAnchor({ x: '50%', y: '100%' })
      }
    }
    Row() {
      Button() {
        Image($r('app.media.call_minimize_connected'))
          .width(24).height(24).colorFilter(this.whiteIcon)
      }.type(ButtonType.Circle).backgroundColor(Color.Transparent).width(44).height(44).accessibilityText('缩小窗口').onClick(() => this.send('minimize'))
      Blank()
      if (this.state.showsCallSurface && !this.state.probe) {
        Button() {
          Row({space: 4}) {
            Text(this.state.quality === 'hd' ? '高清' : this.state.quality === 'sd' ? '标清' : '清晰度')
              .fontSize(15).fontColor(Color.White)
            Image($r('app.media.call_quality_arrow')).width(9).height(9).colorFilter(this.whiteIcon)
          }
        }.width(84).height(44).padding(0).backgroundColor(Color.Transparent).accessibilityText('选择清晰度')
          .enabled(this.state.canControl).onClick(() => { this.qualityMenuOpen = true; })
      }
    }.width('100%').height(44).alignItems(VerticalAlign.Center).position({x: 0, y: this.headerTop()})
    if (this.state.showsCallSurface) {
      Column({ space: 2 }) {
        Text(this.state.connectedDurationMs >= 0 ? this.state.durationLabel(this.now) :
          (this.state.probe ? '窗口测试 · 无媒体' : '媒体预览')).fontColor(Color.White).fontSize(17).fontWeight(FontWeight.Medium)
          .height(24).textAlign(TextAlign.Center).maxLines(1)
        if (this.state.connectedDurationMs >= 0) {
          Text('通话时长').height(24).fontColor(Color.White).fontSize(13).textAlign(TextAlign.Center)
        }
      }.alignItems(HorizontalAlign.Center)
        // Full-media midpoint, even if the notch and navigation insets differ.
        // The 24vp time row shares the 44vp controls' centre. Caption is separate.
        .position({ x: this.canvasWidth() / 2 - this.safeX(), y: this.headerTop() + 10 })
        .markAnchor({x: '50%', y: 0}).hitTestBehavior(HitTestMode.None)
    }
    if (this.hasNotice()) {
      Row() {
        Text(this.label()).fontColor(Color.White).fontSize(13)
        if (this.state.canRefreshToken) {
          Button('重试').fontSize(13).onClick(() => this.send('refreshToken'))
        } else if (this.state.bindingFailed && this.state.canControl) {
          Button('恢复画面').fontSize(13).onClick(() => this.send('rebindVideo'))
        }
      }.padding(5).backgroundColor('#BA383431').borderRadius(8).position({ x: '50%', y: this.headerTop() + 64 }).markAnchor({x: '50%', y: 0})
    }
    if (this.qualityMenuOpen) { this.qualityMenu() }
    if (this.cameraNotice) {
      Text('摄像头已关闭，无法翻转').fontColor(Color.White).fontSize(14)
        .padding({ left: 16, right: 16, top: 10, bottom: 10 }).borderRadius(18).backgroundColor('#DD283332')
        .position({ x: '50%', y: '50%' }).markAnchor({ x: '50%', y: '50%' }).hitTestBehavior(HitTestMode.None)
    }
  }
  private startMiniDrag(): void {
    this.originX = this.panelX() - this.insetX;
    this.originY = this.panelY() - this.insetY;
    this.x = this.originX; this.y = this.originY;
    this.miniDragged = true;
  }
  private moveMiniDrag(event: GestureEvent): void {
    this.x = this.clamp(this.originX + event.offsetX, this.widthVp - this.panelWidth());
    this.y = this.clamp(this.originY + event.offsetY, this.heightVp - this.panelHeight());
  }
  private dockMini(): void {
    const room = this.widthVp - this.panelWidth();
    const inset = this.state.compactCard ? Math.min(16, room / 2) : 0;
    this.x = this.x < room / 2 ? inset : room - inset;
  }
  private cardWidth(): number { return this.mini() ? this.panelWidth() : this.secondaryWidth(); }
  private cardHeight(): number { return this.mini() ? this.panelHeight() : this.secondaryHeight(); }
  private cardHasPicture(): boolean {
    return this.state.cardAvatarRole === undefined;
  }
  // The 259px asset includes transparent padding around a 180px portrait.
  private cardAvatarScale(): number {
    return Math.min(58, this.cardWidth() * 0.7, this.cardHeight() * 0.5) / 180;
  }
  private portraitScale(inset: boolean): number {
    return inset ? this.cardAvatarScale() : this.serviceAvatarDiameter() / 200;
  }
  @Builder
  remotePortrait(inset: boolean) {
    // The face centre is 15.5 source pixels above the asset centre. Translate
    // inside the rotating square to keep the optical centre still on every turn.
    Stack({ alignContent: Alignment.Center }) {
      Image($r('app.media.service_avatar')).width(180 * this.portraitScale(inset)).aspectRatio(1)
        .scale({ x: 259 / 180, y: 259 / 180 }).objectFit(ImageFit.Contain)
        .translate({ y: 15.5 * this.portraitScale(inset) }).accessibilityText('客服头像')
    }.width(180 * this.portraitScale(inset)).height(180 * this.portraitScale(inset))
      .rotate({ angle: this.streamAngle('remote') })
  }
  private cardCenterY(): number {
    // Only the floating mini card reserves space for a footer.
    return this.cardHeight() * (this.mini() ? 64 / 150 : 0.5) - 1.5;
  }
  private cardCaption(): string {
    if (!this.mini()) { return ''; }
    if (this.state.timedCard) { return this.state.durationLabel(this.now); }
    if (this.state.probe) { return '无媒体测试'; }
    return '等待接听';
  }
  @Builder
  cardFace() {
    Stack({ alignContent: Alignment.Center }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.state.cardAvatarRole === 'local') {
          Stack() { this.personalAvatar(180 * this.cardAvatarScale()) }
            .width(180 * this.cardAvatarScale()).height(180 * this.cardAvatarScale())
            .position({ x: '50%', y: this.cardCenterY() })
            .markAnchor({ x: '50%', y: '50%' })
        } else if (this.state.cardAvatarRole === 'remote') {
          Stack() { this.remotePortrait(true) }
            .position({ x: '50%', y: this.cardCenterY() })
            .markAnchor({ x: '50%', y: '50%' })
        }
        if (this.mini()) {
          Text(this.cardCaption()).width('100%').height(Math.min(28, this.cardHeight()))
            .fontSize(14).fontWeight(FontWeight.Medium).fontColor(Color.White).maxLines(1)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.state.timedCard || this.state.probe ? '#6609403D' : '#66455353')
            .position({ x: 0, y: '100%' }).markAnchor({ x: 0, y: '100%' })
        }
      }.width(Math.max(0, this.cardWidth() - 3)).height(Math.max(0, this.cardHeight() - 3))
        .borderRadius(18.5).clip(true)
        .linearGradient({ angle: 180, colors: this.cardHasPicture() ? [['#00000000', 0], ['#00000000', 1]] :
          (!this.mini() || this.state.timedCard || this.state.probe ? [['#70C2BE', 0], ['#53908D', 1]] : [['#222D2D', 0], ['#273434', 1]]) })
      if (this.cardHasPicture()) {
        Rect().width('100%').height('100%').radius(20).fill(Color.Transparent)
          .stroke('#BFFFFFFF').strokeWidth(3).hitTestBehavior(HitTestMode.None)
      }
    }.width('100%').height('100%').borderRadius(20).clip(true)
      .linearGradient({ angle: 180, colors: this.cardHasPicture() ? [['#00000000', 0], ['#00000000', 1]] :
        [['#B3FFFFFF', 0], ['#CCFFFFFF', 1]] })
  }
  @Builder
  serviceMiniCard() {
    Stack() { this.cardFace() }.width('100%').height('100%')
      .accessibilityGroup(true).accessibilityText((this.state.timedCard ? '通话时长 ' : '') + this.cardCaption() + '，恢复全屏')
      .onClick(() => this.send('restore'))
      .gesture(PanGesture().onActionStart(() => this.startMiniDrag())
        .onActionUpdate((event: GestureEvent) => this.moveMiniDrag(event)).onActionEnd(() => this.dockMini()))
  }
  @Builder
  miniChrome() {
    Column() {
      Text(this.label()).width('100%').height(32).fontColor(Color.White)
        .textAlign(TextAlign.Center).backgroundColor('#263342')
        .gesture(PanGesture().onActionStart(() => this.startMiniDrag())
          .onActionUpdate((event: GestureEvent) => this.moveMiniDrag(event)).onActionEnd(() => this.dockMini()))
      Blank().width('100%').onClick(() => this.send('restore'))
      Row({ space: 4 }) {
        Button('全屏').fontSize(14).onClick(() => this.send('restore'))
        Button(this.endLabel()).fontSize(14).enabled(!this.state.restartRequired).onClick(() => this.send('hangup'))
      }.height(42)
    }.width('100%').height('100%')
  }
  private placement(role: string): VideoPlacement {
    return new VideoPlacement(role === 'local' ? this.localAspect : this.remoteAspect,
      this.canvasWidth(), this.canvasHeight(),
      this.isInset(role) ? this.secondaryWidth() : this.canvasWidth(),
      this.isInset(role) ? this.secondaryHeight() : this.canvasHeight(),
      this.streamAngle(role));
  }
  @Builder
  streamLayer(role: string, session: string) {
    Stack({ alignContent: Alignment.Center }) {
      // Rotate within the clip. Keep the card, hit target and SDK bindings fixed.
      Stack() {
        HostVideo({ role: role, session: session, ticket: this.ticket }).width('100%').height('100%')
      }.width(this.placement(role).width).height(this.placement(role).height)
        .scale({ x: this.placement(role).scale, y: this.placement(role).scale })
        .rotate({ angle: this.placement(role).angle })
        .renderFit(RenderFit.RESIZE_COVER)
      if (this.state.showsCameraOffBackground(role) || (this.mini() && role === 'local' && !this.state.cameraEnabled)) {
        Stack({alignContent: Alignment.Center}) {
          if (this.state.showsCameraOffBackground(role)) {
            Image($r('app.media.call_camera_off_background')).width('100%').height('100%')
              .objectFit(ImageFit.Cover).accessibilityLevel('no').hitTestBehavior(HitTestMode.None)
          }
          if (role === 'local') {
            this.personalAvatar(this.isInset(role) ? Math.min(58, this.secondaryWidth() * 0.7) : Math.min(100, this.panelHeight() * 0.19))
          } else {
            this.remotePortrait(false)
          }
        }.width('100%').height('100%').backgroundColor('#1D2626')
      }
    }.width(this.isInset(role) ? this.secondaryWidth() : this.canvasWidth())
      .height(this.isInset(role) ? this.secondaryHeight() : this.canvasHeight())
      .position({x: this.isInset(role) ? this.secondaryX() : 0, y: this.isInset(role) ? this.secondaryY() : 0})
      .opacity(this.state.compactCard && role === 'local' ? 0 : 1)
      .borderRadius(this.state.compactCard ? 20 : (this.isInset(role) ? (this.mini() ? 12 : 20) : 0)).clip(true)
      .zIndex(this.isInset(role) ? 1 : 0).hitTestBehavior(HitTestMode.None)
  }
  @Builder
  videoLayers(session: string) {
    Stack({ alignContent: Alignment.TopStart }) {
      // Each RTC role owns one XComponent for the session, independent of its frame.
      this.streamLayer('local', session)
      this.streamLayer('remote', session)
      if (!this.state.compactCard) {
        Stack() {
          if (!this.mini()) {
            this.cardFace()
          } else if (this.state.primaryVideo === 'local' && !this.state.remoteVideo) {
            Stack() {
              Column() { this.avatar(32) }.position({x: '50%', y: '42%'}).markAnchor({x: '50%', y: '50%'})
            }.width('100%').height('100%').linearGradient({angle: 180, colors: [['#70C2BE', 0], ['#53908D', 1]]})
          }
        }.width(this.secondaryWidth()).height(this.secondaryHeight()).borderRadius(this.mini() ? 12 : 20).clip(true)
          .position({x: this.secondaryX(), y: this.secondaryY()}).zIndex(2).hitTestBehavior(HitTestMode.None)
      }
    }.width('100%').height('100%').hitTestBehavior(HitTestMode.None)
  }
  @Builder
  swapTarget() {
    Button(this.state.primaryVideo === 'local' ? '切换到对方主画面' : '切换到本机主画面',
      { type: ButtonType.Normal, stateEffect: false })
      .backgroundColor(Color.Transparent).fontColor(Color.Transparent).padding(0)
      .width(this.secondaryWidth()).height(this.secondaryHeight()).borderRadius(20)
      .position({x: this.secondaryX(), y: this.secondaryY()})
      .onClick(() => this.send('swapVideo'))
  }
  // System indicators keep their physical edge when the user rotates the call UI.
  @Builder
  systemBarScrim(inset: number, x: number, y: number, angle: number, side: boolean) {
    Column().width(side ? inset + 8 : this.viewportWidth).height(side ? this.viewportHeight : inset + 8)
      .linearGradient({angle: angle,
        colors: [['#8A000000', 0], ['#8A000000', inset / (inset + 8)], ['#00000000', 1]]})
      .position({x: x, y: y}).hitTestBehavior(HitTestMode.None)
  }
  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.state.sessionId && !this.state.admissionPending) {
        ForEach([this.state.sessionId], (session: string) => {
          Stack({ alignContent: Alignment.Center }) {
            if (!this.state.probe) { this.videoLayers(session) }
            if (this.state.compactCard) { this.serviceMiniCard() }
            else if (this.mini()) { this.miniChrome() } else {
              if (!this.state.showsCallSurface) {
                Image($r('app.media.call_wait_background')).width('100%').height('100%').objectFit(ImageFit.Cover)
              } else {
                Column().width('100%').height('100%').linearGradient({angle: 180,
                  colors: [['#B3000000', 0], ['#00000000', 0.186], ['#00000000', 0.645], ['#B3000000', 1]]})
                  .hitTestBehavior(HitTestMode.Transparent)
              }
              Stack({ alignContent: Alignment.Center }) {
                if (this.layoutReady) { this.fullChrome() }
              }
                .width(this.panelWidth()).height(this.panelHeight())
                .position({x: this.safeX(), y: this.safeY()}).hitTestBehavior(HitTestMode.Transparent)
            }
            if (!this.mini() && this.state.canSwapVideo && this.state.showsCallSurface && !this.state.probe &&
                !this.qualityMenuOpen) { this.swapTarget() }
          }.width(this.canvasWidth()).height(this.canvasHeight())
            .backgroundColor(this.state.compactCard ? Color.Transparent : '#1D2626')
            .borderRadius(this.state.compactCard ? 20 : (this.mini() ? 12 : 0)).clip(true)
            .rotate({angle: this.panelAngle()})
            .position({ x: this.panelX(), y: this.panelY() })
        }, (session: string) => session)
        if (!this.mini()) {
          if (this.panelAngle() !== 0 && this.insetY > 0) {
            this.systemBarScrim(this.insetY, 0, 0, 180, false)
          }
          if (this.panelAngle() !== 0 && this.systemBottom > 0) {
            this.systemBarScrim(this.systemBottom, 0, this.viewportHeight - this.systemBottom - 8, 0, false)
          }
          if (this.insetX > 0) {
            this.systemBarScrim(this.insetX, 0, 0, 90, true)
          }
          if (this.viewportWidth - this.insetX - this.widthVp > 0) {
            this.systemBarScrim(this.viewportWidth - this.insetX - this.widthVp, this.insetX + this.widthVp - 8, 0, 270, true)
          }
        }
        if (this.weakNotice && !this.cameraNotice) {
          Text(this.weakNotice).fontColor(Color.White).fontSize(14)
            .padding({left: 16, right: 16, top: 10, bottom: 10}).borderRadius(18).backgroundColor('#DD283332')
            .position({x: this.insetX + this.widthVp / 2, y: this.insetY + this.heightVp / 2})
            .markAnchor({x: '50%', y: '50%'}).hitTestBehavior(HitTestMode.None)
        }
      }
    }.width('100%').height('100%')
      .hitTestBehavior(HitTestMode.None)
      .expandSafeArea(this.state.sessionId && !this.mini() ? [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT] : [],
        this.state.sessionId && !this.mini() ? [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END] : [])
      .onAreaChange((_old: Area, area: Area) => {
        this.viewportX = Number(area.globalPosition.x);
        this.viewportY = Number(area.globalPosition.y);
        this.viewportWidth = Number(area.width); this.viewportHeight = Number(area.height);
        this.updateViewport();
        this.layoutReady = this.viewportWidth > 0 && this.viewportHeight > 0;
      })
  }
}
