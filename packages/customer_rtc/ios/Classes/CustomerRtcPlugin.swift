import Flutter
import UIKit
import CallKit
import AVFoundation
import AgoraRtcKit

struct SystemPhoneCall {
  let uuid: UUID
  let ended, connected, outgoing, held: Bool

  init(uuid: UUID, ended: Bool, connected: Bool, outgoing: Bool, held: Bool) {
    self.uuid = uuid; self.ended = ended; self.connected = connected; self.outgoing = outgoing; self.held = held
  }

  init(_ call: CXCall) {
    self.init(uuid: call.uuid, ended: call.hasEnded, connected: call.hasConnected, outgoing: call.isOutgoing, held: call.isOnHold)
  }

  var active: Bool { connected || outgoing || held }
}

enum SystemPhoneState: String { case idle, ringing, active }

public final class CustomerRtcPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, CXCallObserverDelegate {
  typealias PermissionRequest = (AVMediaType, @escaping (Bool) -> Void) -> Void
  private let requestPermission: PermissionRequest
  private var sink: FlutterEventSink?
  private let gate = SessionGate()
  private static let retirement = EngineRetirement()
  private static weak var sdkOwner: CustomerRtcPlugin?
  private var engine: AgoraRtcEngineKit?
  private var delegate: CallDelegate?
  private var pendingJoin: FlutterResult?
  private var lastReleasedId: String?
  private var lastReleaseStatus = "released"
  private var remoteUid: UInt?
  private var hasRemoteFrame = false
  private var expectedPeer: UInt?
  private var presentation: [String: Any] = [:]
  private var presentationReceivedAt = ProcessInfo.processInfo.systemUptime
  private var hostInBackground = false
  private var backgroundAudio = BackgroundAudio()
  private var waitingMic: WaitingMicrophone?
  private var foregroundAdmission: SessionGate.Ticket?
  private var deferredJoinConfirmed = false
  private var recovery = AudioRecovery()
  private var restoringAudio = false
  private var deferredVideo: (facing: String?, quality: String?)?
  private var inputCheck: DispatchWorkItem?
  private var supportsBackgroundAudio: Bool {
    (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("audio") == true
  }
  private var videoRetry: DispatchWorkItem?
  private var pendingAudioEvent: [String: Any]?
  private var interruptedSessionIds = Set<String>()
  private var pendingBackgroundEvents = [String]()
  private let callObserver = CXCallObserver()
  private let readCalls: (() -> [SystemPhoneCall])?
  private var observingSession: String?
  private var phoneState = SystemPhoneState.idle
  private var ringingCalls = Set<UUID>()
  private var pendingPhoneEvent: [String: Any]?
  private var phoneBackgroundSession: String?
  private var stagedBackgroundDeadline: TimeInterval?
  private var pendingPhoneBackgroundCheck: DispatchWorkItem?
  private var ringDismissedAt: TimeInterval?
  private var ringDismissedWhileInactive = false
  private var restoreRetry: DispatchWorkItem?
  private var desiredMute = false
  private var desiredSpeaker = true
  private var speakerCheck: DispatchWorkItem?
  private var headset = HeadsetHandoff()
  private var unplugCheck: DispatchWorkItem?
  private var observers = [NSObjectProtocol]()
  private var overlay: HostCallOverlay?
  private var videoGeometry = HostCallOverlay.VideoGeometry() {
    didSet { overlay?.videoGeometry = videoGeometry }
  }
  private var onAdmissionLoading: ((String?) -> Void)?
  private weak var boundLocal: UIView?
  private weak var boundRemote: UIView?
  private var localBound = false
  private var boundUid: UInt?
  private let videos = NSMapTable<NSNumber, NativeVideoView>(keyOptions: .strongMemory, valueOptions: .weakMemory)

  public override convenience init() { self.init(requestPermission: CustomerRtcPlugin.requestMediaPermission) }

  init(readCalls: (() -> [SystemPhoneCall])? = nil, requestPermission: @escaping PermissionRequest) {
    self.readCalls = readCalls
    self.requestPermission = requestPermission
    super.init()
    callObserver.setDelegate(self, queue: .main)
    // AVAudioEngine posts from its internal queue. Synchronously tearing down
    // a graph in this notification can deadlock the audio engine.
    observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
      object: nil, queue: nil) { [weak self] notification in
      guard let graph = notification.object as? AVAudioEngine else { return }
      DispatchQueue.main.async { [weak self, weak graph] in
        guard let self, let graph, let mic = self.waitingMic, mic.owns(graph), !mic.running,
              self.gate.isCurrent(mic.ticket) else { return }
        self.recovery.needsRestore = true
        self.refreshPhoneState()
      }
    })
    for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                 AVAudioSession.routeChangeNotification, UIScreen.capturedDidChangeNotification,
                 UIApplication.didBecomeActiveNotification,
                 UIScene.didActivateNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        guard let self else { return }
        let activated = name == UIApplication.didBecomeActiveNotification || name == UIScene.didActivateNotification
        if activated { self.ringDismissedWhileInactive = false }
        let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let began = name == AVAudioSession.interruptionNotification && type == AVAudioSession.InterruptionType.began.rawValue
        let ended = name == AVAudioSession.interruptionNotification && type == AVAudioSession.InterruptionType.ended.rawValue
        let reset = name == AVAudioSession.mediaServicesWereResetNotification
        let screenChanged = name == UIScreen.capturedDidChangeNotification
        if let ticket = self.gate.ticket, self.waitingMic != nil || self.engine != nil {
          if began || ended || reset || screenChanged {
            NSLog("[CustomerRTC] audio event=%@ source=%@", name.rawValue, self.waitingMic == nil ? "rtc" : "custom")
          }
          let routeReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
          if began || reset || screenChanged || routeReason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue {
            self.speakerCheck?.cancel()
          }
          if began {
            self.cancelAudioRetry()
            self.recovery.pauseConfirmation()
            self.recovery.interrupted = true
            self.recovery.needsRestore = true
            if let mic = self.waitingMic { mic.pause() }
            else { self.recovery.captureLost() }
            self.scheduleAudioRetry(ticket)
          } else if ended || reset || activated || screenChanged {
            if reset { self.waitingMic?.resetInput() }
            if ended || reset {
              self.backgroundAudio.expectLateAudioInterruption(ticket)
              self.recovery.needsRestore = true
              if reset && self.waitingMic == nil { self.recovery.captureLost() }
            }
            if self.waitingMic?.running == false || (self.recovery.capturePending && !self.desiredMute) {
              self.recovery.needsRestore = true
            }
            // Control Center may never background the app, and iOS may omit
            // interruptionEnded. Probe activation only for an affected call.
            if ended || reset || self.activeForeground {
              self.recovery.interrupted = false
              if self.recovery.needsRestore { self.cancelAudioRetry() }
            }
          }
          if name == AVAudioSession.routeChangeNotification || screenChanged {
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let removed = routeReason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue &&
              HeadsetHandoff.isHeadset(previous.flatMap(Self.output))
            self.reportAudioRoute(ticket, removed: removed)
          }
        }
        self.refreshPhoneState()
        if activated && self.waitingMic == nil { self.prepareWaitingAudio() }
      })
    }
  }

  deinit {
    waitingMic?.stop()
    _ = waitingMic?.releaseSession()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
    refreshPhoneState(changed: SystemPhoneCall(call))
  }

  private func calls(changed: SystemPhoneCall? = nil) -> [SystemPhoneCall] {
    var list = readCalls?() ?? callObserver.calls.map(SystemPhoneCall.init)
    if let changed {
      list.removeAll { $0.uuid == changed.uuid }
      list.append(changed)
    }
    return list.filter { !$0.ended }
  }

  private func state(of calls: [SystemPhoneCall]) -> SystemPhoneState {
    if calls.contains(where: { $0.active }) { return .active }
    return calls.isEmpty ? .idle : .ringing
  }

  private func beginPhoneObservation(_ id: String) {
    guard observingSession == nil else { return }
    observingSession = id
    phoneState = .idle
    desiredMute = false
    desiredSpeaker = true
  }

  private func endPhoneObservation(_ id: String) {
    guard observingSession == id else { return }
    observingSession = nil
    phoneState = .idle
    ringingCalls.removeAll()
    speakerCheck?.cancel()
    cancelAudioRetry()
    recovery = AudioRecovery()
    phoneBackgroundSession = nil
    ringDismissedAt = nil
    ringDismissedWhileInactive = false
    stagedBackgroundDeadline = nil
    pendingPhoneBackgroundCheck?.cancel()
    pendingPhoneBackgroundCheck = nil
    pendingPhoneEvent = nil
  }

  func refreshPhoneState(changed: SystemPhoneCall? = nil) {
    guard let id = observingSession, phoneState != .active else { return }
    let list = calls(changed: changed)
    // A delayed final update can carry the only evidence that a ringing call was answered.
    let endedAfterAnswer = changed.map { $0.ended && $0.connected && ringingCalls.contains($0.uuid) } ?? false
    let next: SystemPhoneState = endedAfterAnswer ? .active : state(of: list)
    ringingCalls.formUnion(list.filter { !$0.active }.map { $0.uuid })
    if let changed, changed.ended { ringingCalls.remove(changed.uuid) }
    if next != .idle {
      if hostInBackground { phoneBackgroundSession = id }
      if stagedBackgroundDeadline != nil {
        pendingPhoneBackgroundCheck?.cancel()
        pendingPhoneBackgroundCheck = nil
        stagedBackgroundDeadline = nil
      }
    }
    if next != phoneState {
      speakerCheck?.cancel()
      cancelAudioRetry()
      if next == .idle {
        recovery.interrupted = false
        ringDismissedAt = ProcessInfo.processInfo.systemUptime
        ringDismissedWhileInactive = UIApplication.shared.applicationState != .active
      } else {
        ringDismissedAt = nil
        ringDismissedWhileInactive = false
      }
      phoneState = next
      let event: [String: Any] = ["type": "systemCallState", "sessionId": id, "state": next.rawValue]
      if let sink { sink(event) } else { pendingPhoneEvent = event }
      if next == .active {
        if gate.ticket?.sessionId == id {
          let reply = pendingJoin
          pendingJoin = nil
          leave(id, endObservation: false)
          reply?(systemCallBusy())
        }
        return
      }
      if next == .ringing, pendingJoin != nil, let ticket = gate.ticket {
        failJoin(ticket, code: "system_call_busy", message: "System phone call in progress")
        return
      }
      if next == .ringing, let mic = waitingMic {
        mic.pause()
        recovery.needsRestore = true
      }
      if next == .ringing, let engine {
        recovery.pauseConfirmation()
        recovery.needsRestore = true
        if waitingMic == nil { _ = engine.muteLocalAudioStream(true) }
        _ = engine.adjustPlaybackSignalVolume(0)
      }
    }
    if next == .idle {
      restoreAudioIfNeeded(id)
      if let ticket = gate.ticket { restoreSpeakerAfterUnplug(ticket) }
      restoreVideoIfActive()
    }
  }

  private var activeForeground: Bool {
    !hostInBackground && UIApplication.shared.applicationState == .active
  }

  private func cancelAudioRetry() {
    restoreRetry?.cancel()
    restoreRetry = nil
  }

  private func scheduleAudioRetry(_ ticket: SessionGate.Ticket) {
    guard restoreRetry == nil, phoneState == .idle, gate.isCurrent(ticket),
          let delay = recovery.retryDelay(muted: desiredMute, foreground: activeForeground) else { return }
    let retry = DispatchWorkItem { [weak self] in
      guard let self, self.gate.isCurrent(ticket) else { return }
      self.restoreRetry = nil
      guard self.recovery.needsRestore || (self.recovery.capturePending && !self.desiredMute) else { return }
      // Never probe a missing interruption-end event while in the background.
      if self.recovery.interrupted {
        guard self.activeForeground else { return }
        self.recovery.interrupted = false
      }
      self.recovery.needsRestore = true
      self.refreshPhoneState()
    }
    restoreRetry = retry
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
  }

  private func retryAudioForControl() {
    guard activeForeground, phoneState == .idle, state(of: calls()) == .idle else { return }
    cancelAudioRetry()
    recovery.interrupted = false
    refreshPhoneState()
  }

  private func restoreAudioIfNeeded(_ id: String) {
    guard let ticket = gate.ticket, ticket.sessionId == id, observingSession == id,
          phoneState == .idle, recovery.needsRestore, !recovery.interrupted,
          !restoringAudio, restoreRetry == nil, presentation["phase"] as? String != "ending",
          engine != nil || waitingMic != nil,
          backgroundAudio.owner == ticket ||
          (!hostInBackground && UIApplication.shared.applicationState != .background) else { return }
    // Activation and route selection can synchronously post another notification.
    restoringAudio = true
    defer { restoringAudio = false }
    recovery.beginAttempt()
    let attempt = recovery.attempts
    let restored: Bool
    do {
      recovery.activationFailed = false
      if let mic = waitingMic {
        try mic.start(speaker: desiredSpeaker)
        let playback = engine?.adjustPlaybackSignalVolume(100) ?? 0
        restored = playback == 0 && mic.running
        mic.block(desiredMute || !restored)
      } else if let engine {
        let audio = AVAudioSession.sharedInstance()
        try audio.setActive(true)
        if recovery.takeRestart(muted: desiredMute, foreground: activeForeground) {
          _ = engine.enableLocalAudio(false)
        }
        let capture = desiredMute || !recovery.capturePending || engine.enableLocalAudio(true) == 0
        let mic = engine.muteLocalAudioStream(desiredMute)
        let playback = engine.adjustPlaybackSignalVolume(100)
        restored = capture && mic == 0 && playback == 0
        // An external route belongs to the user. A routing failure must not
        // suppress publication or repeatedly restart a healthy microphone.
        let ports = audio.currentRoute.outputs.map { $0.portType }
        if !ports.isEmpty && ports.allSatisfy({ [.builtInReceiver, .builtInSpeaker].contains($0) }),
           ports.contains(.builtInSpeaker) != desiredSpeaker {
          _ = engine.setEnableSpeakerphone(desiredSpeaker)
        }
      } else { return }
    } catch {
      recovery.activationFailed = true
      restored = false
    }
    guard gate.isCurrent(ticket) else { return }
    recovery.finishAttempt(success: restored, muted: desiredMute)
    if attempt <= 4 || attempt.isMultiple(of: 10) {
      NSLog("[CustomerRTC] audio restore attempt=%ld accepted=%d pendingCapture=%d", attempt,
            restored ? 1 : 0, recovery.capturePending ? 1 : 0)
    }
    reportAudioRoute(ticket)
    if restored && desiredSpeaker && UIScreen.main.isCaptured { scheduleRouteCheck(ticket) }
    scheduleAudioRetry(ticket)
  }

  // Let Agora settle first. A new choice or interruption supersedes this check.
  private func scheduleRouteCheck(_ ticket: SessionGate.Ticket, accepted: Bool = true) {
    speakerCheck?.cancel()
    let check = DispatchWorkItem { [weak self] in
      guard let self, self.gate.isCurrent(ticket), self.engine != nil else { return }
      self.speakerCheck = nil
      if accepted, self.desiredSpeaker, self.waitingMic == nil, self.canRestoreSpeaker {
        RecordingSpeaker.refreshIfNeeded(.sharedInstance(), wantsSpeaker: self.desiredSpeaker)
      }
      self.reportAudioRoute(ticket)
    }
    speakerCheck = check
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: check)
  }

  private var canRestoreSpeaker: Bool {
    activeForeground && phoneState == .idle && state(of: calls()) == .idle &&
      !recovery.interrupted && !recovery.activationFailed && !recovery.needsRestore &&
      presentation["phase"] as? String != "ending"
  }

  // Let a replacement accessory settle. A later explicit tap wins, and the
  // current session, phone state and actual ports must still permit playback.
  private func restoreSpeakerAfterUnplug(_ ticket: SessionGate.Ticket) {
    guard headset.pending, unplugCheck == nil, gate.isCurrent(ticket), engine != nil, canRestoreSpeaker else { return }
    let check = DispatchWorkItem { [weak self] in
      guard let self, self.gate.isCurrent(ticket), let engine = self.engine else { return }
      self.unplugCheck = nil
      let route = AVAudioSession.sharedInstance().currentRoute
      let builtIn = route.inputs.allSatisfy { $0.portType == .builtInMic }
      guard self.headset.takeSpeaker(Self.output(route), allowed: builtIn && self.canRestoreSpeaker) else { return }
      self.desiredSpeaker = true
      let status = self.applySpeaker(true, engine: engine, ticket: ticket)
      self.reportAudioRoute(ticket)
      self.scheduleRouteCheck(ticket, accepted: status == 0)
    }
    unplugCheck = check
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: check)
  }

  private func applySpeaker(_ enabled: Bool, engine: AgoraRtcEngineKit, ticket: SessionGate.Ticket) -> Int32 {
    guard let mic = waitingMic else { return engine.setEnableSpeakerphone(enabled) }
    do {
      try mic.configureRoute(enabled)
      // Reconfiguration can synchronously switch to a newly attached headset.
      let session = AVAudioSession.sharedInstance()
      let route = session.currentRoute
      guard gate.isCurrent(ticket), canRestoreSpeaker, headset.canOverride(Self.output(route), speaker: enabled),
            !enabled || route.inputs.allSatisfy({ $0.portType == .builtInMic }) else { return 0 }
      try session.overrideOutputAudioPort(enabled ? .speaker : .none)
      return 0
    } catch { return -1 }
  }

  private static func output(_ route: AVAudioSessionRouteDescription) -> String? {
    let ports = route.outputs.map(\.portType)
    if ports.contains(where: { [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains($0) }) { return "bluetooth" }
    if ports.contains(where: { [.headphones, .usbAudio, .lineOut].contains($0) }) { return "wired" }
    if ports == [.builtInSpeaker] { return "speaker" }
    if ports == [.builtInReceiver] { return "earpiece" }
    return ports.isEmpty ? nil : "other"
  }

  // AVAudioSession is authoritative even when the SDK delays or omits its callback.
  fileprivate func reportAudioRoute(_ ticket: SessionGate.Ticket, fallback: String? = nil, removed: Bool = false) {
    guard gate.isCurrent(ticket), engine != nil else { return }
    let actual = Self.output(AVAudioSession.sharedInstance().currentRoute)
    // A stale SDK speaker callback cannot prove the headset has disconnected.
    let observed = actual ?? (HeadsetHandoff.isHeadset(fallback) ? fallback : nil)
    headset.observe(observed, removed: removed)
    if !headset.pending {
      unplugCheck?.cancel()
      unplugCheck = nil
    } else {
      restoreSpeakerAfterUnplug(ticket)
    }
    guard let route = observed ?? (headset.canSwitch(nil) ? fallback : nil) else { return }
    callback(ticket, type: "audioRoute", values: ["route": route])
  }

  private func prepareWaitingAudio() {
    guard gate.ticket == nil, !gate.cleaning, Self.sdkOwner == nil, Self.retirement.sessionId == nil,
          let id = observingSession, !interruptedSessionIds.contains(id), supportsBackgroundAudio,
          WaitingAudio.canStart(presentation, observed: id,
            active: !hostInBackground && UIApplication.shared.applicationState == .active,
            authorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            phoneIdle: phoneState == .idle && state(of: calls()) == .idle),
          let ticket = gate.reserve(id) else { return }
    let microphone = WaitingMicrophone(ticket: ticket)
    Self.sdkOwner = self
    waitingMic = microphone
    microphone.onFailure = { [weak self] in
      guard let self, self.gate.isCurrent(ticket), self.waitingMic?.ticket == ticket else { return }
      self.callback(ticket, type: "error", values: ["code": "sdkError", "details": ["operation": "audioCapture"]])
      self.leave(id)
    }
    do {
      try microphone.start(speaker: desiredSpeaker)
      checkWaitingInput(ticket)
    } catch {
      // Foreground admission can still use the built-in SDK microphone.
      leave(id, endObservation: false)
    }
    displayPresentation(announceWeak: false)
  }

  private func checkWaitingInput(_ ticket: SessionGate.Ticket) {
    inputCheck?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.gate.isCurrent(ticket), let mic = self.waitingMic else { return }
      if self.phoneState == .idle && !self.recovery.interrupted && self.presentation["phase"] as? String != "ending" {
        if !mic.healthy && self.restoreRetry == nil {
          mic.pause()
          self.recovery.needsRestore = true
          self.restoreAudioIfNeeded(ticket.sessionId)
          if self.hostInBackground && !mic.running && self.restoreRetry == nil {
            self.interruptForBackground(ticket.sessionId)
            return
          }
        }
      }
      self.checkWaitingInput(ticket)
    }
    inputCheck = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
  }

  private func systemCallBusy() -> FlutterError { error("system_call_busy", "System phone call in progress") }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = CustomerRtcPlugin()
    registrar.addMethodCallDelegate(instance, channel: FlutterMethodChannel(name: "customer_rtc", binaryMessenger: registrar.messenger()))
    FlutterEventChannel(name: "customer_rtc/events", binaryMessenger: registrar.messenger()).setStreamHandler(instance)
    registrar.register(NativeVideoFactory(owner: instance), withId: "customer_rtc/video")
    registrar.publish(instance)
  }

  /// Optional native presenter. Mount in the host's top container during native/H5 routes.
  @objc public func attachPresentation(to container: UIView) {
    attachPresentation(to: container, onFullScreenChanged: nil)
  }

  /// UIKit owns the system bars. Let the host select its call or business-page
  /// appearance when the attached overlay enters or leaves full-screen mode.
  @objc public func attachPresentation(to container: UIView, onFullScreenChanged: ((Bool) -> Void)?) {
    attachPresentation(to: container, onAdmissionLoading: nil, onFullScreenChanged: onFullScreenChanged)
  }

  /// The host owns the optional progress indicator. A nil session removes it.
  public func attachPresentation(to container: UIView, onAdmissionLoading: ((String?) -> Void)?,
                                 onFullScreenChanged: ((Bool) -> Void)?) {
    precondition(Thread.isMainThread)
    if let existing = overlay, existing.superview === container {
      container.bringSubviewToFront(existing)
      self.onAdmissionLoading?(nil)
      self.onAdmissionLoading = onAdmissionLoading
      displayPresentation(announceWeak: false)
      existing.onFullScreenChanged = onFullScreenChanged
      onFullScreenChanged?(existing.isFullScreenCall)
      return
    }
    removeOverlay()
    let view = HostCallOverlay(frame: container.bounds)
    view.videoGeometry = videoGeometry
    view.onAction = { [weak self] id, action in
      guard let self = self, self.presentation["sessionId"] as? String == id else { return }
      self.emit(["type": "presentationAction", "sessionId": id, "action": action])
    }
    container.addSubview(view)
    overlay = view
    self.onAdmissionLoading = onAdmissionLoading
    displayPresentation(announceWeak: false)
    view.onFullScreenChanged = onFullScreenChanged
    onFullScreenChanged?(view.isFullScreenCall)
    bindVideos()
  }

  private func displayPresentation(announceWeak: Bool) {
    guard let overlay else { return }
    // Keep the real session available for background and phone-call handling.
    // Until admission, neither the call panel nor its edge gesture may appear.
    let id = presentation["sessionId"] as? String
    let pending = presentation["admissionPending"] as? Bool == true
    let ending = presentation["phase"] as? String == "ending"
    let loading = pending && !ending && presentation["admissionLoading"] as? Bool == true
    onAdmissionLoading?(loading ? id : nil)
    let retry = presentation["errorCode"] as? String == "cleanupFailed"
    let hide = !retry && (pending || (ending && overlay.sessionId != id))
    overlay.display(hide ? [:] : presentation, receivedAt: presentationReceivedAt, announceWeak: announceWeak)
  }

  /// Identify the outgoing container so an old transition cannot detach its successor.
  @objc public func detachPresentation(from container: UIView) {
    precondition(Thread.isMainThread)
    guard let view = overlay, view.superview === container else { return }
    removeOverlay()
    bindVideos()
  }

  private func removeOverlay() {
    guard let view = overlay else { return }
    onAdmissionLoading?(nil)
    onAdmissionLoading = nil
    view.removeFromSuperview()
    overlay = nil
    if view.isFullScreenCall { view.onFullScreenChanged?(false) }
  }

  @objc public func handlePresentationBack() -> Bool {
    precondition(Thread.isMainThread)
    return overlay?.minimizeForBack() ?? false
  }

  /// Call when the app owning this Engine actually enters the background.
  @objc public func hostDidEnterBackground() {
    precondition(Thread.isMainThread)
    if !hostInBackground {
      // A new background interval only needs past IDs that Dart can still observe.
      let presentedId = presentation["sessionId"] as? String
      interruptedSessionIds = interruptedSessionIds.filter {
        $0 == presentedId || $0 == gate.ticket?.sessionId || pendingBackgroundEvents.contains($0)
      }
      speakerCheck?.cancel()
      hostInBackground = true
      cancelVideoRetry()
      // A late presentation must never start the microphone in the background.
      if let ticket = gate.ticket, !interruptedSessionIds.contains(ticket.sessionId), supportsBackgroundAudio,
         (engine != nil && pendingJoin == nil) || waitingMic?.ticket == ticket,
         backgroundAudio.enter(ticket, snapshot: presentation,
           waitingCapture: (foregroundAdmission == ticket && engine != nil && pendingJoin == nil) ||
             (waitingMic?.ticket == ticket && (waitingMic?.running == true || phoneState == .ringing || recovery.interrupted)),
           setVideo: { [self] enabled in deferredVideo != nil ? 0 : (engine?.enableLocalVideo(enabled) ?? 0) }) {
        sendAudioEvent(ticket, background: true)
      }
    }
    enforceHostBackground()
  }

  @objc public func hostDidEnterForeground() {
    precondition(Thread.isMainThread)
    // If the app was suspended before the scheduled check ran, settle that background interval first.
    if stagedBackgroundDeadline.map({ ProcessInfo.processInfo.systemUptime >= $0 }) ?? true {
      let deferred = pendingPhoneBackgroundCheck
      deferred?.perform()
      deferred?.cancel()
    }
    hostInBackground = false
    if backgroundAudio.owner != nil && recovery.capturePending { recovery.needsRestore = true }
    ringDismissedWhileInactive = false
    phoneBackgroundSession = nil
    refreshPhoneState()
  }

  private func sendAudioEvent(_ ticket: SessionGate.Ticket, background: Bool) {
    guard gate.isCurrent(ticket) else { return }
    let event = ["sessionId": ticket.sessionId, "type": background ? "hostAudioBackground" : "hostAudioForeground"]
    if let sink { sink(event) } else { pendingAudioEvent = event }
  }

  private var cameraCanResume: Bool {
    !hostInBackground && UIApplication.shared.applicationState == .active &&
      phoneState == .idle && presentation["phase"] as? String != "ending"
  }

  private func cancelVideoRetry() {
    videoRetry?.cancel()
    videoRetry = nil
  }

  private func restoreVideoIfActive() {
    // applicationWillEnterForeground precedes camera availability. Keep the
    // foreground UI and the audio channel usable even if the camera lags.
    guard let ticket = gate.ticket, cameraCanResume else { return }
    guard engine != nil else {
      if waitingMic?.ticket == ticket && backgroundAudio.resumeWaiting(ticket) {
        sendAudioEvent(ticket, background: false)
      }
      return
    }
    // The first video publish uses updateChannel, which requires a joined
    // channel. Do not consume the three camera attempts while still joining.
    guard deferredVideo == nil || deferredJoinConfirmed else { return }
    if backgroundAudio.resume(ticket, active: true, setVideo: setLocalVideo) != nil,
       gate.isCurrent(ticket) {
      sendAudioEvent(ticket, background: false)
      bindVideos(force: true)
    }
    guard videoRetry == nil, backgroundAudio.canRetryCamera(ticket) else { return }
    let retry = DispatchWorkItem { [weak self] in
      guard let self, self.gate.isCurrent(ticket), self.engine != nil else { return }
      self.videoRetry = nil
      guard let status = self.backgroundAudio.retryCamera(ticket, active: self.cameraCanResume,
              setVideo: self.setLocalVideo), self.gate.isCurrent(ticket) else { return }
      if status == 0 {
        self.bindVideos(force: true)
      } else if self.backgroundAudio.canRetryCamera(ticket) {
        self.restoreVideoIfActive()
      } else {
        self.callback(ticket, type: "mediaTrackState", values: ["track": "localVideo",
          "state": AgoraVideoLocalState.failed.rawValue, "reason": AgoraLocalVideoStreamReason.captureFailure.rawValue,
          "details": ["sdkCode": Int(status)]])
        self.callback(ticket, type: "videoBindingError", values: ["role": "local", "details": ["sdkCode": Int(status)]])
      }
    }
    videoRetry = retry
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: retry)
  }

  private func enforceHostBackground() {
    guard hostInBackground, let id = gate.ticket?.sessionId ?? presentation["sessionId"] as? String else { return }
    if gate.ticket == nil && presentation["phase"] as? String == "ending" { return }
    if observingSession == id {
      refreshPhoneState()
      if backgroundAudio.owner?.sessionId == id { return }
      if phoneState != .idle { phoneBackgroundSession = id }
      // The decline/timeout callback can precede the scene's delayed background notification.
      if ringDismissedWhileInactive, let dismissed = ringDismissedAt, ProcessInfo.processInfo.systemUptime - dismissed < 0.4 {
        phoneBackgroundSession = id
      }
      if phoneBackgroundSession == id { return }
      let staged = (gate.ticket == nil || (waitingMic != nil && engine == nil)) && presentation["phase"] as? String == "waiting"
      if engine != nil || staged {
        // Full-screen incoming-call UI can background the scene just before CallKit reports the ring.
        guard pendingPhoneBackgroundCheck == nil else { return }
        let check = DispatchWorkItem { [weak self] in
          guard let self, self.hostInBackground || staged, self.observingSession == id else { return }
          self.pendingPhoneBackgroundCheck = nil
          self.stagedBackgroundDeadline = nil
          self.refreshPhoneState()
          if self.phoneState == .idle && self.phoneBackgroundSession != id { self.interruptForBackground(id) }
        }
        pendingPhoneBackgroundCheck = check
        if staged { stagedBackgroundDeadline = ProcessInfo.processInfo.systemUptime + 0.4 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: check)
        return
      }
    }
    interruptForBackground(id)
  }

  private func interruptForBackground(_ id: String) {
    if interruptedSessionIds.insert(id).inserted { pendingBackgroundEvents.append(id) }
    replayBackgroundEvents()
    // Replay the release result when Dart leaves after iOS has suspended it.
    if gate.ticket?.sessionId == id { leave(id, forBackground: true) }
  }

  private func replayBackgroundEvents() {
    while let id = pendingBackgroundEvents.first, let events = sink {
      pendingBackgroundEvents.removeFirst()
      events(["type": "hostBackground", "sessionId": id])
    }
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    if let ticket = gate.ticket { leave(ticket.sessionId) }
    if let id = observingSession { endPhoneObservation(id) }
    callObserver.setDelegate(nil, queue: nil)
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    removeOverlay()
    presentation = [:]
    pendingBackgroundEvents.removeAll()
    interruptedSessionIds.removeAll()
    sink = nil
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    if let event = pendingPhoneEvent {
      pendingPhoneEvent = nil
      events(event)
    }
    if let event = pendingAudioEvent {
      pendingAudioEvent = nil
      events(event)
    }
    refreshPhoneState()
    replayBackgroundEvents()
    return nil
  }
  public func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
  func emit(_ event: [String: Any]) { assert(Thread.isMainThread); sink?(event) }
  private func error(_ code: String, _ message: String, details: [String: Any]? = nil) -> FlutterError {
    FlutterError(code: code, message: message, details: details)
  }
  private func sdkError(_ code: Int, operation: String, recovery: String) -> FlutterError {
    error("sdkError", "Native RTC operation failed", details: ["sdkCode": code, "operation": operation, "recovery": recovery])
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    assert(Thread.isMainThread)
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "setFlutterCallFullscreen":
      // The Flutter view already fills its window; Flutter sets the bar style.
      result(nil)
    case "getPlatformVersion": result("iOS " + UIDevice.current.systemVersion)
    case "getSystemCallState":
      let current = state(of: calls())
      if let id = args["sessionId"] as? String, !id.isEmpty {
        if current == .idle {
          // A previous preflight stop may have timed out. Never replace a live RTC owner.
          if let previous = observingSession, previous != id, gate.ticket == nil {
            endPhoneObservation(previous)
          }
          beginPhoneObservation(id)
        }
        if observingSession == id {
          refreshPhoneState()
          result(phoneState.rawValue)
          return
        }
      }
      result(current.rawValue)
    case "endSystemCallObservation":
      if let id = args["sessionId"] as? String {
        if waitingMic?.ticket.sessionId == id && engine == nil {
          leave(id)
        } else if gate.ticket?.sessionId != id { endPhoneObservation(id) }
      }
      result(nil)
    case "join": join(args, result: result)
    case "updatePresentation":
      let id = args["sessionId"] as? String
      if let active = gate.ticket, id != active.sessionId {
        if id == nil && waitingMic?.ticket == active && engine == nil { leave(active.sessionId) }
        else { result(nil); return }
      }
      let previousTarget = overlay?.sessionId
      presentation = args
      presentationReceivedAt = ProcessInfo.processInfo.systemUptime
      if let mic = waitingMic {
        if args["phase"] as? String == "ending" {
          // A suspended app might not get another Flutter method call.
          // Repeated leave requests share the existing release result.
          leave(mic.ticket.sessionId)
        } else if engine == nil && !WaitingAudio.permitted(args, id: mic.ticket.sessionId) {
          leave(mic.ticket.sessionId, endObservation: false)
        }
      } else if args["waitingAudio"] as? Bool == true { prepareWaitingAudio() }
      displayPresentation(announceWeak: true)
      if previousTarget != overlay?.sessionId { bindVideos() }
      enforceHostBackground()
      result(nil)
    case "leave":
      guard let id = args["sessionId"] as? String, !id.isEmpty else { result(error("invalid_arguments", "sessionId required")); return }
      leave(id) { status in result(["releaseStatus": status]) }
    case "setMuted", "setCameraEnabled", "switchCamera", "setSpeaker", "renewToken", "setVideoQuality", "rebindVideo":
      guard let id = args["sessionId"] as? String, gate.ticket?.sessionId == id, let engine = engine, !gate.cleaning else {
        result(error("no_session", "No matching active call")); return
      }
      var status: Int32
      switch call.method {
      case "setMuted":
        guard let enabled = args["muted"] as? Bool else { result(error("invalid_arguments", "muted required")); return }
        let suppress = phoneState != .idle || recovery.needsRestore || recovery.interrupted
        // Custom tracks mute at their source. Never turn on a second microphone.
        status = waitingMic == nil ? engine.muteLocalAudioStream(suppress || enabled) : 0
        if status == 0 {
          desiredMute = enabled
          waitingMic?.block(enabled || suppress)
          if enabled {
            recovery.pauseConfirmation()
            if !recovery.needsRestore { cancelAudioRetry() }
          }
          if !enabled && (suppress || recovery.capturePending) {
            recovery.needsRestore = true
            retryAudioForControl()
          }
        }
      case "setCameraEnabled":
        guard let enabled = args["enabled"] as? Bool else { result(error("invalid_arguments", "enabled required")); return }
        let recovering = gate.ticket.map(backgroundAudio.needsCameraRestore) == true
        guard let changed = backgroundAudio.setCamera(enabled,
            background: hostInBackground || UIApplication.shared.applicationState == .background,
            setVideo: setLocalVideo) else {
          result(error("host_background", "Camera unavailable in background")); return
        }
        status = changed
        if recovering && changed == 0 {
          cancelVideoRetry()
          bindVideos(force: true)
        }
      case "rebindVideo":
        if let ticket = gate.ticket, backgroundAudio.needsCameraRestore(ticket) {
          guard let code = backgroundAudio.retryCamera(ticket, active: cameraCanResume, manual: true,
                  setVideo: setLocalVideo) else {
            result(error("rtc_error", "Camera temporarily unavailable")); return
          }
          guard code == 0 else {
            result(sdkError(Int(code), operation: "rebindVideo", recovery: "retryOperation")); return
          }
          cancelVideoRetry()
        }
        let bindStatus = bindVideos(force: true)
        result(bindStatus == 0 ? nil : sdkError(Int(bindStatus), operation: "rebindVideo", recovery: "retryOperation"))
        return
      case "setVideoQuality":
        guard let quality = args["quality"] as? String, ["sd", "hd"].contains(quality) else {
          result(error("invalid_arguments", "Unsupported video quality")); return
        }
        status = configureQuality(quality, engine)
      case "switchCamera":
        guard backgroundAudio.owner == nil, !hostInBackground, UIApplication.shared.applicationState != .background else {
          result(error("host_background", "Camera unavailable in background")); return
        }
        status = engine.switchCamera()
      case "setSpeaker":
        guard let enabled = args["enabled"] as? Bool else { result(error("invalid_arguments", "enabled required")); return }
        // Check native output as well as the view. A tap can be in flight
        // while the OS takes the speaker away from the call.
        if !headset.canSwitch(Self.output(AVAudioSession.sharedInstance().currentRoute)) {
          if let ticket = gate.ticket { reportAudioRoute(ticket) }
          result(nil)
          return
        }
        headset.cancel()
        unplugCheck?.cancel()
        unplugCheck = nil
        speakerCheck?.cancel()
        if phoneState == .ringing {
          // A real incoming call holds audio. Apply this choice when it ends.
          desiredSpeaker = enabled
          result(nil)
          return
        }
        if recovery.needsRestore || recovery.interrupted { retryAudioForControl() }
        guard let ticket = gate.ticket, ticket.sessionId == id, phoneState == .idle,
              !recovery.interrupted, !recovery.activationFailed, activeForeground, state(of: calls()) == .idle,
              presentation["phase"] as? String != "ending" else {
          NSLog("[CustomerRTC] speaker request deferred, audio unavailable")
          result(sdkError(-1, operation: "setSpeaker", recovery: "retryOperation"))
          return
        }
        guard headset.canSwitch(Self.output(AVAudioSession.sharedInstance().currentRoute)) else {
          reportAudioRoute(ticket)
          result(nil)
          return
        }
        status = applySpeaker(enabled, engine: engine, ticket: ticket)
        if status == 0 { desiredSpeaker = enabled }
        NSLog("[CustomerRTC] speaker request=%d status=%d", enabled ? 1 : 0, status)
        reportAudioRoute(ticket)
        scheduleRouteCheck(ticket, accepted: status == 0)
      default:
        guard let token = args["token"] as? String, !token.isEmpty, token.utf8.count <= 8192 else { result(error("invalid_arguments", "token required")); return }
        status = engine.renewToken(token)
      }
      result(status == 0 ? nil : sdkError(Int(status), operation: call.method, recovery: "retryOperation"))
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func join(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let id = args["sessionId"] as? String, !id.isEmpty, id.utf8.count <= 128 else {
      result(error("invalid_arguments", "Invalid sessionId")); return
    }
    if state(of: calls()) != .idle || (observingSession == id && phoneState == .active) {
      result(systemCallBusy()); return
    }
    if args["waitingAudio"] as? Bool == true || waitingMic?.ticket.sessionId == id {
      guard observingSession == id, presentation["sessionId"] as? String == id,
            presentation["phase"] as? String == "joining",
            presentation["businessState"] as? String == "accepted",
            args["waitingAudio"] as? Bool == true else {
        result(error("cancelled", "Session has not been admitted")); return
      }
    }
    let prepared = WaitingAudio.canJoin(presentation, args: args, ticket: waitingMic?.ticket) &&
      gate.ticket == waitingMic?.ticket && waitingMic?.running == true && !recovery.interrupted
    if UIApplication.shared.applicationState == .background && !hostInBackground && prepared {
      hostDidEnterBackground()
    }
    if (hostInBackground || UIApplication.shared.applicationState == .background) &&
       (!prepared || backgroundAudio.owner?.sessionId != id) {
      interruptForBackground(id)
      result(error("host_background", "App backgrounded during this session")); return
    }
    guard !interruptedSessionIds.contains(id) else {
      result(error("host_background", "App backgrounded during this session")); return
    }
    if let presentedId = presentation["sessionId"] as? String, presentedId != id {
      result(error("cancelled", "Session no longer presented")); return
    }
    guard let appId = args["appId"] as? String, appId.range(of: "^[0-9a-fA-F]{32}$", options: .regularExpression) != nil,
          let channel = args["channel"] as? String, !channel.isEmpty, channel.utf8.count <= 64,
          let token = args["token"] as? String, token.utf8.count <= 8192,
          let uidNumber = args["uid"] as? NSNumber, CFGetTypeID(uidNumber) != CFBooleanGetTypeID(),
          uidNumber.doubleValue >= 1, uidNumber.doubleValue <= 4294967295,
          uidNumber.doubleValue.rounded() == uidNumber.doubleValue else {
      result(error("invalid_arguments", "Invalid call configuration")); return
    }
    let peerValue = args["expectedPeerUid"]
    let peer = peerValue as? NSNumber
    if peerValue != nil && !(peerValue is NSNull) {
      guard let number = peer, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue >= 1, number.doubleValue <= 4294967295,
            number.doubleValue.rounded() == number.doubleValue,
            number.uintValue != uidNumber.uintValue else {
        result(error("invalid_arguments", "Invalid expectedPeerUid")); return
      }
    }
    let facing = args["cameraFacing"] as? String
    let quality = args["videoQuality"] as? String
    if (facing != nil && facing != "front" && facing != "rear") ||
       (quality != nil && quality != "sd" && quality != "hd") {
      result(error("invalid_arguments", "Unsupported camera or quality configuration")); return
    }
    let sceneWindows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
    let legacyWindow: UIWindow? = UIApplication.shared.delegate?.window ?? nil
    let hasHost = sceneWindows.contains { $0.isKeyWindow && $0.rootViewController != nil } || legacyWindow?.rootViewController != nil
    guard hasHost || prepared else { result(error("missing_activity", "No foreground host")); return }
    let ticket: SessionGate.Ticket
    if prepared, let active = gate.ticket, engine == nil, pendingJoin == nil, Self.sdkOwner === self {
      guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        leave(id)
        result(error("permission_denied", "Media permissions required")); return
      }
      ticket = active
    } else {
      if waitingMic?.ticket.sessionId == id, engine == nil, pendingJoin == nil, !hostInBackground {
        leave(id, endObservation: false)
      }
      guard observingSession == nil || observingSession == id, Self.sdkOwner == nil,
            Self.retirement.sessionId == nil, let reserved = gate.reserve(id) else {
        result(error("busy", "A call is active or cleaning up")); return
      }
      ticket = reserved
    }
    beginPhoneObservation(id)
    Self.sdkOwner = self
    if lastReleasedId == id { lastReleasedId = nil }
    expectedPeer = peer?.uintValue
    pendingJoin = result
    requestPermission(.video) { [weak self] camera in
      guard let self = self, self.canContinueJoin(ticket) else { return }
      guard camera else { self.failJoin(ticket, code: "permission_denied", message: "Camera permission denied"); return }
      self.requestPermission(.audio) { [weak self] microphone in
        guard let self = self, self.canContinueJoin(ticket) else { return }
        guard microphone else { self.failJoin(ticket, code: "permission_denied", message: "Microphone permission denied"); return }
        if let microphone = self.waitingMic,
           WaitingAudio.useNativeMic(active: UIApplication.shared.applicationState == .active,
             hostBackground: self.hostInBackground, retained: self.backgroundAudio.owner != nil,
             interrupted: self.recovery.interrupted || self.recovery.needsRestore) {
          // No permission awaits or asynchronous work between this handoff and
          // joinChannel. Keep the same ticket through the SDK's joined event.
          self.inputCheck?.cancel()
          self.inputCheck = nil
          self.waitingMic = nil
          microphone.stop()
          _ = microphone.releaseSession()
          self.foregroundAdmission = ticket
        }
        let delegate = CallDelegate(owner: self, ticket: ticket)
        self.delegate = delegate
        let config = AgoraRtcEngineConfig()
        config.appId = appId
        config.channelProfile = .communication
        let log = AgoraLogConfig()
        log.level = .none
        config.logConfig = log
        let engine = AgoraRtcEngineKit.sharedEngine(with: config, delegate: delegate)
        self.engine = engine
        let audio = self.waitingMic?.prepareTrack(on: engine) ?? engine.setDefaultAudioRouteToSpeakerphone(true)
        guard audio == 0 else { self.failJoin(ticket, code: "sdkError", message: "Audio initialization failed", sdkCode: Int(audio)); return }
        guard self.canContinueJoin(ticket) else { return }
        if self.backgroundAudio.owner == ticket || self.hostInBackground ||
           (self.waitingMic != nil && UIApplication.shared.applicationState != .active) {
          self.deferredVideo = (facing, quality)
          self.backgroundAudio.deferCamera(ticket)
        } else {
          let video = self.prepareVideo(engine, facing: facing, quality: quality)
          guard video == 0 else { self.failJoin(ticket, code: "sdkError", message: "Video initialization failed", sdkCode: Int(video)); return }
        }
        let options = AgoraRtcChannelMediaOptions()
        options.channelProfile = .communication
        options.clientRoleType = .broadcaster
        options.publishCameraTrack = self.deferredVideo == nil
        options.publishMicrophoneTrack = self.waitingMic == nil
        if let track = self.waitingMic?.track {
          options.publishCustomAudioTrack = true
          options.publishCustomAudioTrackId = track
          options.enableAudioRecordingOrPlayout = true
        }
        options.autoSubscribeAudio = false
        options.autoSubscribeVideo = false
        guard self.canContinueJoin(ticket) else { return }
        let status = engine.joinChannel(byToken: token.isEmpty ? nil : token, channelId: channel, uid: uidNumber.uintValue, mediaOptions: options)
        guard status == 0 else { self.failJoin(ticket, code: "sdkError", message: "Join request rejected", sdkCode: Int(status)); return }
        let completion = self.pendingJoin; self.pendingJoin = nil; completion?(nil)
      }
    }
  }

  private func prepareVideo(_ engine: AgoraRtcEngineKit, facing: String?, quality: String?) -> Int32 {
    var code = engine.enableVideo()
    if code == 0, let facing {
      let camera = AgoraCameraCapturerConfiguration()
      camera.cameraDirection = facing == "rear" ? .rear : .front
      code = engine.setCameraCapturerConfiguration(camera)
    }
    if code == 0, let quality { code = configureQuality(quality, engine) }
    guard code == 0 else { return code }
    bindVideos()
    return engine.startPreview()
  }

  private func setLocalVideo(_ enabled: Bool) -> Int32 {
    guard let engine else { return -1 }
    guard let pending = deferredVideo else { return engine.enableLocalVideo(enabled) }
    guard enabled else { return 0 }
    guard cameraCanResume else { return -1 }
    var code = prepareVideo(engine, facing: pending.facing, quality: pending.quality)
    if code == 0 {
      let options = AgoraRtcChannelMediaOptions()
      options.publishCameraTrack = true
      code = engine.updateChannel(with: options)
    }
    if code == 0, let uid = remoteUid { code = engine.muteRemoteVideoStream(uid, mute: false) }
    if code == 0 {
      deferredVideo = nil
    } else {
      // A partial enable must not leave the camera capturing while retrying.
      _ = engine.stopPreview()
      _ = engine.disableVideo()
    }
    return code
  }

  private func canContinueJoin(_ ticket: SessionGate.Ticket) -> Bool {
    guard gate.isCurrent(ticket) else { return false }
    if (hostInBackground || UIApplication.shared.applicationState == .background) &&
       !(waitingMic?.ticket == ticket && backgroundAudio.owner == ticket) {
      failJoin(ticket, code: "host_background", message: "App backgrounded during admission")
      return false
    }
    guard state(of: calls()) == .idle else {
      failJoin(ticket, code: "system_call_busy", message: "System phone call in progress")
      return false
    }
    return true
  }

  private func configureQuality(_ quality: String, _ engine: AgoraRtcEngineKit) -> Int32 {
    let configuration = AgoraVideoEncoderConfiguration()
    configuration.dimensions = quality == "hd" ? CGSize(width: 1280, height: 720) : CGSize(width: 640, height: 360)
    configuration.frameRate = 15
    return engine.setVideoEncoderConfiguration(configuration)
  }

  private static func requestMediaPermission(_ media: AVMediaType, completion: @escaping (Bool) -> Void) {
    switch AVCaptureDevice.authorizationStatus(for: media) {
    case .authorized: completion(true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: media) { allowed in DispatchQueue.main.async { completion(allowed) } }
    default: completion(false)
    }
  }

  private func failJoin(_ ticket: SessionGate.Ticket, code: String, message: String, sdkCode: Int? = nil) {
    guard gate.isCurrent(ticket) else { return }
    let completion = pendingJoin; pendingJoin = nil
    leave(ticket.sessionId)
    completion?(sdkCode.map { self.sdkError($0, operation: "join", recovery: "retryCall") } ?? error(code, message))
  }

  private func leave(_ id: String, forBackground: Bool = false, endObservation: Bool = true, completion: ((String) -> Void)? = nil) {
    if endObservation { endPhoneObservation(id) }
    if Self.retirement.waitIfReleasing(id, completion: completion) { return }
    guard gate.beginLeave(id) != nil else {
      completion?(lastReleasedId == id ? lastReleaseStatus : "released")
      return
    }
    cancelVideoRetry()
    cancelAudioRetry()
    recovery = AudioRecovery()
    backgroundAudio = BackgroundAudio()
    pendingAudioEvent = nil
    let cancelledJoin = pendingJoin; pendingJoin = nil
    speakerCheck?.cancel()
    speakerCheck = nil
    unplugCheck?.cancel()
    unplugCheck = nil
    headset = HeadsetHandoff()
    var policy = CleanupPolicy()
    inputCheck?.cancel()
    inputCheck = nil
    let microphone = waitingMic
    // Releasing the tap may remove our last execution source. Only request
    // the time needed to destroy an existing background engine.
    var task = UIBackgroundTaskIdentifier.invalid
    func finishTask() {
      guard task != .invalid else { return }
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    if microphone != nil && engine != nil && hostInBackground {
      task = UIApplication.shared.beginBackgroundTask(withName: "customer_rtc.leave", expirationHandler: finishTask)
    }
    waitingMic = nil
    microphone?.stop()
    let hadVideo = deferredVideo == nil
    deferredVideo = nil
    foregroundAdmission = nil
    deferredJoinConfirmed = false
    let retiringEngine = engine
    if let engine = retiringEngine {
      engine.delegate = nil
      if hadVideo {
        policy.stop(engine.stopPreview())
        policy.stop(engine.enableLocalVideo(false))
      }
      policy.stop(engine.enableLocalAudio(false))
      policy.stop(engine.setupLocalVideo(nil))
      if let uid = remoteUid {
        let canvas = AgoraRtcVideoCanvas(); canvas.uid = uid
        policy.stop(engine.setupRemoteVideo(canvas))
      }
      policy.stop(engine.leaveChannel(nil))
      if let track = microphone?.track { policy.stop(engine.destroyCustomAudioTrack(track)) }
    }
    engine = nil; delegate = nil; remoteUid = nil; hasRemoteFrame = false
    videoGeometry = HostCallOverlay.VideoGeometry()
    boundLocal = nil; boundRemote = nil; localBound = false; boundUid = nil; expectedPeer = nil
    let finish = { [self] () -> String in
      if microphone?.releaseSession() == false { policy.stop(-1) }
      policy.destroyReturned()
      let status = policy.releaseStatus!
      lastReleasedId = id
      lastReleaseStatus = status
      gate.finishLeave()
      Self.sdkOwner = nil
      cancelledJoin?(forBackground ? error("host_background", "App backgrounded during this session") :
        error("cancelled", "Join cancelled"))
      return status
    }
    if retiringEngine != nil {
      Self.retirement.start(id, destroy: { AgoraRtcEngineKit.destroy() }, finish: {
        defer { finishTask() }
        return finish()
      }, completion: completion)
    } else {
      let status = finish()
      completion?(status)
    }
  }

  func addVideo(_ view: NativeVideoView, id: Int64) { videos.setObject(view, forKey: NSNumber(value: id)); bindVideos() }
  func removeVideo(_ id: Int64, role: String) {
    videos.removeObject(forKey: NSNumber(value: id))
    bindVideos()
  }

  // Prefer the visible host overlay. Fall back to the latest Flutter view for that role.
  private func canvasTarget(_ role: String, _ ticket: SessionGate.Ticket) -> UIView? {
    if let host = overlay, host.superview != nil, host.sessionId == ticket.sessionId {
      return role == "local" ? host.localVideo : host.remoteVideo
    }
    let ids = (videos.keyEnumerator().allObjects as? [NSNumber] ?? []).sorted { $0.int64Value > $1.int64Value }
    for id in ids {
      if let view = videos.object(forKey: id), !view.probe, view.role == role { return view.view() }
    }
    return nil
  }

  @discardableResult private func bindVideos(force: Bool = false) -> Int32 {
    guard let engine = engine, let ticket = gate.ticket, deferredVideo == nil else { return 0 }
    var failure: Int32 = 0
    func report(_ code: Int32, _ role: String, _ target: UIView?) {
      if code != 0 {
        failure = code
        callback(ticket, type: "videoBindingError", values: ["role": role, "details": ["sdkCode": Int(code)]])
      } else if target != nil && !(role == "local" && backgroundAudio.needsCameraRestore(ticket)) {
        callback(ticket, type: "videoBound", values: ["role": role])
      }
    }
    let local = canvasTarget("local", ticket)
    if force || local !== boundLocal || (localBound && local == nil) {
      let canvas = AgoraRtcVideoCanvas(); canvas.view = local; canvas.uid = 0; canvas.renderMode = .hidden
      let code = engine.setupLocalVideo(local == nil ? nil : canvas)
      if code == 0 { boundLocal = local; localBound = local != nil }
      report(code, "local", local)
    }
    if let uid = remoteUid {
      let remote = canvasTarget("remote", ticket)
      if force || remote !== boundRemote || (boundUid != nil && (boundUid != uid || remote == nil)) {
        let canvas = AgoraRtcVideoCanvas(); canvas.view = remote; canvas.uid = uid; canvas.renderMode = .hidden
        let code = engine.setupRemoteVideo(canvas)
        if code == 0 { boundRemote = remote; boundUid = remote == nil ? nil : uid }
        report(code, "remote", remote)
      }
    }
    return failure
  }
  fileprivate func callback(_ ticket: SessionGate.Ticket, type: String, values: [String: Any] = [:]) {
    guard gate.isCurrent(ticket) else { return }
    var event = values; event["type"] = type; event["sessionId"] = ticket.sessionId; emit(event)
  }
  fileprivate func admitted(_ ticket: SessionGate.Ticket, uid: UInt) {
    guard gate.isCurrent(ticket), let engine, presentation["phase"] as? String != "ending" else { return }
    if let mic = waitingMic {
      refreshPhoneState()
      guard gate.isCurrent(ticket) else { return }
      mic.joined(ticket, engine: engine, muted: desiredMute || recovery.interrupted || recovery.needsRestore || phoneState != .idle)
    }
    callback(ticket, type: "joined", values: ["uid": uid])
    reportAudioRoute(ticket)
    if desiredSpeaker && UIScreen.main.isCaptured { scheduleRouteCheck(ticket) }
    if deferredVideo != nil {
      deferredJoinConfirmed = true
      restoreVideoIfActive()
    }
  }

  fileprivate func peerJoined(_ ticket: SessionGate.Ticket, uid: UInt) {
    guard gate.isCurrent(ticket), remoteUid == nil, expectedPeer == nil || expectedPeer == uid,
          let engine = engine else { return }
    let audio = engine.muteRemoteAudioStream(uid, mute: false)
    let status = audio == 0 && deferredVideo == nil ? engine.muteRemoteVideoStream(uid, mute: false) : audio
    guard status == 0 else {
      _ = engine.muteRemoteAudioStream(uid, mute: true)
      _ = engine.muteRemoteVideoStream(uid, mute: true)
      callback(ticket, type: "error", values: ["code": "sdkError", "details": ["sdkCode": Int(status)]])
      leave(ticket.sessionId); return
    }
    remoteUid = uid; hasRemoteFrame = false; bindVideos()
    callback(ticket, type: "remoteJoined", values: ["uid": uid])
  }
  fileprivate func peerLeft(_ ticket: SessionGate.Ticket, uid: UInt) {
    guard gate.isCurrent(ticket), remoteUid == uid else { return }
    let canvas = AgoraRtcVideoCanvas(); canvas.uid = uid; engine?.setupRemoteVideo(canvas)
    _ = engine?.muteRemoteAudioStream(uid, mute: true)
    _ = engine?.muteRemoteVideoStream(uid, mute: true)
    boundUid = nil; boundRemote = nil; remoteUid = nil; hasRemoteFrame = false
    videoGeometry.remote = nil
    callback(ticket, type: "remoteLeft", values: ["uid": uid])
  }
  fileprivate func videoSize(_ ticket: SessionGate.Ticket, uid: UInt, size: CGSize, rotation: Int? = nil) {
    guard gate.isCurrent(ticket), let displaySize = HostCallOverlay.VideoGeometry.displaySize(size, rotation: rotation ?? 0)
      else { return }
    // A first-frame callback can follow a more precise size/rotation callback.
    if uid == 0 {
      if videoGeometry.local == nil || rotation != nil { videoGeometry.local = displaySize }
    } else if remoteUid == uid, videoGeometry.remote == nil || rotation != nil {
      videoGeometry.remote = displaySize
    }
  }

  fileprivate func peerFrame(_ ticket: SessionGate.Ticket, uid: UInt) {
    guard gate.isCurrent(ticket), remoteUid == uid, !hasRemoteFrame else { return }
    hasRemoteFrame = true; callback(ticket, type: "remoteVideo", values: ["uid": uid])
  }
  fileprivate func localAudio(_ ticket: SessionGate.Ticket, state: AgoraAudioLocalState, reason: AgoraAudioLocalReason) {
    guard gate.isCurrent(ticket) else { return }
    if waitingMic == nil {
      if reason == .interrupted || reason == .deviceBusy || reason == .recordFailure {
        // A standalone foreground failure can be the only signal. Coalesce
        // callbacks while CallKit catches up instead of restarting recursively.
        if !recovery.capturePending {
          NSLog("[CustomerRTC] audio capture interrupted reason=%lu", reason.rawValue)
        }
        recovery.captureLost()
        let justDismissed = ringDismissedAt.map { ProcessInfo.processInfo.systemUptime - $0 < 2 } ?? false
        let delayed = backgroundAudio.consumeLateAudioInterruption(ticket)
        if (justDismissed || delayed) && restoreRetry == nil && !restoringAudio { refreshPhoneState() }
        else { scheduleAudioRetry(ticket) }
      } else if reason == .deviceNoPermission {
        // A permission failure is not transient device contention.
        recovery.endCaptureRecovery()
        if !recovery.needsRestore { cancelAudioRetry() }
      } else if state == .encoding {
        audioEncoded(ticket)
      }
      // STOPPED and RECORDING during a restart do not confirm an uplink.
      if recovery.capturePending && reason == .OK && state != .failed { return }
    }
    let observed = recovery.capturePending ? AgoraAudioLocalState.failed : state
    callback(ticket, type: "mediaTrackState", values: ["track": "localAudio", "state": observed.rawValue, "reason": reason.rawValue])
  }

  fileprivate func audioEncoded(_ ticket: SessionGate.Ticket, fromStats: Bool = false,
                                observedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard gate.isCurrent(ticket), waitingMic == nil, recovery.capturePending,
          !desiredMute, !recovery.interrupted, phoneState == .idle else { return }
    if fromStats && !recovery.hasFreshStats(at: observedAt) { return }
    recovery.endCaptureRecovery()
    if !recovery.needsRestore { cancelAudioRetry() }
    if fromStats {
      // Some SDK versions resume sending without a second state transition.
      callback(ticket, type: "mediaTrackState", values: ["track": "localAudio",
        "state": AgoraAudioLocalState.encoding.rawValue, "reason": 0, "source": "localAudioStats"])
    }
    NSLog("[CustomerRTC] audio encoding resumed")
  }

  fileprivate func network(_ ticket: SessionGate.Ticket, _ uid: UInt, _ tx: UInt, _ rx: UInt) {
    guard uid == 0 || uid == remoteUid else { return }
    callback(ticket, type: "networkQuality", values: ["uid": uid, "txQuality": tx, "rxQuality": rx])
  }

  fileprivate func remoteTrack(_ ticket: SessionGate.Ticket, uid: UInt, state: UInt, reason: UInt) {
    guard gate.isCurrent(ticket), remoteUid == uid else { return }
    if state == 0 || state == 4 { hasRemoteFrame = false }
    callback(ticket, type: "mediaTrackState", values: ["track": "remoteVideo", "uid": uid, "state": state, "reason": reason])
  }

  fileprivate func peerRenderStats(_ ticket: SessionGate.Ticket, uid: UInt, frames: Int) {
    guard gate.isCurrent(ticket), remoteUid == uid else { return }
    callback(ticket, type: "remoteVideoStats", values: ["uid": uid, "rendererOutputFrameRate": frames])
  }
}

private final class CallDelegate: NSObject, AgoraRtcEngineDelegate {
  private weak var owner: CustomerRtcPlugin?
  private let ticket: SessionGate.Ticket
  init(owner: CustomerRtcPlugin, ticket: SessionGate.Ticket) { self.owner = owner; self.ticket = ticket }
  private func deliver(_ block: @escaping (CustomerRtcPlugin, SessionGate.Ticket) -> Void) {
    let ticket = self.ticket
    DispatchQueue.main.async { [weak owner] in if let owner = owner { block(owner, ticket) } }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, localVideoStateChangedOf state: AgoraVideoLocalState, reason: AgoraLocalVideoStreamReason, sourceType: AgoraVideoSourceType) {
    guard sourceType.rawValue == 0 else { return }
    deliver { $0.callback($1, type: "mediaTrackState", values: ["track": "localVideo", "state": state.rawValue, "reason": reason.rawValue]) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, localAudioStats stats: AgoraRtcLocalAudioStats) {
    guard stats.sentBitrate > 0 else { return }
    let observedAt = ProcessInfo.processInfo.systemUptime
    deliver { $0.audioEncoded($1, fromStats: true, observedAt: observedAt) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, localAudioStateChanged state: AgoraAudioLocalState, reason: AgoraAudioLocalReason) {
    deliver { $0.localAudio($1, state: state, reason: reason) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStateChangedOfUid uid: UInt, state: AgoraVideoRemoteState, reason: AgoraVideoRemoteReason, elapsed: Int) {
    deliver { $0.remoteTrack($1, uid: uid, state: state.rawValue, reason: reason.rawValue) }
  }

  func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) { deliver { $0.admitted($1, uid: uid) } }
  func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinedOfUid uid: UInt, elapsed: Int) { deliver { $0.peerJoined($1, uid: uid) } }
  func rtcEngine(_ engine: AgoraRtcEngineKit, didOfflineOfUid uid: UInt, reason: AgoraUserOfflineReason) { deliver { $0.peerLeft($1, uid: uid) } }
  func rtcEngine(_ engine: AgoraRtcEngineKit, firstLocalVideoFrameWith size: CGSize, elapsed: Int, sourceType: AgoraVideoSourceType) {
    guard sourceType == .camera else { return }
    deliver { $0.videoSize($1, uid: 0, size: size) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, videoSizeChangedOf source: AgoraVideoSourceType,
                 uid: UInt, size: CGSize, rotation: Int) {
    guard uid != 0 || source == .camera else { return }
    deliver { $0.videoSize($1, uid: uid, size: size, rotation: rotation) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, firstRemoteVideoFrameOfUid uid: UInt, size: CGSize, elapsed: Int) {
    deliver { $0.videoSize($1, uid: uid, size: size); $0.peerFrame($1, uid: uid) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStats stats: AgoraRtcRemoteVideoStats) {
    let uid = stats.uid; let frames = stats.rendererOutputFrameRate
    deliver { $0.peerRenderStats($1, uid: uid, frames: frames) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, tokenPrivilegeWillExpire token: String) { deliver { $0.callback($1, type: "tokenRequired") } }
  func rtcEngineRequestToken(_ engine: AgoraRtcEngineKit) { deliver { $0.callback($1, type: "tokenRequired") } }
  func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) { deliver { $0.callback($1, type: "error", values: ["code": "sdkError", "message": "Native RTC error", "details": ["sdkCode": errorCode.rawValue, "operation": "event", "recovery": "retryCall"]]) } }
  func rtcEngine(_ engine: AgoraRtcEngineKit, networkQuality uid: UInt, txQuality: AgoraNetworkQuality, rxQuality: AgoraNetworkQuality) {
    deliver { $0.network($1, uid, txQuality.rawValue, rxQuality.rawValue) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, didAudioRouteChanged routing: AgoraAudioOutputRouting) {
    let route: String
    switch routing {
    case .headset, .headsetNoMic, .usb: route = "wired"
    case .earpiece: route = "earpiece"
    case .speakerphone, .loudspeaker: route = "speaker"
    case .bluetoothDeviceHfp, .bluetoothDeviceA2dp: route = "bluetooth"
    default: route = "other"
    }
    deliver { $0.reportAudioRoute($1, fallback: route) }
  }
  func rtcEngine(_ engine: AgoraRtcEngineKit, connectionChangedTo state: AgoraConnectionState, reason: AgoraConnectionChangedReason) {
    let value: String
    switch state { case .connecting: value = "connecting"; case .connected: value = "connected"; case .reconnecting: value = "reconnecting"; case .failed: value = "failed"; default: value = "disconnected" }
    deliver { $0.callback($1, type: "connection", values: ["state": value, "reason": reason.rawValue]) }
  }
}
