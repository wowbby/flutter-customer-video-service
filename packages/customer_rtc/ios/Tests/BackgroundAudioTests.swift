import Foundation

@main enum BackgroundAudioTests {
  static func waitingAdmission() {
    let gate = SessionGate()
    let call = gate.reserve("admission")!
    var waiting: [String: Any] = [
      "sessionId": "admission", "phase": "waiting", "waitingAudio": true,
      "businessState": "ringing", "mode": "full"
    ]
    func allowed(active: Bool = true, permission: Bool = true, idle: Bool = true) -> Bool {
      WaitingAudio.canStart(waiting, observed: "admission", active: active, authorized: permission, phoneIdle: idle)
    }
    let args: [String: Any] = ["sessionId": "admission", "waitingAudio": true]
    precondition(allowed())
    for active in [true, false] {
      for background in [true, false] {
        for retained in [true, false] {
          for interrupted in [true, false] {
            let standard = WaitingAudio.useNativeMic(active: active, hostBackground: background,
              retained: retained, interrupted: interrupted)
            precondition(standard == (active && !background && !retained && !interrupted))
          }
        }
      }
    }
    precondition(!allowed(active: false) && !allowed(permission: false) && !allowed(idle: false))
    for key in ["admissionPending", "probe"] {
      waiting[key] = true
      precondition(!allowed())
      waiting[key] = nil
    }
    waiting["waitingAudio"] = false
    precondition(!allowed())
    waiting["waitingAudio"] = true
    waiting["sessionId"] = "other"
    precondition(!allowed())
    waiting["sessionId"] = "admission"
    precondition(!WaitingAudio.canJoin(waiting, args: args, ticket: call))
    let background = BackgroundAudio()
    func noCamera(_ enabled: Bool) -> Int32 { precondition(!enabled); return 0 }
    precondition(!background.enter(call, snapshot: waiting, setVideo: noCamera))
    precondition(background.enter(call, snapshot: waiting, waitingCapture: true, setVideo: noCamera))
    precondition(background.resumeWaiting(call))
    precondition(!background.resumeWaiting(call))
    waiting["phase"] = "joining"
    precondition(!allowed(), "joining cannot open a new microphone in the background")
    precondition(!WaitingAudio.canJoin(waiting, args: args, ticket: call), "no business answer")
    waiting["businessState"] = "accepted"
    precondition(WaitingAudio.canJoin(waiting, args: args, ticket: call))
    precondition(!WaitingAudio.canJoin(waiting, args: ["sessionId": "admission"], ticket: call))
    precondition(!WaitingAudio.canJoin(waiting, args: ["sessionId": "old", "waitingAudio": true], ticket: call))
    precondition(!WaitingAudio.canJoin(waiting, args: args, ticket: nil))
    precondition(background.enter(call, snapshot: waiting, waitingCapture: true, setVideo: noCamera))
    precondition(background.resume(call, active: false, setVideo: noCamera) == nil)
    var opens = 0
    precondition(background.resume(call, active: true) { enabled in
      if enabled { opens += 1 }
      return 0
    } == 0)
    precondition(opens == 1, "the first foreground after a background join restores video once")
    background.deferCamera(call)
    precondition(background.retryCamera(call, active: false, setVideo: noCamera) == nil)
    precondition(background.enter(call, snapshot: waiting, waitingCapture: true, setVideo: noCamera))
    precondition(!background.canRetryCamera(call), "a background transition during join cancels inactive UI work")
    precondition(background.resume(call, active: true, setVideo: { _ in 0 }) == 0)
    background.deferCamera(call)
    precondition(background.retryCamera(call, active: true, setVideo: { _ in 0 }) == 0)
    precondition(!background.canRetryCamera(call))
    waiting["phase"] = "ending"
    precondition(!WaitingAudio.canJoin(waiting, args: args, ticket: call))
    precondition(!background.enter(call, snapshot: waiting, waitingCapture: true, setVideo: noCamera))

    var stream = AudioPublication(call)
    stream.setBlocked(false, now: 5)
    precondition(!stream.permits(99), "unmuting before successful admission must discard all input")
    stream.admit(call, muted: false, now: 100)
    precondition(!stream.permits(99) && !stream.permits(100) && stream.permits(101))
    stream.setBlocked(true, now: 102)
    stream.admit(call, muted: false, now: 103)
    precondition(!stream.permits(104), "duplicate join cannot override phone or user mute")
    stream.setBlocked(false, now: 105)
    precondition(!stream.permits(104) && !stream.permits(105) && stream.permits(106))
    stream.close()
    stream.setBlocked(false, now: 107)
    precondition(!stream.permits(108))
    _ = gate.beginLeave("admission")
    gate.finishLeave()
    let redial = gate.reserve("admission")!
    var next = AudioPublication(redial)
    next.admit(call, muted: false, now: 150)
    precondition(!next.permits(151), "the previous generation cannot publish")
    next.admit(redial, muted: true, now: 160)
    precondition(!next.permits(162))
    next.setBlocked(false, now: 170)
    precondition(!next.permits(162) && next.permits(171))
    print("WaitingAudio: admission, cleanup, late buffers, mute, calls and ticket isolation passed")
  }

  static func ringbackInput() {
    enum Failure: Error { case processing, capture }
    for track in [nil, 0, 9] as [Int?] {
      for speaker in [true, false] {
        for supported in [true, false] {
          var attempts = [Bool]()
          WaitingAudio.startInput(track: track, speaker: speaker, supportsDucking: supported) {
            attempts.append($0)
          }
          precondition(attempts == [track == nil && speaker && supported],
            "only speaker ringback may opt in, never restart voice processing for a retained track")
        }
      }
    }

    var attempts = [Bool]()
    do {
      try WaitingAudio.startInput(track: nil, speaker: true, supportsDucking: true) { processed in
        attempts.append(processed)
        if processed { throw Failure.processing }
      }
      precondition(attempts == [true, false], "fall back to ordinary capture exactly once")
    } catch { preconditionFailure("plain capture was available") }

    for track in [nil, 0] as [Int?] {
      attempts.removeAll()
      do {
        try WaitingAudio.startInput(track: track, speaker: true, supportsDucking: true) { processed in
          attempts.append(processed)
          throw processed ? Failure.processing : Failure.capture
        }
        preconditionFailure("a real input failure must reach existing recovery")
      } catch Failure.capture {
        precondition(attempts == (track == nil ? [true, false] : [false]))
      } catch { preconditionFailure("unexpected error") }
    }
    print("Ringback: speaker, compatibility, custom track recovery and fallback passed")
  }

  static func main() {
    ringbackInput()
    waitingAdmission()
    let gate = SessionGate()
    let ticket = gate.reserve("call")!
    let snapshot: [String: Any] = ["sessionId": "call", "backgroundAudio": true, "phase": "connecting"]
    var cameraCalls = [Bool]()
    func apply(_ enabled: Bool) -> Int32 { cameraCalls.append(enabled); return 0 }
    let audio = BackgroundAudio()
    for ineligible in [
      ["sessionId": "call", "phase": "waiting"],
      ["sessionId": "call", "phase": "connected"],
      ["sessionId": "other", "backgroundAudio": true],
      ["sessionId": "call", "phase": "ending", "backgroundAudio": true]
    ] as [[String: Any]] {
      precondition(!audio.enter(ticket, snapshot: ineligible, setVideo: apply))
    }
    precondition(audio.setCamera(true, background: true, setVideo: apply) == nil)
    precondition(cameraCalls.isEmpty)
    precondition(!audio.enter(ticket, snapshot: snapshot, setVideo: { _ in -1 }))
    precondition(audio.owner == nil, "a failed camera stop must not enter background audio")
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.owner == ticket)
    precondition(!audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.setCamera(true, background: false, setVideo: apply) == 0)
    precondition(cameraCalls == [false], "late controls or repeated transitions must not start the camera")
    precondition(audio.resume(ticket, active: false, setVideo: apply) == nil)
    precondition(audio.resume(ticket, active: true, setVideo: apply) == 0)
    precondition(audio.resume(ticket, active: true, setVideo: apply) == nil)
    precondition(cameraCalls == [false, true])

    cameraCalls.removeAll()
    precondition(audio.setCamera(false, background: false, setVideo: apply) == 0)
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.resume(ticket, active: true, setVideo: apply) == 0)
    precondition(cameraCalls == [false], "an explicitly disabled camera must stay off")
    precondition(audio.setCamera(true, background: false, setVideo: apply) == 0)
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.setCamera(false, background: true, setVideo: apply) == 0)
    precondition(audio.resume(ticket, active: true, setVideo: apply) == 0)
    precondition(cameraCalls == [false, true, false], "a final disable request takes precedence over automatic restoration")

    precondition(audio.setCamera(true, background: false, setVideo: apply) == 0)
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.resume(ticket, active: true, setVideo: { _ in -9 }) == -9)
    precondition(audio.owner == nil && audio.canRetryCamera(ticket))
    precondition(audio.retryCamera(ticket, active: false, setVideo: apply) == nil)
    precondition(audio.retryCamera(ticket, active: true, setVideo: { _ in -9 }) == -9)
    precondition(audio.retryCamera(ticket, active: true, setVideo: { _ in -8 }) == -8)
    precondition(!audio.canRetryCamera(ticket), "two retries at most after the first attempt")
    precondition(audio.retryCamera(ticket, active: true, setVideo: apply) == nil)
    precondition(audio.retryCamera(ticket, active: false, manual: true, setVideo: apply) == nil)
    precondition(audio.retryCamera(ticket, active: true, manual: true, setVideo: apply) == 0)
    precondition(!audio.needsCameraRestore(ticket))
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.resume(ticket, active: true, setVideo: { _ in -7 }) == -7)
    precondition(audio.retryCamera(ticket, active: true, setVideo: apply) == 0)
    precondition(!audio.canRetryCamera(ticket), "first successful retry ends recovery")

    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.resume(ticket, active: true, setVideo: { _ in -3 }) == -3)
    precondition(audio.setCamera(false, background: false, setVideo: apply) == 0)
    precondition(audio.retryCamera(ticket, active: true, manual: true, setVideo: apply) == nil)
    precondition(cameraCalls.last == false, "user switching off cancels delayed and manual recovery")
    precondition(audio.setCamera(true, background: false, setVideo: apply) == 0)
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.resume(ticket, active: true, setVideo: { _ in -4 }) == -4)
    precondition(audio.consumeLateAudioInterruption(ticket))
    precondition(!audio.consumeLateAudioInterruption(ticket), "no retry loop on repeated capture failures")
    audio.expectLateAudioInterruption(ticket, now: 1)
    precondition(audio.consumeLateAudioInterruption(ticket, now: 3), "a new interruption starts another recovery window")
    audio.expectLateAudioInterruption(ticket, now: 10)
    precondition(!audio.consumeLateAudioInterruption(ticket, now: 16), "ignore an unrelated later audio interruption")
    precondition(audio.enter(ticket, snapshot: snapshot, setVideo: apply))
    precondition(audio.retryCamera(ticket, active: true, setVideo: apply) == nil, "a second lock cancels retry")
    precondition(audio.resume(ticket, active: true, setVideo: { _ in -3 }) == -3)
    _ = gate.beginLeave("call")
    gate.finishLeave()
    let redial = gate.reserve("call")!
    precondition(audio.resume(redial, active: true, setVideo: apply) == nil)
    precondition(audio.retryCamera(redial, active: true, setVideo: apply) == nil)
    precondition(!audio.consumeLateAudioInterruption(redial))
    precondition(cameraCalls.last == false, "a late foreground callback cannot restore a reused session ID")
    print("BackgroundAudio: eligibility, privacy, foreground restoration, failures and redial passed")
  }
}
