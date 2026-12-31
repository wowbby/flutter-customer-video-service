import Foundation

/// Main-thread state for one RTC session. The camera preference belongs to the
/// user, so temporarily stopping capture must not toggle the call's UI state.
final class BackgroundAudio {
  private(set) var owner: SessionGate.Ticket?
  private var cameraEnabled = true
  private var pendingCamera: SessionGate.Ticket?
  private var attemptsLeft = 0
  private var delayedAudio: (ticket: SessionGate.Ticket, deadline: TimeInterval)?

  func setCamera(_ enabled: Bool, background: Bool, setVideo: (Bool) -> Int32) -> Int32? {
    // A method sent just before backgrounding can arrive after suspension.
    if owner != nil {
      cameraEnabled = enabled
      return 0
    }
    guard !background || !enabled else { return nil }
    let status = setVideo(enabled)
    if status == 0 {
      pendingCamera = nil
      cameraEnabled = enabled
    }
    return status
  }

  func enter(_ ticket: SessionGate.Ticket, snapshot: [String: Any], waitingCapture: Bool = false, setVideo: (Bool) -> Int32) -> Bool {
    // The waiting flag alone never permits a background transition. Its owner
    // must already have started authorized foreground capture for this ticket.
    guard owner == nil, snapshot["sessionId"] as? String == ticket.sessionId,
          snapshot["backgroundAudio"] as? Bool == true || (waitingCapture && WaitingAudio.permitted(snapshot, id: ticket.sessionId)),
          snapshot["phase"] as? String != "ending",
          !cameraEnabled || setVideo(false) == 0 else { return false }
    owner = ticket
    pendingCamera = nil
    delayedAudio = nil
    return true
  }

  func deferCamera(_ ticket: SessionGate.Ticket) {
    guard cameraEnabled, owner == nil else { return }
    pendingCamera = ticket
    attemptsLeft = 3
  }

  func resumeWaiting(_ ticket: SessionGate.Ticket) -> Bool {
    guard owner == ticket else { return false }
    owner = nil
    return true
  }

  /// nil means no transition. A nonzero SDK status is a recoverable video
  /// failure and must not tear down the audio conversation.
  func resume(_ ticket: SessionGate.Ticket, active: Bool, setVideo: (Bool) -> Int32) -> Int32? {
    guard active, owner == ticket else { return nil }
    owner = nil
    expectLateAudioInterruption(ticket)
    guard cameraEnabled else { return 0 }
    pendingCamera = ticket
    attemptsLeft = 3
    return retryCamera(ticket, active: active, setVideo: setVideo)
  }

  func needsCameraRestore(_ ticket: SessionGate.Ticket) -> Bool {
    pendingCamera == ticket && owner == nil && cameraEnabled
  }

  func canRetryCamera(_ ticket: SessionGate.Ticket) -> Bool {
    needsCameraRestore(ticket) && attemptsLeft > 0
  }

  func retryCamera(_ ticket: SessionGate.Ticket, active: Bool, manual: Bool = false,
                   setVideo: (Bool) -> Int32) -> Int32? {
    guard active, needsCameraRestore(ticket), manual || attemptsLeft > 0 else { return nil }
    if !manual { attemptsLeft -= 1 }
    let status = setVideo(true)
    if status == 0 { pendingCamera = nil }
    return status
  }

  // The SDK may report deviceBusy after iOS says the interruption ended.
  // Only one such callback may initiate recovery per foreground/resume event.
  func expectLateAudioInterruption(_ ticket: SessionGate.Ticket,
                                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    delayedAudio = (ticket, now + 5)
  }

  func consumeLateAudioInterruption(_ ticket: SessionGate.Ticket,
                                    now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    guard let pending = delayedAudio, pending.ticket == ticket else { return false }
    delayedAudio = nil
    return now <= pending.deadline
  }
}

/// One restoration per headset removal. Transient empty routes do not unlock
/// controls or establish a built-in output during a device handoff.
struct HeadsetHandoff {
  private var attached = false
  private(set) var pending = false

  static func isHeadset(_ route: String?) -> Bool { route == "bluetooth" || route == "wired" }
  static func isBuiltIn(_ route: String?) -> Bool { route == "speaker" || route == "earpiece" }

  mutating func observe(_ route: String?, removed: Bool = false) {
    if removed { pending = true }
    guard let route else { return }
    if Self.isBuiltIn(route) {
      if attached { pending = true }
    } else {
      pending = false
    }
    attached = Self.isHeadset(route)
  }

  func canSwitch(_ route: String?) -> Bool {
    Self.isBuiltIn(route) || (route == nil && !attached && !pending)
  }

  // Releasing a manual speaker override is safe while the built-in ports
  // settle. Forcing speaker requires positive evidence of a built-in output.
  func canOverride(_ route: String?, speaker: Bool) -> Bool {
    speaker ? Self.isBuiltIn(route) : canSwitch(route)
  }

  mutating func cancel() { self = HeadsetHandoff() }

  mutating func takeSpeaker(_ route: String?, allowed: Bool) -> Bool {
    guard pending, allowed, Self.isBuiltIn(route) else { return false }
    cancel()
    return true
  }
}

/// On a recorded redial the previous call's default-to-speaker bit can survive
/// while the actual output has reverted to the receiver. Reapply the preference
/// through a real category transition, without restarting the audio engine.
enum RecordingSpeaker {
  static func refresh(captured: Bool, wantsSpeaker: Bool, defaultSpeaker: Bool,
                      receiverOnly: Bool, setDefault: (Bool) throws -> Void) {
    guard captured, wantsSpeaker, defaultSpeaker, receiverOnly else { return }
    do {
      try setDefault(false)
    } catch {
      NSLog("[CustomerRTC] recording speaker reset unavailable")
      return
    }
    do {
      try setDefault(true)
    } catch {
      // The reset succeeded. Try once to restore the original options without
      // failing admission or looping on an unavailable session.
      NSLog("[CustomerRTC] retrying original speaker options")
      try? setDefault(true)
    }
  }
}

/// Restoring the session/playout and confirming the SDK's uplink are separate.
/// A missing encoder callback must not lock the route or undo a user mute.
struct AudioRecovery {
  var interrupted = false
  var needsRestore = false
  var activationFailed = false
  private(set) var capturePending = false
  private(set) var attempts = 0
  private var enabledAt: TimeInterval?
  private var firstAcceptedAt: TimeInterval?
  private var restarted = false

  mutating func captureLost() {
    capturePending = true
    needsRestore = true
    // A repeated busy callback invalidates the stats interval, but does not
    // restart the six-second wait for this same incident.
    enabledAt = nil
  }

  mutating func pauseConfirmation() {
    enabledAt = nil
    firstAcceptedAt = nil
  }

  mutating func beginAttempt() {
    attempts += 1
    needsRestore = false
  }

  mutating func finishAttempt(success: Bool, muted: Bool,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    if !success { needsRestore = true }
    if success && capturePending && !muted {
      if enabledAt == nil { enabledAt = now }
      if firstAcceptedAt == nil { firstAcceptedAt = now }
    } else {
      enabledAt = nil
      if muted { pauseConfirmation() }
    }
    if !needsRestore && (!capturePending || muted) { attempts = 0 }
  }

  // Agora reports local statistics every two seconds. Discard the interval
  // that may still contain samples from before the interruption.
  func hasFreshStats(at now: TimeInterval) -> Bool {
    enabledAt.map { now - $0 >= 2 } ?? false
  }

  // Enabling an already-enabled but stalled SDK input can be a no-op. Allow
  // several stats intervals before a single capture restart for this failure.
  mutating func takeRestart(muted: Bool, foreground: Bool,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    guard foreground, !muted, !interrupted, !restarted, capturePending,
          let since = firstAcceptedAt, now - since >= 6 else { return false }
    restarted = true
    enabledAt = nil
    return true
  }

  mutating func endCaptureRecovery() {
    capturePending = false
    restarted = false
    pauseConfirmation()
    if !needsRestore { attempts = 0 }
  }

  func retryDelay(muted: Bool, foreground: Bool) -> TimeInterval? {
    guard needsRestore || (capturePending && !muted) else { return nil }
    if !interrupted && needsRestore && attempts <= 3 { return 0.5 }
    return foreground ? 3 : nil
  }
}

/// Permissions are scoped to one observed session and are never inferred from
/// a join request or from the presence of a camera view.
enum WaitingAudio {
  static func permitted(_ snapshot: [String: Any], id: String) -> Bool {
    guard !id.isEmpty, snapshot["sessionId"] as? String == id,
          snapshot["waitingAudio"] as? Bool == true,
          snapshot["admissionPending"] as? Bool != true,
          snapshot["probe"] as? Bool != true,
          let phase = snapshot["phase"] as? String else { return false }
    return phase == "waiting" || phase == "joining"
  }

  static func canStart(_ snapshot: [String: Any], observed: String?, active: Bool,
                       authorized: Bool, phoneIdle: Bool) -> Bool {
    guard let id = observed else { return false }
    return active && authorized && phoneIdle && snapshot["phase"] as? String == "waiting" &&
      permitted(snapshot, id: id)
  }

  // A retained custom track already uses Agora's audio processing, including
  // when its input graph is rebuilt after an interruption.
  static func startInput(track: Int?, speaker: Bool, supportsDucking: Bool,
                         start: (_ voiceProcessing: Bool) throws -> Void) rethrows {
    if track == nil && speaker && supportsDucking {
      do {
        try start(true)
        return
      } catch {
        NSLog("[CustomerRTC] waiting voice processing unavailable, retrying plain capture")
      }
    }
    try start(false)
  }

  // Foreground joins should retain the SDK's built-in audio processing.
  // An inactive app can already be on its way to the background.
  static func useNativeMic(active: Bool, hostBackground: Bool, retained: Bool,
                           interrupted: Bool) -> Bool {
    active && !hostBackground && !retained && !interrupted
  }

  static func canJoin(_ snapshot: [String: Any], args: [String: Any], ticket: SessionGate.Ticket?) -> Bool {
    guard let ticket, args["sessionId"] as? String == ticket.sessionId,
          args["waitingAudio"] as? Bool == true else { return false }
    return snapshot["phase"] as? String == "joining" &&
      snapshot["businessState"] as? String == "accepted" && permitted(snapshot, id: ticket.sessionId)
  }
}

/// Host clock boundaries prevent a tap containing pre-answer or muted samples
/// from being forwarded when it is delivered after the user becomes audible.
struct AudioPublication {
  let owner: SessionGate.Ticket
  private(set) var joined = false
  private var earliest: UInt64?
  private var closed = false

  init(_ owner: SessionGate.Ticket) { self.owner = owner }

  mutating func admit(_ ticket: SessionGate.Ticket, muted: Bool, now: UInt64) {
    guard ticket == owner, !closed, !joined else { return }
    joined = true
    setBlocked(muted, now: now)
  }

  mutating func setBlocked(_ blocked: Bool, now: UInt64) {
    if blocked || !joined || closed { earliest = nil }
    else if earliest == nil { earliest = now }
  }

  func permits(_ time: UInt64) -> Bool {
    guard let earliest else { return false }
    return time > earliest
  }

  mutating func close() {
    closed = true
    earliest = nil
  }
}

#if os(iOS)
import AVFoundation
import AgoraRtcKit
import Accelerate
import UIKit

extension RecordingSpeaker {
  static func refreshIfNeeded(_ session: AVAudioSession, wantsSpeaker: Bool) {
    guard UIApplication.shared.applicationState == .active,
          session.category == .playAndRecord, session.mode == .voiceChat else { return }
    let options = session.categoryOptions
    let route = session.currentRoute
    let receiverOnly = route.outputs.map(\.portType) == [.builtInReceiver] &&
      route.inputs.map(\.portType) == [.builtInMic]
    refresh(captured: UIScreen.main.isCaptured, wantsSpeaker: wantsSpeaker,
            defaultSpeaker: options.contains(.defaultToSpeaker), receiverOnly: receiverOnly) { enabled in
      try session.setCategory(.playAndRecord, mode: .voiceChat,
                              options: enabled ? options : options.subtracting(.defaultToSpeaker))
    }
  }
}

/// A single input tap spans queue, admission and conversation. The SDK owns
/// remote playout only. No input samples are read until channel admission.
final class WaitingMicrophone {
  let ticket: SessionGate.Ticket
  private var input: AVAudioEngine?
  private var pausedFormat: AVAudioFormat?
  private let session = AVAudioSession.sharedInstance()
  private var original: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  private let mutex = NSLock()
  private var publication: AudioPublication
  private var destination: ((UnsafeMutableRawPointer, Int, Int) -> Int32)?
  private var generation = 0
  private var failureCount = 0
  private var lastInput: TimeInterval?
  var onFailure: (() -> Void)?
  private(set) var track: Int?
  var running: Bool { input?.isRunning == true }
  func owns(_ graph: AVAudioEngine) -> Bool { graph === input }
  var healthy: Bool {
    guard running else { return false }
    mutex.lock()
    defer { mutex.unlock() }
    return lastInput.map { ProcessInfo.processInfo.systemUptime - $0 < 2 } ?? false
  }

  init(ticket: SessionGate.Ticket) {
    self.ticket = ticket
    publication = AudioPublication(ticket)
  }

  func start(speaker: Bool) throws {
    if original == nil { original = (session.category, session.mode, session.categoryOptions) }
    try configureRoute(speaker)
    try session.setActive(true)
    if running { return }
    let output = session.currentRoute.outputs.first?.portType
    let builtInSpeaker = speaker && (output == .builtInSpeaker || output == .builtInReceiver)
    // Replacing live voice I/O can briefly disrupt the host's playing tone.
    // Only reuse a deliberately paused, healthy waiting input on the same format.
    if let format = pausedFormat, let graph = input, track == nil, builtInSpeaker,
       graph.inputNode.outputFormat(forBus: 0) == format {
      pausedFormat = nil
      do {
        try graph.start()
        if graph.isRunning { return }
      } catch {
        NSLog("[CustomerRTC] waiting microphone resume failed, rebuilding input")
      }
    }
    removeInput()
    let supportsDucking: Bool
    if #available(iOS 17.0, *) { supportsDucking = true } else { supportsDucking = false }
    try WaitingAudio.startInput(track: track, speaker: builtInSpeaker,
                                supportsDucking: supportsDucking) { processed in
      try startGraph(voiceProcessing: processed)
    }
  }

  private func startGraph(voiceProcessing: Bool) throws {
    let graph = AVAudioEngine()
    let node = graph.inputNode
    // The host plays ringback through AVAudioPlayer. Voice chat without
    // processing lowers its level. Enabling processing can change the format.
    if #available(iOS 17.0, *), voiceProcessing {
      try node.setVoiceProcessingEnabled(true)
      node.voiceProcessingOtherAudioDuckingConfiguration =
        .init(enableAdvancedDucking: false, duckingLevel: .min)
    }
    let format = node.outputFormat(forBus: 0)
    let frequency = Int(format.sampleRate)
    guard [8000, 16000, 32000, 44100, 48000].contains(frequency),
          format.commonFormat == .pcmFormatFloat32, format.channelCount > 0, !format.isInterleaved else {
      throw NSError(domain: "customer_rtc.audioFormat", code: -1)
    }
    let revision = generation
    node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(frequency / 100), format: format) { [weak self] pcm, stamp in
      self?.consume(pcm, stamp: stamp, frequency: frequency, revision: revision)
    }
    input = graph
    graph.prepare()
    do {
      try graph.start()
    } catch {
      // Invalidate pending buffers and discard the failed tap before retrying.
      removeInput()
      throw error
    }
  }

  func configureRoute(_ speaker: Bool) throws {
    #if compiler(>=6.2)
    let bluetooth: AVAudioSession.CategoryOptions = .allowBluetoothHFP
    #else
    let bluetooth: AVAudioSession.CategoryOptions = .allowBluetooth
    #endif
    RecordingSpeaker.refreshIfNeeded(session, wantsSpeaker: speaker)
    var options: AVAudioSession.CategoryOptions = [bluetooth]
    if speaker { options.insert(.defaultToSpeaker) }
    if session.category != .playAndRecord || session.mode != .voiceChat ||
       session.categoryOptions.contains(.defaultToSpeaker) != speaker || !session.categoryOptions.contains(bluetooth) {
      try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    }
  }

  // Turning off the voice I/O unit requires a stopped engine. Keep the live
  // background tap and bypass its uplink processing before Agora takes over.
  func handoffToCustomTrack() {
    guard let node = input?.inputNode, node.isVoiceProcessingEnabled else { return }
    node.isVoiceProcessingBypassed = true
  }

  func prepareTrack(on engine: AgoraRtcEngineKit) -> Int32 {
    handoffToCustomTrack()
    engine.setAudioSessionOperationRestriction(.all)
    let audio = engine.enableAudio()
    guard audio == 0 else { return audio }
    let disabled = engine.enableLocalAudio(false)
    guard disabled == 0 else { return disabled }
    let settings = AgoraAudioTrackConfig()
    settings.enableLocalPlayback = false
    // Direct external tracks need explicit echo cancellation and noise suppression.
    settings.enableAudioProcessing = true
    let identifier = engine.createCustomAudioTrack(.direct, config: settings)
    guard identifier >= 0 else { return identifier }
    track = Int(identifier)
    return 0
  }

  func joined(_ current: SessionGate.Ticket, engine: AgoraRtcEngineKit, muted: Bool) {
    guard current == ticket, let track else { return }
    mutex.lock()
    defer { mutex.unlock() }
    guard !publication.joined else { return }
    destination = { [weak engine] pointer, size, frequency in
      engine?.pushExternalAudioFrameRawData(pointer, samples: size, sampleRate: frequency,
        channels: 1, trackId: track, timestamp: 0) ?? -1
    }
    publication.admit(current, muted: muted, now: mach_absolute_time())
  }

  func block(_ blocked: Bool) {
    mutex.lock()
    publication.setBlocked(blocked, now: mach_absolute_time())
    mutex.unlock()
  }

  func pause() {
    block(true)
    guard let graph = input, graph.isRunning else { return }
    if track == nil && healthy && graph.inputNode.isVoiceProcessingEnabled {
      pausedFormat = graph.inputNode.outputFormat(forBus: 0)
    }
    graph.pause()
    mutex.lock()
    lastInput = nil
    mutex.unlock()
  }

  func resetInput() {
    block(true)
    removeInput()
  }

  func stop() {
    mutex.lock()
    publication.close()
    destination = nil
    onFailure = nil
    mutex.unlock()
    removeInput()
  }

  private func removeInput() {
    pausedFormat = nil
    mutex.lock()
    generation += 1
    lastInput = nil
    mutex.unlock()
    if let graph = input {
      graph.inputNode.removeTap(onBus: 0)
      graph.stop()
      input = nil
    }
  }

  func releaseSession() -> Bool {
    guard let original else { return true }
    self.original = nil
    // A system call or another component may already have taken the session.
    guard session.category == .playAndRecord && session.mode == .voiceChat else { return true }
    do {
      try session.setActive(false, options: .notifyOthersOnDeactivation)
      try session.setCategory(original.0, mode: original.1, options: original.2)
      return true
    } catch { return false }
  }

  private func consume(_ pcm: AVAudioPCMBuffer, stamp: AVAudioTime, frequency: Int, revision: Int) {
    // Do not block the audio thread on a route change or hangup.
    guard mutex.try() else { return }
    defer { mutex.unlock() }
    guard generation == revision else { return }
    lastInput = ProcessInfo.processInfo.systemUptime
    guard stamp.isHostTimeValid, publication.permits(stamp.hostTime),
          let send = destination, let inputChannel = pcm.floatChannelData?.pointee else { return }
    // Convert live mono Float32 to signed 16-bit PCM in synchronous 10 ms
    // blocks. No dispatch to a queue, no cross-callback storage of samples.
    let blockSize = frequency / 100
    withUnsafeTemporaryAllocation(of: Int16.self, capacity: blockSize) { samples in
      withUnsafeTemporaryAllocation(of: Float.self, capacity: blockSize) { scaled in
        guard let values = samples.baseAddress, let scratch = scaled.baseAddress else { return }
        var gain: Float = 32767
        var index = 0
        while index < Int(pcm.frameLength) {
          let length = min(blockSize, Int(pcm.frameLength) - index)
          vDSP_vsmul(inputChannel + index, 1, &gain, scratch, 1, vDSP_Length(length))
          vDSP_vfix16(scratch, 1, values, 1, vDSP_Length(length))
          if send(UnsafeMutableRawPointer(values), length, frequency) == 0 {
            failureCount = 0
          } else {
            failureCount += 1
            if failureCount == 50 {
              DispatchQueue.main.async { [weak self] in self?.onFailure?() }
            }
          }
          index += length
        }
      }
    }
  }
}
#endif
