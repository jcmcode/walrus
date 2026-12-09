import Foundation

/// Whether a freshly launched Walrus should take focus. Agents build and launch Walrus to check
/// their work while the user is busy in another app or Space. A launch that comes to the front
/// pulls the user away (and switches Spaces), so anything an agent starts stays in the background
/// by default, with no instructions needed.
public enum LaunchActivation {
  /// Set by Walrus on every agent process it spawns (ACP adapters and Terminal UI agents), so
  /// the agent's tool commands inherit it. Agents running a TUI in a pseudo-terminal (Codex can)
  /// still look like an interactive shell, so this is the signal that covers them.
  public static let agentMarker = "WALRUS_AGENT"
  /// Explicit override: `1` keeps a launch in the background, `0` brings it forward.
  public static let backgroundOverride = "WALRUS_BACKGROUND"

  /// True if a bare binary (`swift run Walrus`) should activate itself. Bundled builds never
  /// need to: LaunchServices activates them, and forcing it would defeat `open -g`.
  ///
  /// Without an override, a launch from an agent (the marker) or from a command with no
  /// terminal (agent tool calls, scripts) stays in the background. A person typing
  /// `swift run Walrus` in a terminal gets the app in front as before.
  public static func shouldActivate(
    env: [String: String], bundled: Bool, stdinIsTTY: Bool, stdoutIsTTY: Bool
  ) -> Bool {
    if bundled { return false }
    switch env[backgroundOverride] {
    case "0": return true
    case let v? where !v.isEmpty: return false
    default: break
    }
    if let v = env[agentMarker], !v.isEmpty { return false }
    return stdinIsTTY || stdoutIsTTY
  }
}
