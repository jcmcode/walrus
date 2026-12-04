import SwiftUI

/// The sidebar and its picker miniature share the same print. Drawing in sidebar-width
/// units keeps the composition anchored to the bottom as the user resizes the window.
struct SidebarArtwork: View {
  enum Motif: Sendable {
    case bubbles, mirrorBall, citrus, koi, checks, sunset
  }

  let motif: Motif
  let palette: ThemePalette
  let accent: Color

  var body: some View {
    Canvas { context, size in
      let scale = min(size.width / 260, 1)
      context.opacity = 0.55
      context.translateBy(x: size.width - 220 * scale, y: size.height - 108 * scale)
      context.scaleBy(x: scale, y: scale)
      switch motif {
      case .bubbles:
        for (x, y, radius, ink): (CGFloat, CGFloat, CGFloat, Color) in [
          (16, 107, 32, Color(hex: 0xB390F6)), (70, 99, 23, Color(hex: 0xFFAF75)),
          (182, 99, 58, Color(hex: 0xFE82BA)), (116, 50, 16, Color(hex: 0x84DCCC)),
          (54, 43, 9, Color(hex: 0xFDA3C6)),
        ] {
          let ball = disc(x, y, radius)
          context.fill(ball, with: .linearGradient(
            Gradient(colors: [.white, ink, ink]),
            startPoint: CGPoint(x: x - radius, y: y - radius), endPoint: CGPoint(x: x + radius / 2, y: y + radius)))
          context.stroke(ball, with: .color(accent.opacity(0.30)), lineWidth: 1.2)
          var shine = Path()
          shine.addArc(center: CGPoint(x: x, y: y), radius: radius * 0.73,
                       startAngle: .degrees(212), endAngle: .degrees(253), clockwise: false)
          context.stroke(shine, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        }
      case .mirrorBall:
        let ball = disc(151, 87, 53)
        context.drawLayer { tiles in
          tiles.clip(to: ball)
          tiles.fill(ball, with: .linearGradient(
            Gradient(colors: [palette.cyan, palette.purple, accent]),
            startPoint: CGPoint(x: 110, y: 48), endPoint: CGPoint(x: 186, y: 113)))
          for width: CGFloat in [34, 75, 102] {
            let seam = Path(ellipseIn: CGRect(x: 151 - width / 2, y: 34, width: width, height: 106))
            tiles.stroke(seam, with: .color(palette.sidebar.opacity(0.70)), lineWidth: 1.6)
          }
          for y in stride(from: 44, through: 137, by: 13) {
            var seam = Path()
            seam.move(to: CGPoint(x: 95, y: y))
            seam.addQuadCurve(to: CGPoint(x: 207, y: y), control: CGPoint(x: 151, y: y + 18))
            tiles.stroke(seam, with: .color(palette.sidebar.opacity(0.70)), lineWidth: 1.6)
          }
        }
        for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(63, 68, 10), (94, 27, 5), (202, 35, 6)] {
          var star = Path()
          star.move(to: CGPoint(x: x, y: y - r))
          for (dx, dy): (CGFloat, CGFloat) in [(0.2, -0.2), (1, 0), (0.2, 0.2), (0, 1), (-0.2, 0.2), (-1, 0), (-0.2, -0.2)] {
            star.addLine(to: CGPoint(x: x + dx * r, y: y + dy * r))
          }
          star.closeSubpath()
          context.fill(star, with: .color(palette.amber))
        }
      case .citrus:
        for (x, y, r, rind, flesh): (CGFloat, CGFloat, CGFloat, Color, Color) in [
          (36, 121, 54, Color(hex: 0x759D35), Color(hex: 0xC4DB64)),
          (170, 108, 69, accent, Color(hex: 0xFF9C49)),
        ] {
          context.fill(disc(x, y, r), with: .color(rind))
          context.fill(disc(x, y, r - 3), with: .color(palette.bg))
          for wedge in 0..<10 {
            var segment = Path()
            segment.move(to: CGPoint(x: x, y: y))
            segment.addArc(center: CGPoint(x: x, y: y), radius: r - 9,
                           startAngle: .degrees(Double(wedge * 36 + 6)),
                           endAngle: .degrees(Double(wedge * 36 + 38)), clockwise: false)
            segment.closeSubpath()
            context.fill(segment, with: .color(flesh))
          }
          context.fill(disc(x, y, 4), with: .color(palette.bg))
        }
      case .koi:
        for radius: CGFloat in [30, 41, 65] {
          context.stroke(disc(151, 101, radius), with: .color(palette.cyan.opacity(0.25)), lineWidth: 1)
        }
        fish(in: context, at: CGPoint(x: 129, y: 64), angle: -23, scale: 1, body: palette.text, spots: accent)
        fish(in: context, at: CGPoint(x: 75, y: 88), angle: 154, scale: 0.67, body: accent, spots: palette.text)
      case .checks:
        context.translateBy(x: -14, y: 90)
        context.rotate(by: .degrees(-13))
        context.fill(Path(CGRect(x: 0, y: -11, width: 270, height: 5)), with: .color(accent))
        context.fill(Path(CGRect(x: 0, y: -2, width: 270, height: 2)), with: .color(palette.blue))
        for row in 0..<3 {
          for col in 0..<15 {
            let square = CGRect(x: col * 18, y: 6 + row * 18, width: 18, height: 18)
            context.fill(Path(square), with: .color((row + col).isMultiple(of: 2) ? palette.text : palette.panel))
          }
        }
      case .sunset:
        let sun = disc(145, 89, 56)
        context.clip(to: sun)
        context.fill(sun, with: .linearGradient(
          Gradient(colors: [palette.amber, accent, Color(hex: 0xF57584)]),
          startPoint: CGPoint(x: 145, y: 33), endPoint: CGPoint(x: 145, y: 111)))
        for (y, gap) in [(70, 1), (77, 2), (85, 3), (94, 4), (104, 6)] {
          context.fill(Path(CGRect(x: 86, y: y, width: 118, height: gap)), with: .color(palette.sidebar))
        }
      }
    }
    .clipped()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Path {
    Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
  }

  private func fish(in context: GraphicsContext, at point: CGPoint, angle: Double, scale: CGFloat, body: Color, spots: Color) {
    var fish = context
    fish.translateBy(x: point.x, y: point.y)
    fish.rotate(by: .degrees(angle))
    fish.scaleBy(x: scale, y: scale)
    var outline = Path()
    outline.move(to: CGPoint(x: -21, y: 1))
    outline.addQuadCurve(to: CGPoint(x: 19, y: -7), control: CGPoint(x: 4, y: -17))
    outline.addQuadCurve(to: CGPoint(x: 16, y: 6), control: CGPoint(x: 31, y: -1))
    outline.addQuadCurve(to: CGPoint(x: -21, y: 4), control: CGPoint(x: 1, y: 12))
    outline.addLine(to: CGPoint(x: -34, y: 15))
    outline.addLine(to: CGPoint(x: -30, y: 4))
    outline.addLine(to: CGPoint(x: -38, y: -2))
    outline.closeSubpath()
    fish.fill(outline, with: .color(body))
    fish.clip(to: outline)
    fish.fill(disc(-5, -5, 7), with: .color(spots))
    fish.fill(disc(12, 5, 6), with: .color(spots))
    fish.fill(disc(20, -3, 1.4), with: .color(palette.bg))
  }
}
