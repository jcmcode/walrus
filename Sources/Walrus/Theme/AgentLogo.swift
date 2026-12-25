import SwiftUI

/// Vector brand mark per agent; pass `color` to tint. Reads `Theme.isLight` rather than
/// SwiftUI's color scheme so monochrome marks stay legible when the environment scheme differs.
struct AgentLogo: View {
  let agent: String
  var size: CGFloat = 12
  var color: Color?

  private static let claudePath = SVGPath.parse(LogoPaths.claude)
  private static let codexPath = SVGPath.parse(LogoPaths.codex)
  private static let agyPath = SVGPath.parse(LogoPaths.antigravity)
  private static let cursorPath = SVGPath.parse(LogoPaths.cursor)
  private static let grokPath = SVGPath.parse(LogoPaths.grok)

  private static let agyGradient = Gradient(stops: [
    .init(color: Color(hex: 0x3186FF), location: 0),
    .init(color: Color(hex: 0x00B95C), location: 0.35),
    .init(color: Color(hex: 0xFBBC04), location: 0.65),
    .init(color: Color(hex: 0xFC413D), location: 1),
  ])

  var body: some View {
    Canvas { ctx, sz in
      let s = min(sz.width, sz.height)
      let t = CGAffineTransform(translationX: (sz.width - s) / 2, y: (sz.height - s) / 2)
        .scaledBy(x: s / 24, y: s / 24)
      func mono() -> GraphicsContext.Shading { .color(color ?? (Theme.isLight ? Theme.text : .white)) }
      switch agent {
      case "claude":
        ctx.fill(Self.claudePath.applying(t), with: .color(color ?? Color(hex: 0xD97757)))
      case "codex":
        ctx.fill(Self.codexPath.applying(t), with: mono(), style: FillStyle(eoFill: true))
      case "cursor":
        ctx.fill(Self.cursorPath.applying(t), with: mono())
      case "grok":
        ctx.fill(Self.grokPath.applying(t), with: mono(), style: FillStyle(eoFill: true))
      case "agy":
        let path = Self.agyPath.applying(t)
        if let color {
          ctx.fill(path, with: .color(color))
        } else {
          ctx.fill(path, with: .linearGradient(Self.agyGradient,
            startPoint: CGPoint(x: 0, y: sz.height), endPoint: CGPoint(x: sz.width, y: 0)))
        }
      default:
        let d = s * 0.44
        ctx.fill(Path(ellipseIn: CGRect(x: (sz.width - d) / 2, y: (sz.height - d) / 2, width: d, height: d)),
                 with: .color(color ?? Theme.textDim))
      }
    }
    .frame(width: size, height: size)
    .accessibilityLabel(agent)
  }
}
