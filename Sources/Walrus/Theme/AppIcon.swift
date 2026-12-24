import AppKit
import SwiftUI
import WalrusCore

/// A glyph the app icon and menu bar can show: the classic walrus (outline or solid) or one of
/// the mascots in `MascotGlyphs`.
enum AppIconGlyph: Identifiable, Hashable {
  case classic(WalrusLogo.GlyphStyle)
  case mascot(MascotGlyph)

  /// The picker's sections. The classic walrus leads the first.
  static let groups: [(id: String, name: String, glyphs: [AppIconGlyph])] =
    MascotGlyphs.groups.enumerated().map { index, group in
      let classics: [AppIconGlyph] = index == 0 ? [.classic(.outline), .classic(.solid)] : []
      return (group.id, group.name, classics + group.glyphs.map { .mascot($0) })
    }

  static let all: [AppIconGlyph] = groups.flatMap(\.glyphs)

  /// An unknown id (a typo, or a newer build's glyph after a downgrade) shows the classic walrus.
  static func resolve(_ id: String) -> AppIconGlyph {
    switch id {
    // Answered without parsing the mascot sheets: this runs at launch for the default icon.
    case "classic": return .classic(.outline)
    case "classic-solid": return .classic(.solid)
    default: return MascotGlyphs.glyph(id).map { .mascot($0) } ?? .classic(.outline)
    }
  }

  var id: String {
    switch self {
    case .classic(let style): return style == .solid ? "classic-solid" : "classic"
    case .mascot(let g): return g.id
    }
  }

  var name: String {
    switch self {
    case .classic(let style): return style == .solid ? "Classic Solid" : "Classic"
    case .mascot(let g): return g.name
    }
  }

  var detail: String {
    switch self {
    case .classic(let style): return style == .solid ? "Filled silhouette" : "The original line art"
    case .mascot(let g): return g.detail
    }
  }

  static func == (a: Self, b: Self) -> Bool { a.id == b.id }
  func hash(into h: inout Hasher) { h.combine(id) }

  /// Draw into a 1024-unit icon canvas whose body is the 896-unit rounded square at 64.
  fileprivate func drawInIcon(_ ctx: CGContext, ink: CGColor) {
    switch self {
    case .classic(let style):
      let solid = style == .solid
      WalrusLogo.drawGlyph(in: ctx, style: style, ink: ink, strokeWidth: solid ? 26 : 24, eyeRadius: solid ? 21 : 17)
    case .mascot(let g):
      // The source sheets put the 100-unit glyph at 12…132 of a 144-unit tile.
      let unit: CGFloat = 896 * 1.2 / 144
      ctx.saveGState()
      ctx.translateBy(x: 64 + 12 * 896 / 144, y: 64 + 12 * 896 / 144)
      ctx.scaleBy(x: unit, y: unit)
      MascotRenderer.draw(g, in: ctx, ink: ink)
      ctx.restoreGState()
    }
  }

  /// A template image for the menu bar (16×18pt), cached per glyph.
  @MainActor var menuBarIcon: NSImage {
    if let cached = Self.menuBarCache[id] { return cached }
    let image: NSImage
    switch self {
    case .classic(let style): image = WalrusLogo.templateImage(size: NSSize(width: 16, height: 18), style: style)
    case .mascot(let g): image = MascotRenderer.templateImage(g, size: NSSize(width: 18, height: 18))
    }
    Self.menuBarCache[id] = image
    return image
  }
  @MainActor private static var menuBarCache: [String: NSImage] = [:]
}

/// Draws a `MascotGlyph`'s elements in order inside one transparency layer, so `cutout` paint
/// clears to whatever is behind it, as the tile color did in the source sheets.
enum MascotRenderer {
  static func path(_ shape: MascotElement.Shape) -> CGPath {
    switch shape {
    case .path(let d):
      return SVGPath.parse(d).cgPath
    case .ellipse(let cx, let cy, let rx, let ry):
      return CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2), transform: nil)
    case .rect(let x, let y, let w, let h, let r):
      let rect = CGRect(x: x, y: y, width: w, height: h)
      let radius = min(r, w / 2, h / 2)
      return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
  }

  /// `strokeScale` thickens lines for small renders (the menu bar), where a 4-unit stroke would
  /// be a hairline.
  static func draw(_ glyph: MascotGlyph, in ctx: CGContext, ink: CGColor, strokeScale: CGFloat = 1) {
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(ink)
    ctx.setStrokeColor(ink)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    func blend(_ paint: MascotElement.Paint) { ctx.setBlendMode(paint == .cutout ? .clear : .normal) }
    for element in glyph.elements {
      let p = path(element.shape)
      if element.fill != .none {
        blend(element.fill)
        ctx.addPath(p)
        ctx.fillPath()
      }
      if element.stroke != .none {
        blend(element.stroke)
        ctx.setLineWidth(element.strokeWidth * strokeScale)
        ctx.addPath(p)
        ctx.strokePath()
      }
    }
    ctx.endTransparencyLayer()
    ctx.restoreGState()
  }

  /// The glyph fitted to `size` as a template image, with strokes kept at least ~1.2pt.
  static func templateImage(_ glyph: MascotGlyph, size: NSSize) -> NSImage {
    let bounds = glyph.elements.reduce(CGRect.null) { $0.union(path($1.shape).boundingBoxOfPath) }
    let image = NSImage(size: size, flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext, !bounds.isNull else { return false }
      var scale = min(rect.width / bounds.width, rect.height / bounds.height)
      let strokeScale = max(1, 1.2 / (4 * scale))
      // Leave room for the (thickened) outer strokes.
      let pad = 2 * strokeScale
      scale = min(rect.width / (bounds.width + pad * 2), rect.height / (bounds.height + pad * 2))
      ctx.translateBy(x: rect.midX, y: rect.midY)
      ctx.scaleBy(x: scale, y: scale)
      ctx.translateBy(x: -bounds.midX, y: -bounds.midY)
      draw(glyph, in: ctx, ink: CGColor(gray: 0, alpha: 1), strokeScale: strokeScale)
      return true
    }
    image.isTemplate = true
    return image
  }
}

/// A named color scheme for the icon.
struct AppIconPalette: Identifiable, Hashable {
  let id: String
  let name: String
  /// Top-to-bottom gradient (one color for flat).
  let background: [UInt32]
  let ink: UInt32
  var glow: Double = 0

  static let classic = AppIconPalette(id: "classic", name: "Classic", background: [0x121212], ink: 0xFFFFFF)

  static let presets: [AppIconPalette] = [
    classic,
    AppIconPalette(id: "graphite", name: "Graphite", background: [0x48484C, 0x1C1C1E], ink: 0xFFFFFF),
    AppIconPalette(id: "arctic", name: "Arctic", background: [0xF7FAFD, 0xD3E2EF], ink: 0x16324D),
    AppIconPalette(id: "ivory", name: "Ivory", background: [0xF4EEE3, 0xE2D7C4], ink: 0x22201C),
    AppIconPalette(id: "deep-sea", name: "Deep Sea", background: [0x0F5E78, 0x0A2540], ink: 0xE8FBFF, glow: 0.35),
    AppIconPalette(id: "ocean", name: "Ocean", background: [0x4FC3F7, 0x1565C0], ink: 0xFFFFFF),
    AppIconPalette(id: "mint", name: "Mint", background: [0xD2F7E7, 0x7FD8B5], ink: 0x0F3D2E),
    AppIconPalette(id: "forest", name: "Forest", background: [0x2E7D4F, 0x14402A], ink: 0xE9F7EC),
    AppIconPalette(id: "aurora", name: "Aurora", background: [0x111827, 0x0B1F1A], ink: 0x7CFFB2, glow: 0.8),
    AppIconPalette(id: "lavender", name: "Lavender", background: [0xC3B5FF, 0x6E56CF], ink: 0xFFFFFF),
    AppIconPalette(id: "bubblegum", name: "Bubblegum", background: [0xFFC2DA, 0xFF6FA5], ink: 0xFFFFFF),
    AppIconPalette(id: "sunset", name: "Sunset", background: [0xFF9A4D, 0xD63E78], ink: 0xFFFFFF),
    AppIconPalette(id: "ember", name: "Ember", background: [0xE8502E, 0x9E1F1F], ink: 0xFFF3E6),
    AppIconPalette(id: "honey", name: "Honey", background: [0xFFD976, 0xE39B1B], ink: 0x3B2A05),
    AppIconPalette(id: "neon", name: "Neon", background: [0x0A0A12], ink: 0xFF4FD8, glow: 0.8),
    AppIconPalette(id: "paper", name: "Paper", background: [0xFFFFFF], ink: 0x111111),
    AppIconPalette(id: "slate", name: "Slate", background: [0x64748B, 0x334155], ink: 0xF1F5F9),
    AppIconPalette(id: "midnight", name: "Midnight", background: [0x312E81, 0x0F0F2D], ink: 0xE0E7FF, glow: 0.3),
    AppIconPalette(id: "blueprint", name: "Blueprint", background: [0x1D4ED8, 0x1E3A8A], ink: 0xDBEAFE),
    AppIconPalette(id: "ice", name: "Ice", background: [0x0B1622], ink: 0x7CE7FF, glow: 0.7),
    AppIconPalette(id: "lagoon", name: "Lagoon", background: [0x5EEAD4, 0x0F766E], ink: 0xFFFFFF),
    AppIconPalette(id: "matcha", name: "Matcha", background: [0xDCE8B8, 0xA3BC6B], ink: 0x2F3D14),
    AppIconPalette(id: "phosphor", name: "Phosphor", background: [0x030A04], ink: 0x33FF66, glow: 0.9),
    AppIconPalette(id: "amber-crt", name: "Amber CRT", background: [0x120A02], ink: 0xFFB000, glow: 0.8),
    AppIconPalette(id: "gold", name: "Black & Gold", background: [0x1F1A12, 0x0B0906], ink: 0xE3BC5B),
    AppIconPalette(id: "high-vis", name: "High-Vis", background: [0xFFE500], ink: 0x111111),
    AppIconPalette(id: "tangerine", name: "Tangerine", background: [0xFFB347, 0xF97316], ink: 0xFFFFFF),
    AppIconPalette(id: "peach", name: "Peach", background: [0xFFE3D3, 0xFFB79A], ink: 0x6B2A1A),
    AppIconPalette(id: "cherry", name: "Cherry", background: [0xBE123C, 0x4C0519], ink: 0xFFE4E6),
    AppIconPalette(id: "grape", name: "Grape", background: [0x9333EA, 0x3B0764], ink: 0xF3E8FF),
    AppIconPalette(id: "ultraviolet", name: "Ultraviolet", background: [0x0D0717], ink: 0xB388FF, glow: 0.9),
    AppIconPalette(id: "cotton-candy", name: "Cotton Candy", background: [0xFBCFE8, 0xA5D8FF], ink: 0x4A3472),
    AppIconPalette(id: "espresso", name: "Espresso", background: [0x5D4037, 0x2B1B14], ink: 0xF5E6D3),
  ]

  static func preset(_ id: String) -> AppIconPalette? { presets.first { $0.id == id } }
}

/// The colors an icon is drawn with, resolved from `AppIconSettings`.
struct AppIconLook: Hashable {
  var background: [Color]
  var ink: Color
  var glow: Double

  init(background: [Color], ink: Color, glow: Double) {
    self.background = background
    self.ink = ink
    self.glow = glow
  }

  init(_ palette: AppIconPalette) {
    self.init(background: palette.background.map { Color(hex: $0) }, ink: Color(hex: palette.ink), glow: palette.glow)
  }

  /// `accentHex` feeds the theme-accent palette.
  init(_ settings: AppIconSettings, accentHex: String) {
    switch settings.palette {
    case AppIconSettings.customPalette:
      let top = Color(hexString: settings.background) ?? Color(hex: 0x121212)
      let bottom = Color(hexString: settings.backgroundEnd)
      self.init(
        background: bottom.map { [top, $0] } ?? [top], ink: Color(hexString: settings.ink) ?? .white,
        glow: settings.glow)
    case AppIconSettings.accentPalette:
      self.init(Self.accentPalette(accentHex))
    default:
      self.init(AppIconPalette.preset(settings.palette) ?? .classic)
    }
  }

  /// The theme accent as a gradient: lifted toward white at the top, deepened at the bottom.
  static func accentPalette(_ accentHex: String) -> AppIconPalette {
    let base = NSColor(Color(hexString: accentHex) ?? Color(hex: 0x7C9CFF)).usingColorSpace(.sRGB) ?? .systemBlue
    func hex(_ c: NSColor?) -> UInt32 {
      let c = c?.usingColorSpace(.sRGB) ?? base
      return UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255)
    }
    return AppIconPalette(
      id: AppIconSettings.accentPalette, name: "Theme Accent",
      background: [hex(base.blended(withFraction: 0.18, of: .white)), hex(base.blended(withFraction: 0.35, of: .black))],
      ink: 0xFFFFFF)
  }

  private static func cg(_ c: Color) -> CGColor { NSColor(c).usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0, alpha: 1) }

  /// The full icon on the grid of `walrus.svg` and the bundled `AppIcon.icns` (an 896-unit
  /// rounded square inside 1024), so every choice sits at the same size in the Dock.
  /// Vector-backed, so it is sharp at every size it is drawn.
  func image(_ glyph: AppIconGlyph, size: CGFloat = 1024) -> NSImage {
    let colors = (background.count > 1 ? background : [background.first ?? .black, background.first ?? .black]).map(Self.cg)
    let ink = Self.cg(ink)
    let glow = glow
    return NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      let unit = rect.width / 1024
      ctx.saveGState()
      ctx.scaleBy(x: unit, y: unit)
      ctx.addPath(CGPath(roundedRect: CGRect(x: 64, y: 64, width: 896, height: 896), cornerWidth: 200, cornerHeight: 200, transform: nil))
      ctx.clip()
      if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil) {
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 64), end: CGPoint(x: 512, y: 960), options: [])
      }
      if glow > 0 {
        ctx.setShadow(offset: .zero, blur: 28, color: ink.copy(alpha: glow))
      }
      glyph.drawInIcon(ctx, ink: ink)
      ctx.restoreGState()
      return true
    }
  }
}

/// Shows the chosen icon in the Dock and app switcher while Walrus runs, and on the app bundle
/// so Finder and a Dock icon pinned while Walrus is closed show it too.
@MainActor
enum AppIconApplier {
  /// What the bundle's custom icon was last written from; skips rewriting it every launch.
  private static let appliedKey = "walrus.appliedBundleIcon"
  private static var pendingBundleWrite: Task<Void, Never>?

  static func apply(_ settings: AppIconSettings, accentHex: String) {
    // Isolated runs are headless checks with no Dock icon, and must not touch the installed app.
    guard !Snapshots.isIsolatedRun else { return }
    let isDefault = settings.isDefault
    let image = AppIconLook(settings, accentHex: accentHex).image(AppIconGlyph.resolve(settings.glyph))
    let bundled = Bundle.main.bundleIdentifier != nil
    // nil restores the bundle's own AppIcon.icns. An unbundled build has none, so it draws the
    // classic icon itself.
    NSApp.applicationIconImage = isDefault && bundled ? nil : image
    guard bundled else { return }

    // Includes the accent only when the icon follows it.
    let fingerprint = isDefault ? "default" : "\(settings)|\(settings.palette == AppIconSettings.accentPalette ? accentHex : "")"
    // An update replaces the bundle and drops its custom icon, so a stored fingerprint alone
    // isn't proof: check the bundle still carries one.
    let hasCustom = FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Icon\r").path)
    pendingBundleWrite?.cancel()
    if UserDefaults.standard.string(forKey: appliedKey) == fingerprint, hasCustom == !isDefault { return }
    // Dragging a color picker changes the icon many times a second; write the bundle (which
    // renders every icon size) once the choice settles.
    pendingBundleWrite = Task {
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else { return }
      // Writing a custom icon only needs write access to the bundle, which a user who installed
      // Walrus has; on failure the Dock still shows the icon while Walrus runs.
      if NSWorkspace.shared.setIcon(isDefault ? nil : image, forFile: Bundle.main.bundlePath) {
        UserDefaults.standard.set(fingerprint, forKey: appliedKey)
      }
    }
  }
}
