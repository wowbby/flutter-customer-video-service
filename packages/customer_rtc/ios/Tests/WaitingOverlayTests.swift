import UIKit

// Build with HostCallOverlay.swift and the Flutter simulator framework.
@main enum WaitingOverlayTests {
  @MainActor static func visibleTextViews(_ view: UIView) -> [UILabel] {
    guard !view.isHidden else { return [] }
    if let label = view as? UILabel { return [label] }
    return view.subviews.flatMap { visibleTextViews($0) }
  }

  @MainActor static func visibleLabels(_ view: UIView) -> [String] {
    visibleTextViews(view).compactMap { $0.text }
  }

  @MainActor static func miniCard(_ view: UIView) -> UIView? {
    guard !view.isHidden else { return nil }
    if view.accessibilityIdentifier == "customer_rtc.compactMini" { return view }
    for child in view.subviews {
      if let card = miniCard(child) { return card }
    }
    return nil
  }

  @MainActor static func connectedLayout() {
    typealias Geometry = HostCallOverlay.VideoGeometry
    let portrait = CGSize(width: 720, height: 1280)
    let landscape = CGSize(width: 1280, height: 720)
    precondition(Geometry.displaySize(landscape, rotation: 90) == portrait)
    precondition(Geometry.displaySize(landscape, rotation: 270) == portrait)
    precondition(Geometry.displaySize(landscape, rotation: 180) == landscape)
    precondition(Geometry.displaySize(.zero, rotation: 0) == nil)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
    let overlay = HostCallOverlay(frame: window.bounds)
    window.addSubview(overlay)
    var events = [String]()
    overlay.onAction = { _, action in events.append(action) }
    var state: [String: Any] = [
      "sessionId": "test", "phase": "connected", "mode": "full", "connectedDurationMs": 8000,
      "canControl": true, "canSwapVideo": true, "quality": "hd", "cameraEnabled": true,
      "primaryVideo": "remote", "remoteVideo": true
    ]
    func show() { overlay.display(state); overlay.layoutIfNeeded() }
    func view(_ id: String) -> UIView {
      func find(_ v: UIView) -> UIView? {
        if v.accessibilityIdentifier == "customer_rtc." + id { return v }
        for child in v.subviews {
          if let found = find(child) { return found }
        }
        return nil
      }
      guard let target = find(overlay) else { fatalError("Missing " + id) }
      return target
    }
    func button(_ id: String) -> UIButton { view(id) as! UIButton }
    func checkHeader() {
      let time = view("time")
      precondition(time.center.x == time.superview!.bounds.midX)
      precondition(time.center.y == view("mode").center.y && time.center.y == view("quality").center.y)
      precondition(!time.isHidden && visibleLabels(overlay).filter { $0 == "00:08" }.count == 1)
      precondition(visibleLabels(view("swapVideo")).isEmpty)
    }
    func checkScale(_ canvas: UIView) {
      let content = canvas.superview!
      precondition(canvas.transform.isIdentity && canvas.bounds == content.bounds)
      let t = content.transform
      precondition(abs(hypot(t.a, t.b) - hypot(t.c, t.d)) < 0.001)
      precondition(content.frame.insetBy(dx: -0.01, dy: -0.01).contains(content.superview!.bounds))
    }

    // In portrait grip both video layers stay upright when only the controls turn.
    func checkDirection(_ canvas: UIView, rotated: Bool) {
      let origin = canvas.convert(CGPoint.zero, to: overlay)
      let down = canvas.convert(CGPoint(x: 0, y: 10), to: overlay)
      let dx = down.x - origin.x, dy = down.y - origin.y
      if rotated {
        precondition(dx < 0 && abs(dy) < 0.001)
      } else {
        precondition(abs(dx) < 0.001 && dy > 0)
      }
    }

    overlay.videoGeometry = Geometry(local: portrait, remote: landscape)
    show()
    checkHeader()
    let local = overlay.localVideo, remote = overlay.remoteVideo
    let localSize = local.bounds.size, remoteSize = remote.bounds.size
    for role in ["local", "remote", "local"] {
      state["primaryVideo"] = role
      show()
      precondition(local === overlay.localVideo && local.bounds.size == localSize)
      precondition(remote === overlay.remoteVideo && remote.bounds.size == remoteSize)
      checkScale(local)
      checkScale(remote)
    }
    state["rotated"] = true
    for role in ["local", "remote"] {
      state["primaryVideo"] = role
      show()
      checkHeader()
      checkDirection(local, rotated: false)
      checkDirection(remote, rotated: false)
      checkDirection(view("time"), rotated: true)
      checkScale(local)
      checkScale(remote)
    }
    // The right-hand grip must flip controls without flipping the camera.
    func hold(x: Double, y: Double) {
      for _ in 0..<2 { overlay.updateAcceleration(x: x, y: y, z: 0) }
      show()
    }
    func checkRight(_ v: UIView) {
      let origin = v.convert(CGPoint.zero, to: overlay)
      let down = v.convert(CGPoint(x: 0, y: 10), to: overlay)
      precondition(down.x > origin.x && abs(down.y - origin.y) < 0.001)
    }
    hold(x: 1, y: 0)
    checkHeader()
    checkDirection(local, rotated: false)
    for v in [remote, view("time"), view("quality"), view("mode"), view("hangup")] {
      checkRight(v)
      if v !== remote {
        let frame = v.convert(v.bounds, to: overlay)
        precondition(overlay.safeAreaLayoutGuide.layoutFrame.insetBy(dx: -0.01, dy: -0.01).contains(frame))
      }
    }
    hold(x: 0, y: -1)
    checkRight(view("time"))
    checkDirection(remote, rotated: false)
    hold(x: -1, y: 0)
    checkDirection(remote, rotated: true)
    checkDirection(view("time"), rotated: true)
    hold(x: 0, y: -1)
    state["remoteVideo"] = false
    for role in ["local", "remote"] {
      state["primaryVideo"] = role
      show()
      let avatar = view(role == "local" ? "insetAvatar" : "primaryAvatar")
      precondition(!avatar.isHidden && !avatar.superview!.isHidden)
      checkDirection(avatar, rotated: false)
      let scale = avatar.bounds.width / 259
      let optical = avatar.convert(CGPoint(x: avatar.bounds.midX, y: avatar.bounds.midY - 15.5 * scale),
                                   to: avatar.superview)
      precondition(abs(optical.x - avatar.superview!.bounds.midX) < 0.01)
      precondition(abs(optical.y - avatar.superview!.bounds.midY) < 0.01)
    }
    // Portrait controls and the local avatar stay put even as the remote
    // video or service portrait rotates independently within either slot.
    state["rotated"] = false
    state["cameraEnabled"] = false
    hold(x: 1, y: 0)
    for role in ["local", "remote"] {
      state["primaryVideo"] = role
      show()
      checkRight(view(role == "local" ? "insetAvatar" : "primaryAvatar"))
      checkRight(remote)
      for v in [local, view("time"), view("localAvatar"), view("swapVideo")] {
        checkDirection(v, rotated: false)
      }
    }
    state["rotated"] = true
    state["cameraEnabled"] = true
    state["remoteVideo"] = true
    show()
    checkRight(view("time"))
    hold(x: 0, y: -1)
    for size in [landscape, CGSize(width: 720, height: 720), nil] as [CGSize?] {
      overlay.videoGeometry.local = size
      overlay.videoGeometry.remote = size
      for role in ["local", "remote"] {
        state["primaryVideo"] = role
        show()
        checkDirection(local, rotated: false)
        checkDirection(remote, rotated: false)
        if size == nil {
          // First-frame fallback must not crop twice when the panel turns.
          precondition(local.bounds.size == overlay.bounds.size)
          precondition(remote.bounds.size == overlay.bounds.size)
        }
        checkScale(local)
        checkScale(remote)
      }
    }
    overlay.frame = CGRect(x: 0, y: 0, width: 375, height: 375)
    overlay.videoGeometry.local = landscape
    overlay.layoutIfNeeded()
    checkDirection(local, rotated: false)
    overlay.frame = window.bounds
    state["rotated"] = false
    overlay.videoGeometry.local = portrait
    show()
    for canvas in [local, remote, view("time")] { checkDirection(canvas, rotated: false) }
    precondition(local === overlay.localVideo && remote === overlay.remoteVideo)
    state["cameraEnabled"] = false
    state["primaryVideo"] = "remote"
    show()
    let avatar = view("localAvatar")
    precondition(avatar.center.y == avatar.superview!.bounds.midY)
    let flip = button("switchCamera")
    precondition(flip.isEnabled && flip.alpha < 1)
    flip.sendActions(for: .touchUpInside)
    flip.sendActions(for: .touchUpInside)
    precondition(events.isEmpty && visibleLabels(overlay).filter { $0 == "摄像头已关闭，无法翻转" }.count == 1)
    state["cameraEnabled"] = true
    show()
    precondition(view("cameraToast").isHidden)
    flip.sendActions(for: .touchUpInside)
    precondition(events == ["switchCamera"])
    button("quality").sendActions(for: .touchUpInside)
    let divider = view("qualityDivider")
    precondition(divider.frame == CGRect(x: 20, y: 52.5, width: 80, height: 0.5))
    precondition(!divider.isUserInteractionEnabled && view("setQualityHd").frame.minY == divider.frame.maxY)
    button("setQualitySd").sendActions(for: .touchUpInside)
    precondition(events == ["switchCamera", "setQualitySd"])

    // The displayed choice can change twice before the system reports a new route.
    let speaker = button("toggleSpeaker")
    func checkSpeaker(_ route: String, _ enabled: Bool, _ label: String, tappable: Bool = true) {
      state["audioRoute"] = route
      state["speaker"] = enabled
      show()
      precondition(!speaker.isHidden && speaker.isEnabled == tappable && button("toggleMuted").isEnabled)
      precondition(speaker.accessibilityLabel == label && visibleLabels(speaker) == [label])
    }
    checkSpeaker("earpiece", false, "扬声器已关")
    speaker.sendActions(for: .touchUpInside)
    checkSpeaker("earpiece", true, "扬声器已开")
    speaker.sendActions(for: .touchUpInside)
    checkSpeaker("speaker", false, "扬声器已关")
    precondition(events == ["switchCamera", "setQualitySd", "toggleSpeaker", "toggleSpeaker"])
    let beforeHeadset = events
    checkSpeaker("bluetooth", true, "蓝牙设备", tappable: false)
    speaker.sendActions(for: .touchUpInside)
    checkSpeaker("wired", false, "有线耳机", tappable: false)
    speaker.sendActions(for: .touchUpInside)
    precondition(events == beforeHeadset, "a headset must block even queued speaker taps")
    checkSpeaker("speaker", true, "扬声器已开")
    speaker.sendActions(for: .touchUpInside)
    precondition(events == beforeHeadset + ["toggleSpeaker"])
    state["canControl"] = false
    show()
    precondition(!speaker.isEnabled)
    state["canControl"] = true
    print("PASS: direct speaker toggles, repeated taps, external routes, and disabled controls")

    hold(x: 1, y: 0)
    state["answeredMiniCard"] = true
    state["mode"] = "mini"
    show()
    precondition(visibleLabels(view("compactMini")) == ["00:08"])
    precondition(view("time").isHidden && view("compactMini").clipsToBounds)
    checkDirection(remote, rotated: false)
    state["mode"] = "full"
    show()
    checkRight(remote)
    state["sessionId"] = "new"
    show()
    checkDirection(remote, rotated: false)
    checkHeader()
    print("PASS: video viewport, orientation, header, controls, divider, and single duration")
  }

  static func checkGravity() {
    var orientation = CallDisplayOrientation()
    precondition(orientation.relativeTurns(interface: .portrait, panelTurns: 1) == -1)
    orientation.selectLandscape(true)
    precondition(orientation.panelTurns == 1)
    for (x, y, turn) in [(-1.0, 0.0, 1), (1.0, 0.0, -1), (0.0, 1.0, 2), (0.0, -1.0, 0)] {
      precondition(!orientation.sample(x: x, y: y, z: 0))
      precondition(orientation.sample(x: x, y: y, z: 0))
      precondition(!orientation.sample(x: 0, y: 0, z: -1))
      precondition(!orientation.sample(x: 0.707, y: 0.707, z: 0))
      precondition(!orientation.sample(x: 1.6, y: 0, z: 0))
      precondition(orientation.panelTurns == (turn == 1 ? 1 : -1))
      precondition(orientation.relativeTurns(interface: .portrait, panelTurns: 0) == turn)
      precondition(orientation.relativeTurns(interface: .portrait, panelTurns: 1) == turn - 1)
      precondition(orientation.relativeTurns(interface: .landscapeRight, panelTurns: 0) == turn - 1)
    }
    orientation.selectLandscape(false)
    precondition(orientation.panelTurns == 0)
    orientation.selectLandscape(true)
    precondition(orientation.panelTurns == 1)
  }

  @MainActor static func main() {
    checkGravity()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let overlay = HostCallOverlay(frame: window.bounds)
    window.addSubview(overlay)
    var state: [String: Any] = [
      "sessionId": "waiting", "mode": "full", "phase": "waiting", "awaitingAnswer": true
    ]
    for (label, lines) in [(nil, 2), ("排队中，前面还有1人，预计等待约5分钟，请耐心等待…", 2),
                           ("排队中，前面还有 123 人，预计等待约 615 分钟，请耐心等待…", 3)] as [(String?, Int)] {
      state["queueLabel"] = label
      for active in [false, true, false] {
        state["waitingMicrophoneActive"] = active
        overlay.display(state)
        let expected = label ?? "已成功进入视频客服，即将开始视频通话"
        for height in [844, 400] as [CGFloat] {
          overlay.frame.size.height = height
          overlay.layoutIfNeeded()
          let labels = visibleTextViews(overlay)
          guard let message = labels.first(where: { $0.text == expected }) else { fatalError("Missing waiting text") }
          precondition(message.font.pointSize == 15)
          let paragraph = message.attributedText?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
          precondition(paragraph?.minimumLineHeight == 21 && paragraph?.maximumLineHeight == 21)
          let required = message.sizeThatFits(CGSize(width: message.bounds.width, height: .greatestFiniteMagnitude))
          precondition(required.height <= 21 * CGFloat(lines) && required.height > 0)
          if label == nil { precondition(required.height > 21) }
          precondition(message.bounds.height >= required.height)
          precondition(!labels.contains { $0.text?.contains("麦克风") == true })
        }
      }
    }
    overlay.frame = window.bounds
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
    connectedLayout()
  }
}
