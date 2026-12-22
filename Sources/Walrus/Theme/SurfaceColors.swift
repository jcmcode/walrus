import AppKit
import SwiftUI
import WalrusCore

extension ThemePalette {
  /// Keep semantic inks independent of the surface tint. Limit the amount of pigment on
  /// each layer so even a white or black tint leaves room for labels and selection.
  func applying(_ options: ThemeSurfaceOptions) -> Self {
    guard adjustableSurfaces else { return self }
    var result = self
    result.material = options.material ?? material
    guard let hex = options.tintHex, let tint = Color(hexString: hex) else { return result.quietedText() }
    result.tintHex = hex
    result.bg = bg.mixed(with: tint, fraction: 0.07)
    result.sidebar = sidebar.mixed(with: tint, fraction: 0.12)
    result.panel = panel.mixed(with: tint, fraction: 0.10)
    result.raised = raised.mixed(with: tint, fraction: 0.10)
    result.selected = selected.mixed(with: tint, fraction: 0.10)
    result.border = border.mixed(with: tint, fraction: 0.14)
    result.borderStrong = borderStrong.mixed(with: tint, fraction: 0.14)
    return result.quietedText()
  }

  /// Spreads the three quieter text levels apart so timestamps and paths step back behind
  /// titles. Each goes as quiet as its target on the background allows while staying readable
  /// (4.6:1) on this theme's least favorable surface. A see-through window needs brighter ink, so
  /// there the quietest levels can meet. Themes with fixed surfaces keep their hand-picked inks.
  private func quietedText() -> Self {
    let limit = leastFavorableSurface
    func ratio(_ ink: Double, _ surface: Double) -> Double {
      (max(ink, surface) + 0.05) / (min(ink, surface) + 0.05)
    }
    func level(_ target: Double) -> Color {
      var ink = text
      for step in 1...80 {
        let next = text.mixed(with: bg, fraction: Double(step) / 100)
        guard ratio(next.luminance, bg.luminance) >= target, ratio(next.luminance, limit) >= 4.6 else { break }
        ink = next
      }
      return ink
    }
    var result = self
    result.textDim = level(10.5)
    result.textMuted = level(7)
    result.textFaint = level(5.4)
    return result
  }

  /// Luminance of the surface that leaves text the least contrast: a selected row, a changed
  /// diff line (`Theme.diffAddBg`), or a see-through panel over the worst possible desktop.
  private var leastFavorableSurface: Double {
    let desktop: Color = isLight ? .black : .white
    var surfaces = [selected, raised, panel, sidebar, bg, bg.mixed(with: desktop, fraction: 1 - windowOpacity)]
    for changed in [green, red] {
      surfaces += [bg, sidebar, panel].map { $0.mixed(with: changed, fraction: isLight ? 0.16 : 0.11) }
    }
    if material == .glass {
      for role in [SurfaceRole.floating, .panel, .controls] {
        surfaces.append(role.chromeFill(in: self).mixed(with: desktop, fraction: 1 - role.chromeOpacity(in: self)))
      }
    }
    return surfaces.map(\.luminance).reduce(bg.luminance, isLight ? min : max)
  }

  /// This layer covers the whole window, including the narrow gaps between controls.
  var windowOpacity: Double {
    switch material {
    case .opaque: 1
    case .transparent: isLight ? 0.86 : 0.81
    case .foggy: 0.94
    case .glass: isLight ? 0.90 : 0.85
    }
  }

  /// The accent also carries small labels. Bring a custom swatch towards the theme ink
  /// just far enough to read on a selected row or on the least favorable desktop.
  func readableAccent(_ requested: Color) -> Color {
    guard adjustableSurfaces || artwork != nil else { return requested }
    let desktop: Color = isLight ? .black : .white
    var surfaces = [selected, raised, panel, sidebar, bg, bg.mixed(with: desktop, fraction: 1 - windowOpacity)]
    if material == .glass {
      for role in [SurfaceRole.floating, .panel, .controls] {
        surfaces.append(role.chromeFill(in: self).mixed(with: desktop, fraction: 1 - role.chromeOpacity(in: self)))
      }
    }
    let bareLimit = surfaces.map(\.luminance).reduce(bg.luminance, isLight ? min : max)
    for step in 0...20 {
      let ink = step == 0 ? requested : requested.mixed(with: text, fraction: Double(step) / 20)
      let level = ink.luminance
      // Enabled chips place their accent label on as much as 18% of the same accent.
      let background = surfaces.reduce(bareLimit) { limit, surface in
        let chip = surface.mixed(with: ink, fraction: 0.18).luminance
        return isLight ? min(limit, chip) : max(limit, chip)
      }
      let ratio = isLight ? (background + 0.05) / (level + 0.05) : (level + 0.05) / (background + 0.05)
      if ratio >= 4.5 { return ink }
    }
    return text
  }
}

extension Color {
  private var srgb: NSColor { NSColor(self).usingColorSpace(.sRGB) ?? .black }

  func mixed(with other: Color, fraction: Double) -> Color {
    let a = srgb, b = other.srgb
    return Color(.sRGB,
      red: a.redComponent + (b.redComponent - a.redComponent) * fraction,
      green: a.greenComponent + (b.greenComponent - a.greenComponent) * fraction,
      blue: a.blueComponent + (b.blueComponent - a.blueComponent) * fraction)
  }

  var luminance: Double {
    let c = srgb
    func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
  }

  var contrastingInk: Color { luminance > 0.179 ? .black : .white }

  var hexString: String {
    let c = srgb
    func byte(_ channel: CGFloat) -> Int { Int((min(max(channel, 0), 1) * 255).rounded()) }
    return String(format: "#%02X%02X%02X", byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
  }
}
