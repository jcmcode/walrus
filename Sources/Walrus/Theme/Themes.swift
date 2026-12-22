import AppKit
import SwiftUI
import WalrusCore

/// One complete app theme. `config.appearance` stores the selected `id`; "system" follows
/// macOS light/dark between Walrus and Daylight. Add a theme by adding a static palette and
/// listing it in `all`.
struct ThemePalette: Equatable, Identifiable, Sendable {
  let id: String
  let name: String
  /// One-line description shown in the theme picker.
  let tagline: String
  var isLight = false
  var material: WindowMaterial = .opaque
  var adjustableSurfaces = false
  var tintHex: String?
  /// Text levels depend on the tint and the material (see `quietedText`), so both are in the key.
  var colorCacheKey: String { "\(id)\(tintHex ?? "")\(material)" }
  var isGlass: Bool { material != .opaque }
  /// Font design for UI text (`Theme.ui`). Mono text always uses the mono font.
  var uiDesign: Font.Design = .default
  /// Multiplier for `Theme.radius*`. 0 gives sharp corners.
  var radiusScale: CGFloat = 1
  /// Neon glow on accents and status dots (see `View.themeGlow`).
  var glow = false
  var artwork: SidebarArtwork.Motif?
  var finish: ComponentFinish = .classic
  var springyIcons = false

  // Surfaces
  var bg: Color
  var sidebar: Color
  var panel: Color
  var raised: Color
  var selected: Color
  var border: Color
  var borderStrong: Color
  // Text
  var text: Color
  var textDim: Color
  var textMuted: Color
  var textFaint: Color
  // Semantic
  var green: Color
  var red: Color
  var amber: Color
  var blue: Color
  var purple: Color
  var cyan: Color
  /// Accent applied when the theme is picked; the user can still change it afterwards.
  var accentHex: String

  var defaultAccent: Color { Color(hexString: accentHex) ?? Color(hex: 0x7C9CFF) }

  static let systemID = "system"

  /// Every selectable theme, in picker order. "system" is offered separately.
  static let all: [ThemePalette] = [
    .walrus, .daylight, .liquidGlass, .frost, .cyber, .phosphor, .paper, .abyss, .blueprint,
    .gumball, .rollerDisco, .seaGlass, .citrusPress, .koiPond, .pitLane, .sundown,
  ]

  static func named(_ id: String) -> ThemePalette? { all.first { $0.id == id } }

  /// Resolve a stored id (including "system" and unknown ids) to a palette.
  static func resolve(_ id: String) -> ThemePalette {
    if id == systemID {
      return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .walrus : .daylight
    }
    return named(id) ?? .walrus
  }

  // MARK: - Themes

  /// The original: near-black, flat, hairlines. id stays "dark" for existing configs.
  static let walrus = ThemePalette(
    id: "dark", name: "Walrus", tagline: "Graphite surfaces and periwinkle accents.",
    adjustableSurfaces: true,
    bg: Color(hex: 0x0E0E10), sidebar: Color(hex: 0x121214), panel: Color(hex: 0x161619),
    raised: Color(hex: 0x1B1B1F), selected: Color(hex: 0x222227), border: Color(hex: 0x323339),
    borderStrong: Color(hex: 0x555761),
    text: Color(hex: 0xE8E8EA), textDim: Color(hex: 0xCDCDD4), textMuted: Color(hex: 0xC0C1C8),
    textFaint: Color(hex: 0xB8BAC2),
    green: Color(hex: 0x4ADE80), red: Color(hex: 0xFAA3A3), amber: Color(hex: 0xFBBF24),
    blue: Color(hex: 0x8BBDFB), purple: Color(hex: 0xC2AFFC), cyan: Color(hex: 0x6ECABD),
    accentHex: "#7C9CFF")

  /// Clean light mode: white canvas, cool greys.
  static let daylight = ThemePalette(
    id: "light", name: "Daylight", tagline: "Crisp light mode for bright rooms.",
    isLight: true, adjustableSurfaces: true,
    bg: Color(hex: 0xFCFCFD), sidebar: Color(hex: 0xF4F4F6), panel: Color(hex: 0xFFFFFF),
    raised: Color(hex: 0xEDEDF0), selected: Color(hex: 0xE4E4E9), border: Color(hex: 0xE3E3E8),
    borderStrong: Color(hex: 0xCFCFD7),
    text: Color(hex: 0x18181B), textDim: Color(hex: 0x3E4148), textMuted: Color(hex: 0x464954),
    textFaint: Color(hex: 0x4B4E58),
    green: Color(hex: 0x0F5B2B), red: Color(hex: 0x9A1B1B), amber: Color(hex: 0x803B06),
    blue: Color(hex: 0x1B47A9), purple: Color(hex: 0x5F2DB6), cyan: Color(hex: 0x085951),
    accentHex: "#4562E8")

  /// Dark Liquid Glass: the desktop blurs through translucent chrome.
  static let liquidGlass = ThemePalette(
    id: "glass", name: "Liquid Glass", tagline: "Silver-edged glass over charcoal.",
    material: .glass, adjustableSurfaces: true, radiusScale: 1.35,
    bg: Color(hex: 0x121419), sidebar: Color(hex: 0x1A1D24),
    panel: Color(hex: 0x22262D), raised: Color(hex: 0x2A3039),
    selected: Color(hex: 0x323A47), border: Color(hex: 0x414853),
    borderStrong: Color(hex: 0x626D7B),
    text: Color(hex: 0xF4F4F7), textDim: Color(hex: 0xD4D7DF), textMuted: Color(hex: 0xC5CBD5),
    textFaint: Color(hex: 0xBDC3CD),
    green: Color(hex: 0x5BE38E), red: Color(hex: 0xFFAEAE), amber: Color(hex: 0xFFC94A),
    blue: Color(hex: 0x97C6FF), purple: Color(hex: 0xCBB8FF), cyan: Color(hex: 0x6ED8CA),
    accentHex: "#8AB4FF")

  /// Light Liquid Glass: frosted, airy.
  static let frost = ThemePalette(
    id: "frost", name: "Frost", tagline: "Soft daylight through frosted glass.",
    isLight: true, material: .foggy, adjustableSurfaces: true, radiusScale: 1.35,
    bg: Color(hex: 0xF6F8FB), sidebar: Color(hex: 0xECEFF4),
    panel: Color(hex: 0xFFFFFF), raised: Color(hex: 0xE6EAF0),
    selected: Color(hex: 0xDCE3EB), border: Color(hex: 0xC2CAD4),
    borderStrong: Color(hex: 0x8692A2),
    text: Color(hex: 0x16161A), textDim: Color(hex: 0x3E3E46), textMuted: Color(hex: 0x424751),
    textFaint: Color(hex: 0x474C54),
    green: Color(hex: 0x0E5729), red: Color(hex: 0x911E15), amber: Color(hex: 0x7A3806),
    blue: Color(hex: 0x15479F), purple: Color(hex: 0x5C2BAF), cyan: Color(hex: 0x09564E),
    accentHex: "#265BBB")

  /// Neon on void: magenta accent, electric cyan, sharp corners, mono UI, glow.
  static let cyber = ThemePalette(
    id: "cyber", name: "Cyber", tagline: "Neon on void. Sharp edges, mono everything.",
    uiDesign: .monospaced, radiusScale: 0, glow: true,
    bg: Color(hex: 0x07060D), sidebar: Color(hex: 0x0B0A15), panel: Color(hex: 0x100E1D),
    raised: Color(hex: 0x181430), selected: Color(hex: 0x241C44), border: Color(hex: 0x2B2350),
    borderStrong: Color(hex: 0x45367A),
    text: Color(hex: 0xE8F9FF), textDim: Color(hex: 0x9FB6DD), textMuted: Color(hex: 0x7479AD),
    textFaint: Color(hex: 0x4B4677),
    green: Color(hex: 0x39FF88), red: Color(hex: 0xFF3864), amber: Color(hex: 0xFFD300),
    blue: Color(hex: 0x00E5FF), purple: Color(hex: 0xC77DFF), cyan: Color(hex: 0x00FFF0),
    accentHex: "#FF2BD6")

  /// Green-phosphor CRT terminal.
  static let phosphor = ThemePalette(
    id: "phosphor", name: "Phosphor", tagline: "Green-screen CRT, straight from 1983.",
    uiDesign: .monospaced, radiusScale: 0.5, glow: true,
    bg: Color(hex: 0x040904), sidebar: Color(hex: 0x060F08), panel: Color(hex: 0x09150C),
    raised: Color(hex: 0x0E1F12), selected: Color(hex: 0x133019), border: Color(hex: 0x15381E),
    borderStrong: Color(hex: 0x1F5A2E),
    text: Color(hex: 0xB6FFC6), textDim: Color(hex: 0x72DD8F), textMuted: Color(hex: 0x419A5B),
    textFaint: Color(hex: 0x2A693C),
    green: Color(hex: 0x5CFF7A), red: Color(hex: 0xFF7A5C), amber: Color(hex: 0xE6FF66),
    blue: Color(hex: 0x7FF0E8), purple: Color(hex: 0xB9F5A0), cyan: Color(hex: 0x5FFFD7),
    accentHex: "#33FF66")

  /// Warm sepia light theme, like reading on paper.
  static let paper = ThemePalette(
    id: "paper", name: "Paper", tagline: "Warm sepia, easy on the eyes.",
    isLight: true,
    bg: Color(hex: 0xF7F1E3), sidebar: Color(hex: 0xEFE7D4), panel: Color(hex: 0xFBF7EC),
    raised: Color(hex: 0xE9DFC8), selected: Color(hex: 0xE0D3B6), border: Color(hex: 0xDCCFB2),
    borderStrong: Color(hex: 0xC6B692),
    text: Color(hex: 0x2B2418), textDim: Color(hex: 0x5A4F3D), textMuted: Color(hex: 0x7A6C54),
    textFaint: Color(hex: 0xAC9C7E),
    green: Color(hex: 0x44700B), red: Color(hex: 0xB42318), amber: Color(hex: 0x965405),
    blue: Color(hex: 0x1D5FA8), purple: Color(hex: 0x6E3FA3), cyan: Color(hex: 0x0F766E),
    accentHex: "#B04A24")

  /// Deep-ocean blues.
  static let abyss = ThemePalette(
    id: "abyss", name: "Abyss", tagline: "Deep-sea blues, calm and cool.",
    adjustableSurfaces: true,
    bg: Color(hex: 0x061018), sidebar: Color(hex: 0x081521), panel: Color(hex: 0x0B1B2A),
    raised: Color(hex: 0x102436), selected: Color(hex: 0x163049), border: Color(hex: 0x263D4E),
    borderStrong: Color(hex: 0x4E6A80),
    text: Color(hex: 0xDDEBF7), textDim: Color(hex: 0xC3D6E5), textMuted: Color(hex: 0xAEC5D5),
    textFaint: Color(hex: 0xA9BDCF),
    green: Color(hex: 0x4FD1A5), red: Color(hex: 0xFFA1A8), amber: Color(hex: 0xF5B95F),
    blue: Color(hex: 0x7DC1FF), purple: Color(hex: 0xBCB1FF), cyan: Color(hex: 0x4FD8E8),
    accentHex: "#3DC2FF")

  /// Drafting table: white linework on cobalt blueprint stock, a yellow pencil for the accent.
  /// The only mid-tone dark theme: surfaces step lighter like stacked tracing paper, borders
  /// are drawn bolder than usual so the layout reads like a technical drawing.
  static let blueprint = ThemePalette(
    id: "blueprint", name: "Blueprint", tagline: "White linework on cobalt drafting stock.",
    uiDesign: .monospaced, radiusScale: 0.4,
    bg: Color(hex: 0x0F3570), sidebar: Color(hex: 0x0C2C5E), panel: Color(hex: 0x133C7B),
    raised: Color(hex: 0x184687), selected: Color(hex: 0x1F5296), border: Color(hex: 0x2B5C9E),
    borderStrong: Color(hex: 0x4A7BBA),
    text: Color(hex: 0xF4F8FF), textDim: Color(hex: 0xC3D6F3), textMuted: Color(hex: 0x9AB6E0),
    textFaint: Color(hex: 0x6A8DC4),
    green: Color(hex: 0x7EF2B4), red: Color(hex: 0xFF9C8C), amber: Color(hex: 0xFFB866),
    blue: Color(hex: 0xA3D0FF), purple: Color(hex: 0xD0BDFF), cyan: Color(hex: 0x86ECF2),
    accentHex: "#FFD65C")
}

extension View {
  /// Neon glow for accents and status dots in themes with `glow` (Cyber, Phosphor).
  /// No-op elsewhere, so it is safe to apply unconditionally.
  func themeGlow(_ color: Color, radius: CGFloat = 4) -> some View {
    shadow(color: Theme.palette.glow ? color.opacity(0.75) : .clear, radius: Theme.palette.glow ? radius : 0)
  }
}
