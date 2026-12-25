import Foundation

@main enum AudioRecoveryTests {
  static func main() {
    var audio = AudioRecovery()
    precondition(audio.retryDelay(muted: false, foreground: true) == nil)
    // A capture failure alone is sufficient, even without a phone or background transition.
    audio.captureLost()
    precondition(audio.needsRestore && audio.capturePending)
    for attempt in 1...5 {
      audio.beginAttempt()
      audio.finishAttempt(success: false, muted: false, now: Double(attempt))
      let delay = audio.retryDelay(muted: false, foreground: true)
      precondition(delay == (attempt <= 3 ? 0.5 : 3))
    }
    precondition(audio.retryDelay(muted: false, foreground: false) == nil)
    audio.beginAttempt()
    audio.finishAttempt(success: true, muted: false, now: 6)
    precondition(!audio.needsRestore && audio.capturePending, "SDK success does not prove encoding")
    precondition(audio.retryDelay(muted: false, foreground: true) == 3)
    precondition(!audio.hasFreshStats(at: 6.2), "ignore a stats interval spanning the failure")
    precondition(audio.hasFreshStats(at: 8.5))
    precondition(!audio.takeRestart(muted: false, foreground: true, now: 10))
    precondition(!audio.takeRestart(muted: true, foreground: true, now: 12))
    precondition(!audio.takeRestart(muted: false, foreground: false, now: 12))
    precondition(audio.takeRestart(muted: false, foreground: true, now: 12))
    audio.finishAttempt(success: true, muted: false, now: 12)
    precondition(!audio.takeRestart(muted: false, foreground: true, now: 19))
    audio.endCaptureRecovery()
    precondition(audio.retryDelay(muted: false, foreground: true) == nil)
    precondition(!audio.capturePending && audio.attempts == 0)

    // A suppressed uplink must not cause a retry loop or discard the pending capture.
    audio.captureLost()
    audio.beginAttempt()
    audio.finishAttempt(success: true, muted: true, now: 10)
    precondition(audio.retryDelay(muted: true, foreground: true) == nil)
    precondition(audio.capturePending && !audio.hasFreshStats(at: 14))
    precondition(audio.retryDelay(muted: false, foreground: true) != nil)
    audio.interrupted = true
    audio.needsRestore = true
    precondition(audio.retryDelay(muted: false, foreground: false) == nil)
    precondition(audio.retryDelay(muted: false, foreground: true) == 3)
    audio.interrupted = false
    audio.endCaptureRecovery()
    precondition(audio.needsRestore, "capture confirmation must not discard pending playout")
    audio.beginAttempt()
    audio.finishAttempt(success: true, muted: false, now: 15)
    precondition(audio.retryDelay(muted: false, foreground: true) == nil)
    audio.captureLost()
    audio.beginAttempt()
    audio.finishAttempt(success: true, muted: false, now: 16)
    audio.pauseConfirmation()
    precondition(!audio.takeRestart(muted: false, foreground: true, now: 26))
    audio.beginAttempt()
    audio.finishAttempt(success: true, muted: false, now: 27)
    audio.captureLost()
    precondition(!audio.hasFreshStats(at: 30))
    precondition(audio.takeRestart(muted: false, foreground: true, now: 33))
    audio.endCaptureRecovery()
    precondition(!audio.capturePending)
    print("AudioRecovery: interruption, slow retry, encoding confirmation, mute and playout passed")
  }
}
