import Foundation

@main enum HeadsetHandoffTests {
  static func main() {
    for unavailable in [nil, "bluetooth", "wired", "other"] {
      precondition(!HeadsetHandoff.isBuiltIn(unavailable), "never override an empty or non-local output")
    }
    var route = HeadsetHandoff()
    route.observe("earpiece")
    precondition(route.canOverride(nil, speaker: false), "manual receiver may release a transient override")
    precondition(!route.canOverride(nil, speaker: true), "do not force speaker without a confirmed output")
    precondition(route.canSwitch("earpiece"))
    precondition(!route.takeSpeaker("earpiece", allowed: true), "never force a manual receiver")
    precondition(!route.canSwitch("bluetooth"), "a queued tap must re-read the current port")
    for headset in ["bluetooth", "wired"] {
      route.observe(headset)
      precondition(!route.canSwitch(nil), "an empty route is not proof of removal")
      precondition(!route.canSwitch(headset))
      precondition(!route.canOverride(headset, speaker: true))
      precondition(!route.canOverride(headset, speaker: false))
      route.observe(nil, removed: true)
      precondition(!route.takeSpeaker(nil, allowed: true))
      route.observe("earpiece")
      precondition(!route.takeSpeaker("earpiece", allowed: false), "background and calls must defer")
      precondition(route.takeSpeaker("earpiece", allowed: true))
      route.observe("earpiece")
      precondition(!route.takeSpeaker("earpiece", allowed: true), "do not repeat")
    }
    route.observe("bluetooth")
    route.observe(nil, removed: true)
    precondition(route.takeSpeaker("earpiece", allowed: true), "recheck can see a late local port")
    route.observe("earpiece")
    precondition(!route.pending)
    route.observe("bluetooth")
    route.observe("earpiece", removed: true)
    precondition(!route.takeSpeaker("wired", allowed: true), "recheck immediately before switching")
    route.observe("wired")
    precondition(!route.pending, "accessory to accessory must not force speaker")
    route.observe("speaker", removed: true)
    route.cancel()
    precondition(!route.takeSpeaker("earpiece", allowed: true), "an explicit receiver supersedes unplug")
    route.observe("bluetooth")
    route.observe("other", removed: true)
    precondition(!route.takeSpeaker("other", allowed: true))
    route.observe("speaker", removed: true)
    precondition(route.takeSpeaker("speaker", allowed: true), "remember default even if OS already switched")
    print("HeadsetHandoff: external routes, removal, rapid replug, busy audio and manual selection passed")
  }
}
