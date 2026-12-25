import AppKit
import Observation
import SwiftUI
import WalrusCore

/// Thread-safe observable palette holder so both SwiftUI views and background highlighters can read `Theme.*`.
final class PaletteStore: Observable, @unchecked Sendable {
  static let shared = PaletteStore()
  private let registrar = ObservationRegistrar()
  private let lock = NSLock()
  private var stored: ThemePalette = .walrus

  var palette: ThemePalette {
    get {
      registrar.access(self, keyPath: \.palette)
      return lock.withLock { stored }
    }
    set {
      registrar.withMutation(of: self, keyPath: \.palette) { lock.withLock { stored = newValue } }
    }
  }
}

/// Main-actor theme overrides driven by `WalrusConfig`.
@MainActor
@Observable
final class ThemeState {
  static let shared = ThemeState()
  /// Backed by `PaletteStore` so background threads can read tokens.
  var palette: ThemePalette {
    get { PaletteStore.shared.palette }
    set { PaletteStore.shared.palette = newValue }
  }
  /// The theme id the user picked (`config.appearance`), which may be "system".
  var selectedID: String = ThemePalette.walrus.id
  var accent: Color = Color(hex: 0x7C9CFF)
  var monoFamily: String?
  var resolvedMonoFontName: String?
  var ghosttyDetectedFont: String?
  var finishOverride: ComponentFinish?
  var compact: Bool = false
  @ObservationIgnored private var systemObserver: NSObjectProtocol?

  func apply(_ config: WalrusConfig) {
    finishOverride = ComponentFinish(rawValue: config.componentFinish)
    selectedID = config.appearance
    palette = ThemePalette.resolve(config.appearance).applying(config.currentSurface)
    accent = palette.readableAccent(Color(hexString: config.accentHex) ?? palette.defaultAccent)
    if ghosttyDetectedFont == nil {
      ghosttyDetectedFont = GhosttyUserConfig.fontFamily()
    }
    let requested = config.monoFont.isEmpty ? ghosttyDetectedFont : config.monoFont
    monoFamily = requested
    resolvedMonoFontName = requested.flatMap(Self.resolvePostScriptName)
    compact = config.compact
    NSApp.appearance = NSAppearance(named: palette.isLight ? .aqua : .darkAqua)
    observeSystemAppearance()
    TerminalCache.shared.refresh(config)
  }

  /// Re-resolves the "system" theme when macOS light/dark mode flips.
  private func observeSystemAppearance() {
    guard systemObserver == nil else { return }
    systemObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil,
      queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        let s = ThemeState.shared
        guard s.selectedID == ThemePalette.systemID else { return }
        s.apply(AppModel.shared.config)
      }
    }
  }

  /// Accepts either a PostScript name or a family name (e.g. from Ghostty config).
  static func resolvePostScriptName(_ name: String) -> String? {
    if let direct = NSFont(name: name, size: 12) { return direct.fontName }
    if let family = NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: 12) {
      return family.fontName
    }
    return nil
  }
}

/// Design tokens for all views. Use these instead of system colors/materials so the app re-themes in one place.
enum Theme {
  static var palette: ThemePalette { PaletteStore.shared.palette }
  @MainActor static var finish: ComponentFinish { ThemeState.shared.finishOverride ?? palette.finish }
  static var isLight: Bool { palette.isLight }
  static var isGlass: Bool { palette.isGlass }

  // MARK: Surfaces (darkest → lightest in dark themes)
  static var bg: Color { palette.bg }  // window / transcript background
  static var sidebar: Color { palette.sidebar }  // sidebar, side panels, bars, rail
  static var chrome: Color { palette.sidebar }  // alias: window chrome bars
  static var panel: Color { palette.panel }  // cards, composer, popovers
  static var raised: Color { palette.raised }  // hover, inputs, code blocks
  static var selected: Color { palette.selected }  // selected row
  static var border: Color { palette.border }  // hairlines
  static var borderStrong: Color { palette.borderStrong }

  // MARK: Text
  static var text: Color { palette.text }
  static var textDim: Color { palette.textDim }
  static var textMuted: Color { palette.textMuted }
  static var textFaint: Color { palette.textFaint }

  // MARK: Semantic
  static var green: Color { palette.green }
  static var red: Color { palette.red }
  static var amber: Color { palette.amber }
  static var blue: Color { palette.blue }
  static var purple: Color { palette.purple }
  static var cyan: Color { palette.cyan }
  static var diffAddBg: Color { palette.green.opacity(palette.isLight ? 0.16 : 0.11) }
  static var diffDelBg: Color { palette.red.opacity(palette.isLight ? 0.14 : 0.11) }
  static var diffHunkBg: Color { palette.blue.opacity(palette.isLight ? 0.10 : 0.09) }

  @MainActor static var accent: Color { ThemeState.shared.accent }

  static let accentPresets: [(name: String, hex: String)] = [
    ("Periwinkle", "#7C9CFF"),
    ("Teal", "#5EC4B6"),
    ("Amber", "#E58A5C"),
    ("Violet", "#A78BFA"),
    ("Emerald", "#4ADE80"),
    ("Rose", "#F472B6"),
  ]

  // MARK: Projects
  static func projectColor(_ key: String) -> Color {
    let light = isLight  // deeper tones so thin rules and dots hold up on pale surfaces
    switch key {
    case "blue": return Color(hex: light ? 0x2563EB : 0x60A5FA)
    case "green": return Color(hex: light ? 0x16A34A : 0x4ADE80)
    case "amber": return Color(hex: light ? 0xD97706 : 0xFBBF24)
    case "purple": return Color(hex: light ? 0x7C3AED : 0xA78BFA)
    case "pink": return Color(hex: light ? 0xDB2777 : 0xF472B6)
    case "teal": return Color(hex: light ? 0x0D9488 : 0x2DD4BF)
    case "orange": return Color(hex: light ? 0xEA580C : 0xFB923C)
    case "red": return Color(hex: light ? 0xDC2626 : 0xF87171)
    default: return textDim
    }
  }

  static func projectColor(_ project: Project) -> Color { projectColor(ProjectColors.key(for: project)) }

  // MARK: Agents
  static func agentColor(_ id: String) -> Color {
    let light = isLight
    switch id {
    case "claude": return Color(hex: light ? 0xC2410C : 0xE58A5C)
    case "codex": return Color(hex: light ? 0x0E8A7E : 0x5EC4B6)
    case "agy": return Color(hex: light ? 0x7C3AED : 0xA78BFA)
    case "grok": return Color(hex: light ? 0x1F2937 : 0xD4D4D8)
    case "cursor": return Color(hex: light ? 0x2563EB : 0x93C5FD)
    default: return textDim
    }
  }

  // MARK: Type
  /// Snaps up to whole points (>= 10pt) because half-point steps read as uneven rather than hierarchical.
  static func ui(_ size: CGFloat = 13, _ weight: Font.Weight = .regular) -> Font {
    .system(size: max(10, size.rounded(.up)), weight: weight, design: palette.uiDesign)
  }

  @MainActor static func mono(_ size: CGFloat = 11.5, _ weight: Font.Weight = .regular) -> Font {
    if let name = ThemeState.shared.resolvedMonoFontName {
      return .custom(name, size: size).weight(weight)
    }
    return .system(size: size, weight: weight, design: .monospaced)
  }

  @MainActor static var compact: Bool { ThemeState.shared.compact }

  // MARK: Metrics
  static var radiusSmall: CGFloat { 5 * palette.radiusScale }  // chips, icon buttons
  static var radius: CGFloat { 7 * palette.radiusScale }  // rows, inputs, buttons
  static var radiusLarge: CGFloat { 10 * palette.radiusScale }  // cards, popovers
  static let hairline: CGFloat = 1

  // MARK: Chrome
  static let topBarHeight: CGFloat = 40
  static let statusBarHeight: CGFloat = 26
  /// Wide enough for a label under each of the rail's icons.
  static let railWidth: CGFloat = 60
  /// Room reserved for the traffic lights at the top bar's leading edge.
  static let trafficLightsWidth: CGFloat = 76
  static let sidebarWidthRange: ClosedRange<CGFloat> = 200...380
  static let sidebarDefaultWidth: CGFloat = 256

  // MARK: Motion
  /// Chrome motion should stay snappy, never springy.
  static let snappy = Animation.easeOut(duration: 0.12)
  static let quick = Animation.easeOut(duration: 0.08)

  @MainActor static func apply(_ config: WalrusConfig) {
    ThemeState.shared.apply(config)
  }
}

extension Color {
  init(hex: UInt32, alpha: Double = 1) {
    self.init(
      .sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255, opacity: alpha)
  }

  init?(hexString: String) {
    var s = hexString.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
    self.init(hex: v)
  }
}

extension Theme {
  /// Scaled corner radius for values outside `radiusSmall/radius/radiusLarge`.
  static func corner(_ base: CGFloat) -> CGFloat { base * palette.radiusScale }

  /// Drop-shadow color; attenuated on light themes so shadows don't look smudged.
  static func shadow(_ darkOpacity: Double) -> Color {
    .black.opacity(isLight ? darkOpacity * 0.35 : darkOpacity)
  }

  @MainActor static var onAccent: Color { accent.contrastingInk }
}

struct KeyHint: View {
  let keys: String
  init(_ keys: String) { self.keys = keys }
  var body: some View {
    Text(keys)
      .font(Theme.mono(10))
      .foregroundStyle(Theme.textMuted)
      .padding(.horizontal, 4).padding(.vertical, 1)
      .outlined(Theme.raised, radius: Theme.corner(3))
  }
}

struct SectionLabel: View {
  let title: String
  init(_ title: String) { self.title = title }
  var body: some View {
    Text(title).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.textMuted).lineLimit(1)
  }
}

struct Hairline: View {
  var vertical = false
  var body: some View {
    Rectangle()
      .fill(Theme.border)
      .frame(width: vertical ? Theme.hairline : nil, height: vertical ? nil : Theme.hairline)
  }
}
