import SwiftUI

/// The real brand mark per agent (claude, codex, agy, cursor, grok), drawn from SVG path data so
/// it is crisp at any size. Brand colors by default (Claude terracotta, Antigravity gradient, and
/// the monochrome Codex, Cursor and Grok marks white on dark themes and the theme's ink on light
/// ones); pass `color` to tint. Unknown agents get a neutral glyph. Follows the active theme, not
/// the SwiftUI color scheme, so it stays legible in every theme even where the environment's
/// scheme doesn't match.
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
      switch agent {
      case "claude":
        ctx.fill(Self.claudePath.applying(t), with: .color(color ?? Color(hex: 0xD97757)))
      case "codex":
        let c = color ?? (Theme.isLight ? Theme.text : .white)
        ctx.fill(Self.codexPath.applying(t), with: .color(c), style: FillStyle(eoFill: true))
      case "cursor":
        let c = color ?? (Theme.isLight ? Theme.text : .white)
        ctx.fill(Self.cursorPath.applying(t), with: .color(c))
      case "grok":
        let c = color ?? (Theme.isLight ? Theme.text : .white)
        ctx.fill(Self.grokPath.applying(t), with: .color(c), style: FillStyle(eoFill: true))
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
