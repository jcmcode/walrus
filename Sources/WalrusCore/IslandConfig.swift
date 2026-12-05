import Foundation

/// Which display hosts the Dynamic Island when more than one screen is attached.
public enum IslandDisplayMode: String, Codable, Hashable, Sendable, CaseIterable {
  /// Prefer the built-in display's camera notch when present; otherwise use the primary display.
  case auto
  /// Always stay pinned to macOS's primary display (the one holding the main menu bar).
  case primary
  /// Follow the display holding the pointer (while collapsed and idle).
  case active
}

/// Opt-in so upgrading Walrus never adds a floating window to an existing desktop.
public struct IslandConfig: Codable, Hashable, Sendable {
  public var enabled: Bool
  public var showCompletions: Bool
  public var showPermissionPeek: Bool
  public var showWhenIdle: Bool
  public var display: IslandDisplayMode

  public init(
    enabled: Bool = false,
    showCompletions: Bool = true,
    showPermissionPeek: Bool = true,
    showWhenIdle: Bool = false,
    display: IslandDisplayMode = .auto
  ) {
    self.enabled = enabled
    self.showCompletions = showCompletions
    self.showPermissionPeek = showPermissionPeek
    self.showWhenIdle = showWhenIdle
    self.display = display
  }

  /// A mistyped field keeps its default so the rest of the config still loads.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = IslandConfig()
    enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
    showCompletions = (try? c.decodeIfPresent(Bool.self, forKey: .showCompletions)) ?? d.showCompletions
    showPermissionPeek = (try? c.decodeIfPresent(Bool.self, forKey: .showPermissionPeek)) ?? d.showPermissionPeek
    showWhenIdle = (try? c.decodeIfPresent(Bool.self, forKey: .showWhenIdle)) ?? d.showWhenIdle
    display = (try? c.decodeIfPresent(IslandDisplayMode.self, forKey: .display)) ?? d.display
  }
}
