import SwiftUI

enum ComponentFinish: String, CaseIterable, Sendable {
  case classic, enamel, prism, paper, matte, racing, inlay

  var agentTile: Bool { self == .racing || self == .enamel || self == .inlay }
}

/// Paint within the bounds supplied by the control so a finish cannot feed size
/// changes back into the transcript or sidebar. The picker draws the same paths at scale.
struct FinishedSurface: View {
  enum Role { case row, message, composer }
  let finish: ComponentFinish
  let role: Role
  let palette: ThemePalette
  let accent: Color
  var emphasized = false
  var unit: CGFloat = 1

  var body: some View {
    Canvas { ctx, size in
      guard unit.isFinite, unit > 0, size.width.isFinite, size.height.isFinite else { return }
      ctx.scaleBy(x: unit, y: unit)
      let rect = CGRect(origin: .zero, size: CGSize(width: size.width / unit, height: size.height / unit))
        .insetBy(dx: 1, dy: 1)
      guard rect.width > 2, rect.height > 2 else { return }
      let radius: CGFloat
      switch finish {
      case .enamel: radius = role == .row ? 14 : 18
      case .paper, .racing: radius = 3
      case .prism, .inlay: radius = 10
      default: radius = 7
      }
      let shape = Path(roundedRect: rect, cornerRadius: radius)
      let ink = emphasized ? accent : palette.border
      let base = role == .row ? palette.selected : palette.panel
      ctx.clip(to: shape)
      ctx.fill(shape, with: .color(base))
      switch finish {
      case .enamel:
        ctx.fill(shape, with: .linearGradient(Gradient(colors: [.white.opacity(0.08), accent.opacity(0.035), .clear]),
          startPoint: .zero, endPoint: CGPoint(x: 0, y: rect.midY)))
        ctx.fill(Path(CGRect(x: 0, y: rect.maxY - 2, width: rect.maxX, height: 2)), with: .color(ink))
      case .prism:
        ctx.fill(shape, with: .linearGradient(Gradient(colors: [accent.opacity(0.035), .clear, palette.cyan.opacity(0.025)]),
          startPoint: .zero, endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
        ctx.stroke(shape, with: .linearGradient(Gradient(colors: [accent.opacity(0.65), palette.purple.opacity(0.35), palette.cyan.opacity(0.5)]),
          startPoint: .zero, endPoint: CGPoint(x: rect.maxX, y: 0)), lineWidth: 1.5)
      case .paper:
        ctx.stroke(shape, with: .color(ink), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        var fold = Path()
        fold.move(to: CGPoint(x: rect.maxX - 8, y: rect.minY))
        fold.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + 8))
        fold.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        fold.closeSubpath()
        ctx.fill(fold, with: .color(accent))
      case .racing:
        for x: CGFloat in [1, 5] {
          ctx.fill(Path(CGRect(x: x, y: 0, width: x == 1 ? 3 : 1, height: rect.maxY)), with: .color(accent))
        }
        ctx.stroke(shape, with: .color(ink), lineWidth: 1.5)
      case .matte:
        ctx.fill(shape, with: .color(palette.raised.opacity(0.50)))
        ctx.stroke(shape, with: .color(palette.border), lineWidth: 1.2)
      case .inlay:
        ctx.stroke(shape, with: .color(ink), lineWidth: 1.5)
        guard rect.width > 6, rect.height > 6 else { return }
        ctx.stroke(Path(roundedRect: rect.insetBy(dx: 3, dy: 3), cornerRadius: 7),
                   with: .color(palette.border), lineWidth: 1)
      case .classic: break
      }
      // A quiet edge, not a frame: a selected row already has its fill and marker, and the
      // composer only has to show that it holds the keyboard. (Clipped, so half is visible.)
      if emphasized { ctx.stroke(shape, with: .color(accent.opacity(role == .row ? 0.28 : 0.7)), lineWidth: 2) }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

extension View {
  /// `shadow` falls from the surface alone. On the whole view it would be rendered from
  /// every glyph and the text view's layer, offscreen, on each keystroke.
  func finishedSurface<Classic: View>(_ role: FinishedSurface.Role, emphasized: Bool = false,
                                      shadow: (color: Color, radius: CGFloat, y: CGFloat)? = nil,
                                      @ViewBuilder classic: () -> Classic) -> some View {
    let surface = Group {
      if Theme.finish == .classic {
        classic()
      } else {
        FinishedSurface(finish: Theme.finish, role: role, palette: Theme.palette, accent: Theme.accent,
                        emphasized: emphasized)
      }
    }
    return background {
      if let shadow {
        surface.shadow(color: shadow.color, radius: shadow.radius, y: shadow.y)
      } else {
        surface
      }
    }
  }
}
