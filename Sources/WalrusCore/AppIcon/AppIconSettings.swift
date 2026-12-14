import Foundation

/// The user's app icon: which glyph, and which colors. `palette` names a preset, or is
/// `accent` (follows the theme's accent color) or `custom` (the hex fields below).
public struct AppIconSettings: Codable, Hashable, Sendable {
  public static let accentPalette = "accent"
  public static let customPalette = "custom"

  public var glyph = "classic"
  public var palette = "classic"
  /// Custom colors, `#RRGGBB`. An empty `backgroundEnd` is a flat background.
  public var background = "#121212"
  public var backgroundEnd = ""
  public var ink = "#FFFFFF"
  /// Soft glow around the glyph, 0…1 (custom palette only; presets carry their own).
  public var glow: Double = 0

  public init() {}

  /// The shipped icon: drawn from `AppIcon.icns` rather than rendered.
  public var isDefault: Bool { glyph == "classic" && palette == "classic" }

  // Every field is tolerant: a bad value falls back on its own instead of failing the config.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = AppIconSettings()
    glyph = (try? c.decodeIfPresent(String.self, forKey: .glyph)) ?? d.glyph
    palette = (try? c.decodeIfPresent(String.self, forKey: .palette)) ?? d.palette
    background = (try? c.decodeIfPresent(String.self, forKey: .background)) ?? d.background
    backgroundEnd = (try? c.decodeIfPresent(String.self, forKey: .backgroundEnd)) ?? d.backgroundEnd
    ink = (try? c.decodeIfPresent(String.self, forKey: .ink)) ?? d.ink
    glow = min(1, max(0, (try? c.decodeIfPresent(Double.self, forKey: .glow)) ?? d.glow))
  }
}
