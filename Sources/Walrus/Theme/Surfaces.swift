import AppKit
import SwiftUI

/// What a background is for. Views pick a role and `themedSurface` decides how to draw it:
/// flat themes fill the palette color exactly as before; glass themes put the navigation /
/// controls layer on Liquid Glass (macOS 26) or translucent materials (older systems) and
/// keep content (transcript, code, diffs, terminals) on near-solid `Theme.bg`.
///
/// Apple's rule of thumb: glass is for chrome that floats above content, never for the
/// content itself. So `.content` never becomes glass.
enum SurfaceRole: Sendable {
  /// Whole-window base. Flat: `Theme.bg`. Glass: a faint tint over the behind-window blur.
  case window
  /// Reading surfaces (transcript, editors). Flat and glass: `Theme.bg` (glass palettes keep
  /// it near-solid).
  case content
  /// Full-width bars (top bar, status bar). Flat: `Theme.chrome`. Glass: transparent, so the
  /// window's blur shows through.
  case bar
  /// The sidebar column. Flat: `Theme.sidebar`. Glass: transparent, because RootView draws
  /// the floating glass card behind the column (and the top bar segment above it).
  case sidebar
  /// A floating chrome card: the inset glass sidebar, the activity rail. Flat: `Theme.sidebar`.
  /// Glass: `glassEffect` tinted with `Theme.sidebar`.
  case floating
  /// Cards that sit over content: the composer. Flat: `Theme.panel`. Glass: `glassEffect`.
  case panel
  /// Transient overlays: command palette, slash / @-mention popups. Flat: `Theme.panel`.
  /// Glass: `glassEffect` with a stronger tint so lists stay legible.
  case popover
  /// A cluster of chrome controls (top bar actions). Flat: nothing. Glass: a glass capsule.
  case controls
  /// Text-field wells (search, filter). Flat: `Theme.bg`. Glass: `Theme.raised`.
  case field

  /// Flat fill for the role (nil means "draw nothing").
  var flatColor: Color? {
    switch self {
    case .window, .content, .field: Theme.bg
    case .bar: Theme.chrome
    case .sidebar, .floating: Theme.sidebar
    case .panel, .popover: Theme.panel
    case .controls: nil
    }
  }
}

extension Theme {
  /// Drop shadow under floating cards. Glass draws its own depth, so it gets a lighter one.
  static func floatShadow(_ flatOpacity: Double) -> Color {
    guard isGlass else { return shadow(flatOpacity) }
    return .black.opacity(isLight ? flatOpacity * 0.3 : flatOpacity * 0.6)
  }

  /// Scrim behind modal overlays (command palette).
  static var scrim: Color {
    guard isGlass else { return .black.opacity(0.45) }
    return .black.opacity(isLight ? 0.12 : 0.32)
  }

  /// Corner radius for floating glass cards (inset sidebar, rail).
  static var floatingRadius: CGFloat { 10 * palette.radiusScale }
  /// Gap between floating glass cards and the window edge.
  static let floatingInset: CGFloat = 6

  /// Tint laid over glass for a role. Exposed so other views can match it.
  static func glassTint(_ role: SurfaceRole) -> Color {
    switch role {
    case .window: palette.sidebar
    case .content: palette.bg
    case .bar, .sidebar, .controls, .field: .clear
    case .floating: palette.sidebar
    case .panel: palette.panel
    case .popover: isLight ? Color.white.opacity(0.55) : Color(hex: 0x101016, alpha: 0.55)
    }
  }
}

extension SurfaceRole {
  /// Whether glass themes draw this role as Liquid Glass.
  var isGlass: Bool {
    switch self {
    case .floating, .panel, .popover, .controls: true
    case .window, .content, .bar, .sidebar, .field: false
    }
  }

  /// The plain fill under the role's content. Flat: the palette color. Glass: a tint for the
  /// non-glass roles, clear for glass roles (their tint goes into the glass itself).
  var fill: Color {
    guard Theme.isGlass else { return flatColor ?? .clear }
    switch self {
    case .window: return Theme.glassTint(.window)
    case .content: return Theme.bg
    case .field: return Theme.raised
    case .bar, .sidebar, .floating, .panel, .popover, .controls: return .clear
    }
  }
}

extension View {
  /// Background for a surface role in a rectangle. Flat themes: identical to
  /// `.background(color)` with the role's palette color.
  func themedSurface(_ role: SurfaceRole) -> some View {
    themedSurface(role, in: Rectangle())
  }

  /// Background for a surface role clipped to `shape`. Flat themes: identical to
  /// `.background(color, in: shape)`. Glass themes: Liquid Glass for chrome roles.
  /// `interactive` makes glass react to pointer/press (use for clickable controls).
  ///
  /// The view tree has the same shape for every theme (no branches around `self`), so a
  /// theme switch never resets the state of the views inside.
  func themedSurface<S: Shape>(_ role: SurfaceRole, in shape: S, interactive: Bool = false) -> some View {
    background(role.fill, in: shape)
      .background { GlassLayer(role: role, shape: shape, interactive: interactive) }
  }

  /// Just the glass half of `themedSurface` (draws nothing for flat themes or non-glass
  /// roles). Use with `.background(role.fill, in: shape)` when the glass must sit outside a
  /// clip or overlay.
  func surfaceGlass<S: Shape>(_ role: SurfaceRole, in shape: S, interactive: Bool = false) -> some View {
    background { GlassLayer(role: role, shape: shape, interactive: interactive) }
  }

  /// Liquid Glass on macOS 26, a translucent material elsewhere. Unconditional: callers
  /// decide whether the theme wants glass (`themedSurface` does that for you).
  @ViewBuilder
  func glassSurface<S: Shape>(tint: Color, in shape: S, interactive: Bool = false) -> some View {
    // Offscreen snapshots (cacheDisplay) drop glass and its sibling layers, so they get the
    // material fallback to show structure and tint.
    if #available(macOS 26, *), Snapshots.requested == nil {
      glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
    } else {
      background(tint, in: shape)
        .background(.ultraThinMaterial, in: shape)
        .overlay(shape.stroke(Theme.border, lineWidth: 1))
    }
  }

  /// Group adjacent glass shapes so they blend and morph together (macOS 26); a plain
  /// passthrough elsewhere.
  @ViewBuilder
  func glassGroup(spacing: CGFloat? = nil) -> some View {
    if #available(macOS 26, *) {
      GlassEffectContainer(spacing: spacing) { self }
    } else {
      self
    }
  }
}

/// The glass half of `themedSurface`: draws nothing unless a glass theme is active and the
/// role is a glass role.
private struct GlassLayer<S: Shape>: View {
  let role: SurfaceRole
  let shape: S
  let interactive: Bool

  var body: some View {
    if Theme.isGlass && role.isGlass {
      Color.clear.glassSurface(tint: Theme.glassTint(role), in: shape, interactive: interactive)
    }
  }
}

/// Behind-window blur for glass themes: the desktop shows through the (non-opaque) window.
/// Put it at the very back of the window's root view; `WindowChrome` makes the window
/// non-opaque while a glass theme is active.
struct WindowBackdrop: NSViewRepresentable {
  var material: NSVisualEffectView.Material = .underWindowBackground

  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.blendingMode = .behindWindow
    v.state = .followsWindowActiveState
    v.material = material
    return v
  }

  func updateNSView(_ v: NSVisualEffectView, context: Context) {
    v.material = material
  }
}
