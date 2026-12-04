import Foundation

/// Opt-in so upgrading Walrus never adds a floating window to an existing desktop.
public struct IslandConfig: Codable, Hashable, Sendable {
  public var enabled: Bool
  public var showCompletions: Bool
  public var showWhenIdle: Bool

  public init(enabled: Bool = false, showCompletions: Bool = true, showWhenIdle: Bool = false) {
    self.enabled = enabled
    self.showCompletions = showCompletions
    self.showWhenIdle = showWhenIdle
  }

  /// A mistyped field keeps its default so the rest of the config still loads.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = IslandConfig()
    enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
    showCompletions = (try? c.decodeIfPresent(Bool.self, forKey: .showCompletions)) ?? d.showCompletions
    showWhenIdle = (try? c.decodeIfPresent(Bool.self, forKey: .showWhenIdle)) ?? d.showWhenIdle
  }
}
