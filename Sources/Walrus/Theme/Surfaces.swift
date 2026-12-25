import AppKit
import SwiftUI

enum SurfaceRole: Sendable {
  case content, bar, sidebar, floating, panel, popover, controls, field

  var flatColor: Color? {
    switch self {
    case .content, .field: Theme.bg
    case .bar: Theme.chrome
    case .sidebar, .floating: Theme.sidebar
    case .panel, .popover: Theme.panel
    case .controls: nil
    }
  }
}

extension Theme {
  /// Lighter on glass themes since glass provides its own depth.
  static func floatShadow(_ flatOpacity: Double) -> Color {
    guard isGlass else { return shadow(flatOpacity) }
    return .black.opacity(isLight ? flatOpacity * 0.3 : flatOpacity * 0.6)
  }

  static var scrim: Color {
    guard isGlass else { return .black.opacity(0.45) }
    return .black.opacity(isLight ? 0.12 : 0.32)
  }

  static var floatingRadius: CGFloat { 10 * palette.radiusScale }
  static let floatingInset: CGFloat = 6
}

extension SurfaceRole {
  var isGlass: Bool {
    switch self {
    case .floating, .panel, .popover, .controls: true
    default: false
    }
  }

  var fill: Color {
    guard Theme.isGlass else { return flatColor ?? .clear }
    switch self {
    case .content: return Theme.bg.opacity(0.22)
    case .field: return Theme.raised
    default: return .clear
    }
  }

  /// Palette fill drawn over native glass so control contrast doesn't shift with desktop brightness.
  func chromeFill(in palette: ThemePalette) -> Color {
    switch self {
    case .floating: palette.sidebar
    case .controls: palette.raised
    default: palette.panel
    }
  }

  func chromeOpacity(in palette: ThemePalette) -> Double {
    switch self {
    case .popover: 0.98
    case .panel: palette.material == .glass ? 0.92 : 0.88
    case .controls: palette.material == .glass ? 0.94 : 0.88
    default: palette.material == .glass ? 0.90 : 0.76
    }
  }
}

/// Controls glass rendering in snapshots (bitmap can't capture native glass or desktop).
enum SurfacePreview {
  case live, bitmap, reducedTransparency
}

private struct SurfacePreviewKey: EnvironmentKey {
  static let defaultValue = SurfacePreview.live
}

extension EnvironmentValues {
  var surfacePreview: SurfacePreview {
    get { self[SurfacePreviewKey.self] }
    set { self[SurfacePreviewKey.self] = newValue }
  }
}

extension View {
  func themedSurface(_ role: SurfaceRole) -> some View {
    themedSurface(role, in: Rectangle())
  }

  /// Keeps the view tree identical across themes (no branches around `self`) so switching themes preserves child state.
  func themedSurface<S: Shape>(_ role: SurfaceRole, in shape: S, interactive: Bool = false) -> some View {
    background(role.fill, in: shape)
      .background { GlassLayer(role: role, shape: shape, interactive: interactive) }
  }

  @MainActor func outlined(
    _ fill: Color, stroke: Color = Theme.border, radius: CGFloat = Theme.radiusSmall
  ) -> some View {
    background(fill, in: RoundedRectangle(cornerRadius: radius))
      .overlay(RoundedRectangle(cornerRadius: radius).stroke(stroke, lineWidth: 1))
  }

  /// Hides a view while keeping it mounted (disables hit-testing and accessibility).
  func shown(_ shown: Bool) -> some View {
    opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
  }

  /// Glass-only half of `themedSurface`, for when glass must sit outside a clip or overlay.
  func surfaceGlass<S: Shape>(_ role: SurfaceRole, in shape: S, interactive: Bool = false) -> some View {
    background { GlassLayer(role: role, shape: shape, interactive: interactive) }
  }
}

private struct GlassLayer<S: Shape>: View {
  let role: SurfaceRole
  let shape: S
  let interactive: Bool

  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.surfacePreview) private var preview

  var body: some View {
    if Theme.isGlass && role.isGlass {
      let opaque = reduceTransparency || preview == .reducedTransparency
      let palette = Theme.palette
      shape.fill(role.chromeFill(in: palette).opacity(opaque ? 1 : role.chromeOpacity(in: palette)))
        .background {
          if Theme.palette.material == .glass && !opaque {
            if #available(macOS 26, *), preview == .live {
              Color.clear.glassEffect(.regular.interactive(interactive), in: shape)
            } else {
              shape.fill(.thinMaterial)
            }
          }
        }
        .overlay {
          if Theme.palette.material == .glass && !opaque {
            shape.stroke(LinearGradient(colors: [Theme.borderStrong, Theme.border.opacity(0.55), Theme.border],
                                        startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
          } else {
            shape.stroke(Theme.border.opacity(0.75), lineWidth: 1)
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }
}

/// Shared contrast backing for the main window and detached island, honoring Reduce Transparency.
struct WindowSurface: View {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.surfacePreview) private var preview

  var body: some View {
    let palette = Theme.palette
    let opaque = reduceTransparency || preview == .reducedTransparency
    palette.bg.opacity(opaque ? 1 : palette.windowOpacity)
      .background {
        if !opaque && preview == .live && (palette.material == .foggy || palette.material == .glass) {
          WindowBackdrop()
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

private struct WindowBackdrop: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.blendingMode = .behindWindow
    v.state = .followsWindowActiveState
    v.material = .underWindowBackground
    return v
  }

  func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}
