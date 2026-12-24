import UIKit

// Build with HostCallOverlay.swift and the Flutter simulator framework.
@main enum WaitingOverlayTests {
  @MainActor static func visibleLabels(_ view: UIView) -> [String] {
    guard !view.isHidden else { return [] }
    if let text = (view as? UILabel)?.text { return [text] }
    return view.subviews.flatMap { visibleLabels($0) }
  }

  @MainActor static func miniCard(_ view: UIView) -> UIView? {
    guard !view.isHidden else { return nil }
    if view.accessibilityIdentifier == "customer_rtc.compactMini" { return view }
    for child in view.subviews {
      if let card = miniCard(child) { return card }
    }
    return nil
  }

  @MainActor static func main() {
    let overlay = HostCallOverlay(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    var state: [String: Any] = [
      "sessionId": "waiting", "mode": "full", "phase": "waiting", "awaitingAnswer": true
    ]
    for label in [nil, "排队中，前面还有 2 人"] as [String?] {
      state["queueLabel"] = label
      for active in [false, true, false] {
        state["waitingMicrophoneActive"] = active
        overlay.display(state)
        let labels = visibleLabels(overlay)
        precondition(labels.contains(label ?? "等待坐席接听，请稍等…"))
        precondition(!labels.contains { $0.contains("麦克风") })
      }
    }
    state["mode"] = "mini"
    for active in [false, true, false] {
      state["waitingAudio"] = active
      state["waitingMicrophoneActive"] = active
      overlay.display(state)
      guard let card = miniCard(overlay) else { fatalError("Missing waiting card") }
      precondition(visibleLabels(card) == ["等待接听"])
      precondition(card.accessibilityLabel == "等待接听，恢复全屏")
    }
    state["awaitingAnswer"] = false
    state["answeredMiniCard"] = true
    state["phase"] = "connected"
    overlay.display(state)
    precondition(miniCard(overlay)?.accessibilityLabel == "通话中，恢复全屏")
    print("PASS: full queue, waiting mini caption and VoiceOver, connected mini state")
  }
}
