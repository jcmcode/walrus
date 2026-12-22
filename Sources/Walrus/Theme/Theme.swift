import AppKit
import Observation
import SwiftUI
import WalrusCore

/// Thread-safe observable holder for the active palette. Views reading `Theme.*` in `body`
/// register with Observation and re-render on a theme switch; background work (syntax
/// highlighting, markdown) can read it too.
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

/// Observable theme overrides driven by `WalrusConfig` so changing theme, accent, mono font,
/// or density in Settings updates every open view immediately. Views read colors through
/// `Theme.*`, which reads `palette` here, so Observation re-renders them on a theme switch.
@MainActor
@Observable
final class ThemeState {
  static let shared = ThemeState()
  /// The active palette. Stored in `PaletteStore` so tokens can be read off the main actor.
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

  /// "system" follows macOS light/dark; re-resolve when the user flips it.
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

  /// Resolve either a PostScript name or a font family name (like Ghostty's "JetBrains Mono").
  private static func resolvePostScriptName(_ name: String) -> String? {
    if let direct = NSFont(name: name, size: 12) { return direct.fontName }
    if let family = NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: 12) {
      return family.fontName
    }
    return nil
  }
}

/// Design tokens for walrus. The default "Walrus" theme is a dark, dense, dev-tool look
/// (think Zed / Linear / Warp) anchored on the logo's #121212: flat surfaces separated by
/// 1px hairlines, small radii, mono for metadata, a single accent. Other themes swap the
/// `ThemePalette` (see Themes.swift); glass themes render chrome surfaces as Liquid Glass.
/// Every view should take colors, fonts and metrics from here instead of system colors or
/// materials, so the whole app re-themes in one place.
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

  /// User-configurable accent (config.accentHex). Reactive via ThemeState.
  @MainActor static var accent: Color {
    get { ThemeState.shared.accent }
    set { ThemeState.shared.accent = newValue }
  }

  /// Preset accent swatches offered in Appearance settings.
  static let accentPresets: [(name: String, hex: String)] = [
    ("Periwinkle", "#7C9CFF"),
    ("Teal", "#5EC4B6"),
    ("Amber", "#E58A5C"),
    ("Violet", "#A78BFA"),
    ("Emerald", "#4ADE80"),
    ("Rose", "#F472B6"),
  ]

  // MARK: Projects
  /// Per-project accent (`ProjectColors.keys`), used as a thin rule on the switcher and status bar.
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

  static func agentSymbol(_ id: String) -> String {
    switch id {
    case "claude": "sparkle"
    case "codex": "chevron.left.forwardslash.chevron.right"
    case "agy": "arrow.up.forward.circle"
    case "grok": "bolt.circle"
    case "cursor": "cursorarrow.rays"
    default: "bubble.left"
    }
  }

  // MARK: Type
  /// UI text: SF at small dev-tool sizes.
  /// Themes may swap the design (Cyber and Phosphor use a monospaced UI).
  ///
  /// Sizes snap up to whole points: half-point steps (10.5 beside 11 beside 11.5) read as
  /// uneven rather than as a hierarchy.
  static func ui(_ size: CGFloat = 13, _ weight: Font.Weight = .regular) -> Font {
    .system(size: max(10, size.rounded(.up)), weight: weight, design: palette.uiDesign)
  }

  /// Monospace for metadata, paths, branches, counts, code, keyboard hints.
  @MainActor static func mono(_ size: CGFloat = 11.5, _ weight: Font.Weight = .regular) -> Font {
    if let name = ThemeState.shared.resolvedMonoFontName {
      return .custom(name, size: size).weight(weight)
    }
    return .system(size: size, weight: weight, design: .monospaced)
  }

  @MainActor static var monoFamily: String? {
    get { ThemeState.shared.monoFamily }
    set { ThemeState.shared.monoFamily = newValue }
  }

  @MainActor static var compact: Bool { ThemeState.shared.compact }

  // MARK: Metrics
  // Corner radii scale per theme (Cyber is sharp-cornered, glass themes are rounder).
  static var radiusSmall: CGFloat { 5 * palette.radiusScale }  // chips, icon buttons
  static var radius: CGFloat { 7 * palette.radiusScale }  // rows, inputs, buttons
  static var radiusLarge: CGFloat { 10 * palette.radiusScale }  // cards, popovers
  @MainActor static var rowHeight: CGFloat { ThemeState.shared.compact ? 22 : 26 }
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
  /// Short ease-out for panel/selection changes. Keep chrome motion snappy; never springy.
  static let snappy = Animation.easeOut(duration: 0.12)
  static let quick = Animation.easeOut(duration: 0.08)

  /// Apply config: accent, mono font (falls back to the Ghostty font-family), appearance.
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
  /// A corner radius of `base` points in the default theme, scaled by the active theme
  /// (0 in Cyber for sharp corners, larger in glass themes). Use for radii that don't map
  /// onto `radiusSmall/radius/radiusLarge`.
  static func corner(_ base: CGFloat) -> CGFloat { base * palette.radiusScale }

  /// Drop-shadow color. `darkOpacity` is the tuned value for dark themes; light themes get a
  /// much softer shadow so floating elements don't look smudged on pale surfaces.
  static func shadow(_ darkOpacity: Double) -> Color {
    .black.opacity(isLight ? darkOpacity * 0.35 : darkOpacity)
  }

  @MainActor static var onAccent: Color { accent.contrastingInk }
}

/// Small keyboard-hint chip, e.g. KeyHint("⌘K").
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

/// The one style for a small heading over a list or a group of controls.
struct SectionLabel: View {
  let title: String
  init(_ title: String) { self.title = title }
  var body: some View {
    Text(title).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.textMuted).lineLimit(1)
  }
}

/// Subtle 1px divider using Theme.border.
struct Hairline: View {
  var vertical = false
  var body: some View {
    Rectangle()
      .fill(Theme.border)
      .frame(width: vertical ? Theme.hairline : nil, height: vertical ? nil : Theme.hairline)
  }
}
