import Foundation
import WalrusCore

func launchActivationTests(_ t: T) {
  func activates(_ env: [String: String] = [:], bundled: Bool = false, tty: Bool = true) -> Bool {
    LaunchActivation.shouldActivate(env: env, bundled: bundled, stdinIsTTY: tty, stdoutIsTTY: tty)
  }
  // A person running `swift run Walrus` in a terminal still gets the app in front.
  t.eq(activates(), true)
  // Agent tool calls have no terminal; Walrus-spawned agents carry the marker even in a PTY.
  t.eq(activates(tty: false), false)
  t.eq(activates([LaunchActivation.agentMarker: "1"]), false)
  // Bundles leave activation to LaunchServices, so `open -g` holds.
  t.eq(activates(bundled: true), false)
  // Explicit override wins both ways; an empty value means unset.
  t.eq(activates([LaunchActivation.backgroundOverride: "1"]), false)
  t.eq(activates([LaunchActivation.backgroundOverride: "0", LaunchActivation.agentMarker: "1"], tty: false), true)
  t.eq(activates([LaunchActivation.backgroundOverride: ""]), true)
  t.eq(activates([LaunchActivation.agentMarker: ""]), true)
}
