import SwiftUI
import WalrusCore

/// Shared visual palette and geometry constants for the Git Branch Graph.
enum GitGraphStyle {
  static let rowHeight: CGFloat = 46
  /// One line per commit, for the pictures in the review sheet.
  static let compactRowHeight: CGFloat = 28
  static let leftPadding: CGFloat = 18
  static let rightPadding: CGFloat = 14

  /// Lane spacing compresses slightly when many branches are simultaneously active.
  static func laneSpacing(for laneCount: Int) -> CGFloat {
    if laneCount <= 5 { return 20 }
    if laneCount <= 8 { return 16 }
    return laneCount <= 12 ? 12 : 9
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

/// Geometry and drawing shared by the two layers of `GitGraphCanvas` and the review sheet's
/// before and after pictures.
struct GitGraphPainter {
  let graph: GitGraphData
  let spacing: CGFloat
  let height: CGFloat
  let rowH: CGFloat
  let leftPad = GitGraphStyle.leftPadding
  let bgColor: Color
  let selectedBgColor: Color
  let selectedRingColor: Color
  let headRingColor: Color
  /// `laneColor` cycles six offshoot colors after the spine, so indices 0...6 cover every lane.
  let palette: [Color]
  /// Rows of commits a rebase leaves behind, drawn as dashed grey outlines.
  let ghosts: Set<Int>
  let ghostColor: Color

  @MainActor init(
    graph: GitGraphData, rowHeight: CGFloat = GitGraphStyle.rowHeight, ghosts: Set<Int> = [], background: Color? = nil
  ) {
    self.graph = graph
    self.ghosts = ghosts
    rowH = rowHeight
    ghostColor = Theme.textMuted
    spacing = GitGraphStyle.laneSpacing(for: graph.laneCount)
    height = CGFloat(graph.nodes.count) * rowHeight
    bgColor = background ?? Theme.bg
    selectedBgColor = Theme.selected
    selectedRingColor = Theme.accent
    palette = (0...6).map { GitGraphStyle.laneColor($0) }
    headRingColor = graph.isDetachedHead ? Theme.amber : Theme.accent
  }

  func colorFor(_ idx: Int) -> Color { idx == 0 ? palette[0] : palette[1 + (idx - 1) % 6] }
  func x(_ lane: Int) -> CGFloat { leftPad + CGFloat(lane) * spacing }
  func y(_ row: Int) -> CGFloat { CGFloat(row) * rowH + rowH / 2 }
  func circle(_ center: CGPoint, _ r: CGFloat) -> Path {
    Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
  }

  /// A faint line from each branch's latest commit to its name, which can be a dozen lanes away.
  func drawGuides(showRemotes: Bool, _ ctx: GraphicsContext) {
    let end = GitGraphStyle.railWidth(for: graph.laneCount) - 6
    for node in graph.nodes where node.commit.refs.contains(where: { $0.kind != .tag && (showRemotes || $0.kind != .remote) }) {
      var path = Path()
      path.move(to: CGPoint(x: x(node.lane), y: y(node.row)))
      path.addLine(to: CGPoint(x: end, y: y(node.row)))
      ctx.stroke(path, with: .color(colorFor(node.colorIndex).opacity(0.45)), lineWidth: 1)
    }
  }

  /// One line with its commits, drawn over the dimmed graph.
  func drawLine(_ line: Int, _ ctx: GraphicsContext) {
    let edges = graph.edges(ofLine: line)
    drawEdges(edges, ctx)
    // The commits it forked from and merged into too: they are where the line leads.
    let ends = Set(edges.flatMap { $0.isTruncated ? [$0.fromRow] : [$0.fromRow, $0.toRow] })
    for node in graph.nodes where node.colorIndex == line || ends.contains(node.row) {
      drawNode(node, selected: false, ctx)
    }
  }

  /// `graph.edges` comes sorted: offshoots first, main spine on top.
  func drawEdges(_ edges: [GitGraphEdge], _ ctx: GraphicsContext) {
    let height = self.height
    for edge in edges {
      let p1 = CGPoint(x: x(edge.fromLane), y: y(edge.fromRow))
      let ghost = ghosts.contains(edge.fromRow)
      let color = ghost ? ghostColor : colorFor(edge.colorIndex)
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
        with: .color(color.opacity(ghost ? 0.6 : isMainSpineEdge ? 0.92 : 0.82)),
        style: StrokeStyle(
          lineWidth: ghost ? 1.5 : strokeWidth, lineCap: .round, lineJoin: .round, dash: ghost ? [2, 4] : [])
      )
    }
  }

  /// One commit node. A selected node is drawn again over the static layer: its opaque
  /// background disc covers the unselected dot underneath.
  func drawNode(_ node: GitGraphNode, selected isSelected: Bool, _ ctx: GraphicsContext) {
    let center = CGPoint(x: x(node.lane), y: y(node.row))
    let color = colorFor(node.colorIndex)
    let isHead = node.commit.isHead
    let isMerge = node.commit.isMerge
    let rowBg = isSelected ? selectedBgColor : bgColor

    if ghosts.contains(node.row) {
      let ring = circle(center, 4.5)
      ctx.fill(circle(center, 6.5), with: .color(rowBg))
      ctx.stroke(ring, with: .color(ghostColor), style: StrokeStyle(lineWidth: 1.3, dash: [2.4, 2]))
      return
    }

    // Subtle selection halo
    if isSelected {
      let haloR: CGFloat = isHead ? 10.5 : 9.0
      let halo = circle(center, haloR)
      ctx.fill(halo, with: .color(selectedRingColor.opacity(0.16)))
      ctx.stroke(halo, with: .color(selectedRingColor.opacity(0.75)), lineWidth: 1.25)
    }

    // HEAD double-ring indicator in the branch's own lane color (amber when detached)
    let activeHeadColor = graph.isDetachedHead ? headRingColor : color
    if isHead {
      let outer = circle(center, 8)
      ctx.fill(outer, with: .color(rowBg))
      ctx.stroke(outer, with: .color(activeHeadColor), lineWidth: 2.0)
    }

    let baseR: CGFloat = node.isOnMainSpine ? 5.2 : 4.5
    if !isHead { ctx.fill(circle(center, baseR + 1.6), with: .color(rowBg)) }
    let dot = circle(center, baseR)

    if isMerge {
      // Hollow ring with a small center pip visually signals a merge commit.
      ctx.fill(dot, with: .color(rowBg))
      ctx.stroke(dot, with: .color(color), lineWidth: 2.2)
      ctx.fill(circle(center, 1.8), with: .color(color))
    } else {
      ctx.fill(dot, with: .color(isHead ? activeHeadColor : color))
    }
  }
}

/// High-DPI vector canvas that draws the vertical `main` spine, offshoot rails, smooth
/// cubic Bézier fork/merge curves, and commit nodes aligned row-for-row with the commit list.
///
/// Two layers, so a selection change redraws one line and not the whole graph: the static
/// layer (every edge and node) only redraws when the graph or theme changes. It is dimmed, so
/// the selected commit's line can be followed from where it forked to where it merged.
struct GitGraphCanvas: View {
  let graph: GitGraphData
  let selectedHash: String?
  var showRemotes = true

  /// Read in `body`, so a theme switch reaches the equatable static layer as a new key.
  @MainActor static var themeKey: Int {
    var hasher = Hasher()
    hasher.combine(Theme.palette.colorCacheKey)
    hasher.combine(ThemeState.shared.accent)
    return hasher.finalize()
  }

  var body: some View {
    let width = GitGraphStyle.railWidth(for: graph.laneCount)
    let height = max(CGFloat(graph.nodes.count) * GitGraphStyle.rowHeight, 1)
    let selected = selectedHash.flatMap { hash in graph.nodes.first { $0.commit.hash == hash } }

    ZStack(alignment: .topLeading) {
      GitGraphStaticLayer(graph: graph, showRemotes: showRemotes, themeKey: Self.themeKey).equatable()
        .opacity(selected == nil || graph.laneCount == 1 ? 1 : 0.42)
      if let selected {
        GitGraphLineLayer(graph: graph, line: selected.colorIndex, themeKey: Self.themeKey).equatable()
        GitGraphSelectionLayer(graph: graph, node: selected, themeKey: Self.themeKey).equatable()
      }
    }
    .frame(width: width, height: height)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Git commit graph with \(graph.nodes.count) commits across \(graph.laneCount) lanes")
  }
}

/// Every edge and every node, unselected. Equatable so a selection change in the parent never
/// re-runs the draw closure.
private struct GitGraphStaticLayer: View, Equatable {
  let graph: GitGraphData
  let showRemotes: Bool
  let themeKey: Int

  var body: some View {
    let painter = GitGraphPainter(graph: graph)
    Canvas { ctx, _ in
      painter.drawGuides(showRemotes: showRemotes, ctx)
      painter.drawEdges(graph.edges, ctx)
      for node in graph.nodes { painter.drawNode(node, selected: false, ctx) }
    }
    .frame(width: GitGraphStyle.railWidth(for: graph.laneCount), height: max(painter.height, 1))
  }
}

/// One line at full strength. Equatable, so stepping along a line or moving the pointer down it
/// doesn't draw it again.
private struct GitGraphLineLayer: View, Equatable {
  let graph: GitGraphData
  let line: Int
  let themeKey: Int

  var body: some View {
    let painter = GitGraphPainter(graph: graph)
    Canvas { ctx, _ in painter.drawLine(line, ctx) }
      .frame(width: GitGraphStyle.railWidth(for: graph.laneCount), height: max(painter.height, 1))
  }
}

/// The selected node alone (halo and selected-row background), over its line.
private struct GitGraphSelectionLayer: View, Equatable {
  let graph: GitGraphData
  let node: GitGraphNode
  let themeKey: Int

  var body: some View {
    let painter = GitGraphPainter(graph: graph)
    Canvas { ctx, _ in painter.drawNode(node, selected: true, ctx) }
      .frame(width: GitGraphStyle.railWidth(for: graph.laneCount), height: max(painter.height, 1))
  }
}

/// Names the line under the pointer and lights it up, so a line passing through can be told
/// without scrolling to its end. Holds its own state: moving the pointer never redraws the rows.
struct GitGraphRailHover: View {
  let graph: GitGraphData
  let selected: GitGraphNode?
  /// A click on a commit's row selects it; one on a passing line goes to that line's top commit.
  let onSelect: (GitGraphNode) -> Void
  let onFollow: (GitGraphNode) -> Void
  @State private var spot: Spot?

  struct Spot: Equatable {
    let line: Int
    let row: Int
    let lane: Int
  }

  /// `spot` is where a snapshot puts the pointer.
  init(
    graph: GitGraphData, selected: GitGraphNode?, spot: Spot? = nil, onSelect: @escaping (GitGraphNode) -> Void,
    onFollow: @escaping (GitGraphNode) -> Void
  ) {
    self.graph = graph
    self.selected = selected
    self.onSelect = onSelect
    self.onFollow = onFollow
    _spot = State(initialValue: spot)
  }

  var body: some View {
    let width = GitGraphStyle.railWidth(for: graph.laneCount)
    let height = max(CGFloat(graph.nodes.count) * GitGraphStyle.rowHeight, 1)
    ZStack(alignment: .topLeading) {
      if let spot, graph.nodes.indices.contains(spot.row) {
        let painter = GitGraphPainter(graph: graph)
        Group {
          GitGraphLineLayer(graph: graph, line: spot.line, themeKey: GitGraphCanvas.themeKey).equatable()
          // Again on top, or the line would paint over its halo.
          if let selected {
            GitGraphSelectionLayer(graph: graph, node: selected, themeKey: GitGraphCanvas.themeKey).equatable()
          }
        }
        .allowsHitTesting(false)
        label(spot)
          .offset(x: painter.x(spot.lane) + 12, y: painter.y(spot.row) - 11)
          .allowsHitTesting(false)
      }
    }
    .frame(width: width, height: height, alignment: .topLeading)
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      var next: Spot?
      if case .active(let point) = phase { next = find(point) }
      if next != spot { spot = next }
    }
    // Neither a new graph nor a scroll tells the pointer it is now over something else.
    .onChange(of: graph) { spot = nil }
    .onTapGesture { point in
      let row = Int(point.y / GitGraphStyle.rowHeight)
      guard graph.nodes.indices.contains(row) else { return }
      if let hit = find(point), hit.lane != graph.nodes[row].lane,
        let tip = graph.branchTip(ofLine: hit.line, atRow: row) {
        spot = nil
        onFollow(tip)
      } else {
        onSelect(graph.nodes[row])
      }
    }
    .accessibilityHidden(true)
  }

  private func find(_ point: CGPoint) -> Spot? {
    let spacing = GitGraphStyle.laneSpacing(for: graph.laneCount)
    var lane = Int(((point.x - GitGraphStyle.leftPadding) / spacing).rounded())
    let row = Int(point.y / GitGraphStyle.rowHeight)
    // A commit's dot is wider than a tight lane, and all of it belongs to the commit.
    if graph.nodes.indices.contains(row) {
      let node = graph.nodes[row]
      let dot = CGPoint(
        x: GitGraphStyle.leftPadding + CGFloat(node.lane) * spacing, y: (CGFloat(row) + 0.5) * GitGraphStyle.rowHeight)
      if hypot(point.x - dot.x, point.y - dot.y) <= (node.commit.isHead ? 9 : 6.5) { lane = node.lane }
    }
    guard lane >= 0, lane < graph.laneCount, let line = graph.line(atRow: row, lane: lane) else { return nil }
    return Spot(line: line, row: row, lane: lane)
  }

  private func label(_ spot: Spot) -> some View {
    // The name at this height: a branch on top of another shares its line.
    let near = graph.nodes.last { $0.colorIndex == spot.line && $0.row <= spot.row }
      ?? graph.nodes.first { $0.colorIndex == spot.line }
    return Text((near?.lineName ?? "Unnamed branch").middleTruncated(to: 32))
      .font(Theme.mono(11, .medium)).foregroundStyle(Theme.text)
      .lineLimit(1).fixedSize()
      .padding(.horizontal, 7).frame(height: 22)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .overlay {
        RoundedRectangle(cornerRadius: Theme.radiusSmall)
          .strokeBorder(GitGraphStyle.laneColor(spot.line).opacity(0.7), lineWidth: 1)
      }
  }
}
