import SwiftUI
import WalrusCore

/// Shared visual palette and geometry constants for the Git Branch Graph.
enum GitGraphStyle {
  static let rowHeight: CGFloat = 46
  static let leftPadding: CGFloat = 18
  static let rightPadding: CGFloat = 14

  /// Lane spacing compresses slightly when many branches are simultaneously active.
  static func laneSpacing(for laneCount: Int) -> CGFloat {
    if laneCount <= 5 { return 20 }
    if laneCount <= 8 { return 16 }
    return 13
  }

  /// Total horizontal width reserved for the graph rail.
  static func railWidth(for laneCount: Int) -> CGFloat {
    let lanes = max(1, laneCount)
    return leftPadding + CGFloat(lanes - 1) * laneSpacing(for: lanes) + rightPadding + 8
  }

  /// Semantic lane color: index 0 is the `main` spine (`Theme.accent`), 1+ cycle through
  /// distinct theme colors so branches stay easy to tell apart in dark and light themes.
  @MainActor static func laneColor(_ index: Int) -> Color {
    if index == 0 { return Theme.accent }
    let palette: [Color] = [Theme.green, Theme.purple, Theme.amber, Theme.cyan, Theme.red, Theme.blue]
    return palette[(index - 1) % palette.count]
  }
}

/// High-DPI vector canvas that draws the vertical `main` spine, offshoot rails, smooth
/// cubic Bézier fork/merge curves, and commit nodes aligned row-for-row with the commit list.
struct GitGraphCanvas: View {
  let graph: GitGraphData
  let selectedHash: String?

  var body: some View {
    let spacing = GitGraphStyle.laneSpacing(for: graph.laneCount)
    let width = GitGraphStyle.railWidth(for: graph.laneCount)
    let height = CGFloat(graph.nodes.count) * GitGraphStyle.rowHeight
    let rowH = GitGraphStyle.rowHeight
    let leftPad = GitGraphStyle.leftPadding

    // Resolve palette colors on MainActor before entering Canvas draw closure.
    let bgColor = Theme.bg
    let selectedBgColor = Theme.selected
    let headRingColor = graph.isDetachedHead ? Theme.amber : Theme.accent
    let selectedRingColor = Theme.accent
    let palette: [Color] = (0...max(graph.laneCount + 8, 12)).map { GitGraphStyle.laneColor($0) }
    let colorFor: (Int) -> Color = { idx in
      if idx == 0 { return palette[0] }
      let offshootCount = 6
      return palette[1 + ((idx - 1) % offshootCount)]
    }

    Canvas { ctx, _ in
      func x(_ lane: Int) -> CGFloat { leftPad + CGFloat(lane) * spacing }
      func y(_ row: Int) -> CGFloat { CGFloat(row) * rowH + rowH / 2 }

      // 1. Draw pre-sorted edges (offshoots first, main spine on top).
      for edge in graph.edges {
        let p1 = CGPoint(x: x(edge.fromLane), y: y(edge.fromRow))
        let color = colorFor(edge.colorIndex)
        let isMainSpineEdge = edge.fromLane == 0 && edge.toLane == 0
        let strokeWidth: CGFloat = isMainSpineEdge ? 2.5 : 2.0

        if edge.isTruncated {
          var stub = Path()
          stub.move(to: p1)
          stub.addLine(to: CGPoint(x: p1.x, y: min(height - 2, p1.y + rowH * 0.45)))
          ctx.stroke(
            stub,
            with: .color(color.opacity(0.55)),
            style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, dash: [3, 3])
          )
          continue
        }

        let p2 = CGPoint(x: x(edge.toLane), y: y(edge.toRow))
        var path = Path()
        path.move(to: p1)

        if edge.fromLane == edge.toLane {
          path.addLine(to: p2)
        } else {
          let rowSpan = edge.toRow - edge.fromRow
          if rowSpan <= 1 {
            // Adjacent rows: smooth monotonic vertical S-curve.
            let midY = (p1.y + p2.y) / 2
            path.addCurve(
              to: p2,
              control1: CGPoint(x: p1.x, y: midY),
              control2: CGPoint(x: p2.x, y: midY)
            )
          } else if edge.isMerge || edge.fromLane < edge.toLane {
            // Merge edge (including a secondary parent curving back inward) or outer branch merge:
            // exit immediately below `fromRow` so the edge doesn't pass through `fromLane`'s
            // own first-parent commits below `fromRow`, then drop vertically along `toLane`.
            let bendEndY = p1.y + rowH * 0.78
            let midY = (p1.y + bendEndY) / 2
            path.addCurve(
              to: CGPoint(x: p2.x, y: bendEndY),
              control1: CGPoint(x: p1.x, y: midY),
              control2: CGPoint(x: p2.x, y: midY)
            )
            path.addLine(to: p2)
          } else {
            // First-parent fork edge (offshoot -> inner lane such as `main`):
            // drop straight down on the branch's own lane, then curve monotonically into the parent.
            let bendStartY = p2.y - rowH * 0.78
            let midY = (bendStartY + p2.y) / 2
            path.addLine(to: CGPoint(x: p1.x, y: bendStartY))
            path.addCurve(
              to: p2,
              control1: CGPoint(x: p1.x, y: midY),
              control2: CGPoint(x: p2.x, y: midY)
            )
          }
        }

        ctx.stroke(
          path,
          with: .color(color.opacity(isMainSpineEdge ? 0.92 : 0.82)),
          style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        )
      }

      // 2. Draw commit nodes on top of edges.
      for node in graph.nodes {
        let center = CGPoint(x: x(node.lane), y: y(node.row))
        let color = colorFor(node.colorIndex)
        let isSelected = node.commit.hash == selectedHash
        let isHead = node.commit.isHead
        let isMerge = node.commit.isMerge
        let rowBg = isSelected ? selectedBgColor : bgColor

        // Subtle selection halo
        if isSelected {
          let haloR: CGFloat = isHead ? 10.5 : 9.0
          let halo = Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2))
          ctx.fill(halo, with: .color(selectedRingColor.opacity(0.16)))
          ctx.stroke(halo, with: .color(selectedRingColor.opacity(0.75)), lineWidth: 1.25)
        }

        // HEAD double-ring indicator in the branch's own lane color (amber when detached)
        let activeHeadColor = graph.isDetachedHead ? headRingColor : color
        if isHead {
          let outerR: CGFloat = 8.0
          let outer = Path(ellipseIn: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2))
          ctx.fill(outer, with: .color(rowBg))
          ctx.stroke(outer, with: .color(activeHeadColor), lineWidth: 2.0)
        }

        let baseR: CGFloat = node.isOnMainSpine ? 5.2 : 4.5
        let cutoutR = baseR + 1.6
        if !isHead {
          let cutout = Path(ellipseIn: CGRect(x: center.x - cutoutR, y: center.y - cutoutR, width: cutoutR * 2, height: cutoutR * 2))
          ctx.fill(cutout, with: .color(rowBg))
        }

        let dotRect = CGRect(x: center.x - baseR, y: center.y - baseR, width: baseR * 2, height: baseR * 2)
        let dot = Path(ellipseIn: dotRect)

        if isMerge {
          // Hollow ring with a small center pip visually signals a merge commit.
          ctx.fill(dot, with: .color(rowBg))
          ctx.stroke(dot, with: .color(color), lineWidth: 2.2)
          let pipR: CGFloat = 1.8
          let pip = Path(ellipseIn: CGRect(x: center.x - pipR, y: center.y - pipR, width: pipR * 2, height: pipR * 2))
          ctx.fill(pip, with: .color(color))
        } else {
          ctx.fill(dot, with: .color(isHead ? activeHeadColor : color))
        }
      }
    }
    .frame(width: width, height: max(height, 1))
    .allowsHitTesting(false)
    .accessibilityLabel("Git commit graph with \(graph.nodes.count) commits across \(graph.laneCount) lanes")
  }
}
