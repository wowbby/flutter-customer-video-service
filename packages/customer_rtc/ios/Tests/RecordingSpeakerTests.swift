import Foundation

@main enum RecordingSpeakerTests {
  static func main() {
    var actions: [Bool] = []
    func request(captured: Bool = true, wantsSpeaker: Bool = true,
                 defaultSpeaker: Bool = true, receiverOnly: Bool = true) {
      RecordingSpeaker.refresh(captured: captured, wantsSpeaker: wantsSpeaker,
                              defaultSpeaker: defaultSpeaker, receiverOnly: receiverOnly) {
        actions.append($0)
      }
    }
    request(captured: false)
    request(wantsSpeaker: false)
    request(defaultSpeaker: false)
    request(receiverOnly: false)
    precondition(actions.isEmpty, "leave normal calls, external devices and manual receiver alone")
    request()
    precondition(actions == [false, true], "a stale speaker flag must be changed, not just assigned again")
    enum Failure: Error { case rejected }
    actions.removeAll()
    RecordingSpeaker.refresh(captured: true, wantsSpeaker: true, defaultSpeaker: true, receiverOnly: true) {
      actions.append($0)
      throw Failure.rejected
    }
    precondition(actions == [false], "a failed reset must not block admission")

    for recoverable in [true, false] {
      actions.removeAll()
      RecordingSpeaker.refresh(captured: true, wantsSpeaker: true, defaultSpeaker: true, receiverOnly: true) {
        actions.append($0)
        if actions.count == 2 || (!recoverable && actions.count > 2) { throw Failure.rejected }
      }
      precondition(actions == [false, true, true], "restore the original options once if reapplying fails")
    }
    print("RecordingSpeaker: stale flag, manual receiver, healthy and unavailable routes passed")
  }
}
