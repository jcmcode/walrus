import SwiftUI
import WalrusCore

enum GitGraphStyle {
  static let rowHeight: CGFloat = 46
  /// Single-line commit height for the review sheet.
  static let compactRowHeight: CGFloat = 28
  static let leftPadding: CGFloat = 18
  static let rightPadding: CGFloat = 14

  static func laneSpacing(for laneCount: Int) -> CGFloat {
    if laneCount <= 5 { return 20 }
    if laneCount <= 8 { return 16 }
    return laneCount <= 12 ? 12 : 9
  }

  static func railWidth(for laneCount: Int) -> CGFloat {
    let lanes = max(1, laneCount)
    return leftPadding + CGFloat(lanes - 1) * laneSpacing(for: lanes) + rightPadding + 8
  }

  /// Index 0 is the `main` spine (`Theme.accent`); 1+ cycle through 6 offshoot colors.
  @MainActor static func laneColor(_ index: Int) -> Color {
    if index == 0 { return Theme.accent }
    let palette: [Color] = [Theme.green, Theme.purple, Theme.amber, Theme.cyan, Theme.red, Theme.blue]
    return palette[(index - 1) % palette.count]
  }
}

/// Shared geometry and drawing for `GitGraphCanvas` and the review sheet.
struct GitGraphPainter {
  let graph: GitGraphData
  let spacing: CGFloat
  let height: CGFloat
  let rowH: CGFloat
  let leftPad: CGFloat
  let bgColor: Color
  let selectedBgColor: Color
  let selectedRingColor: Color
  let headRingColor: Color
  /// Indices 0...6 cover the spine plus all 6 cycled offshoot colors.
  let palette: [Color]
  /// Rebase-replaced commit rows, drawn as dashed outlines.
  let ghosts: Set<Int>
  let ghostColor: Color

  @MainActor init(
    graph: GitGraphData, rowHeight: CGFloat = GitGraphStyle.rowHeight, ghosts: Set<Int> = [],
    laneSpacing: CGFloat? = nil, leftPadding: CGFloat = GitGraphStyle.leftPadding, background: Color? = nil
  ) {
    self.graph = graph
    leftPad = leftPadding
    self.ghosts = ghosts
    rowH = rowHeight
    ghostColor = Theme.textMuted
    spacing = laneSpacing ?? GitGraphStyle.laneSpacing(for: graph.laneCount)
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

  /// Faint horizontal guide from a branch tip to its label across wide rails.
  func drawGuides(showRemotes: Bool, _ ctx: GraphicsContext) {
    let end = GitGraphStyle.railWidth(for: graph.laneCount) - 6
    for node in graph.nodes where node.commit.refs.contains(where: { $0.kind != .tag && (showRemotes || $0.kind != .remote) }) {
      var path = Path()
      path.move(to: CGPoint(x: x(node.lane), y: y(node.row)))
      path.addLine(to: CGPoint(x: end, y: y(node.row)))
      ctx.stroke(path, with: .color(colorFor(node.colorIndex).opacity(0.45)), lineWidth: 1)
    }
  }

  func drawLine(_ line: Int, _ ctx: GraphicsContext) {
    let edges = graph.edges(ofLine: line)
    drawEdges(edges, ctx)
    // Include fork/merge endpoints so the highlighted line connects cleanly.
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
          let midY = (p1.y + p2.y) / 2
          path.addCurve(
            to: p2,
            control1: CGPoint(x: p1.x, y: midY),
            control2: CGPoint(x: p2.x, y: midY)
          )
        } else if edge.isMerge || edge.fromLane < edge.toLane {
          // Exit `fromLane` immediately below `fromRow` so the edge doesn't cross its own
          // first-parent commits, then drop straight along `toLane`.
          let bendEndY = p1.y + rowH * 0.78
          let midY = (p1.y + bendEndY) / 2
          path.addCurve(
            to: CGPoint(x: p2.x, y: bendEndY),
            control1: CGPoint(x: p1.x, y: midY),
            control2: CGPoint(x: p2.x, y: midY)
          )
          path.addLine(to: p2)
        } else {
          // First-parent fork: drop on the branch's lane, then curve into the parent.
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

  /// Selected nodes redraw over the static layer; an opaque disc masks the dot underneath.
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

    if isSelected {
      let haloR: CGFloat = isHead ? 10.5 : 9.0
      let halo = circle(center, haloR)
      ctx.fill(halo, with: .color(selectedRingColor.opacity(0.16)))
      ctx.stroke(halo, with: .color(selectedRingColor.opacity(0.75)), lineWidth: 1.25)
    }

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
      ctx.fill(dot, with: .color(rowBg))
      ctx.stroke(dot, with: .color(color), lineWidth: 2.2)
      ctx.fill(circle(center, 1.8), with: .color(color))
    } else {
      ctx.fill(dot, with: .color(isHead ? activeHeadColor : color))
    }
  }
}

/// Draws the commit graph in two layers so selection changes only redraw the active line
/// and node, not the full static graph.
struct GitGraphCanvas: View {
  let graph: GitGraphData
  let selectedHash: String?
  var showRemotes = true

  /// Read in `body` so theme changes invalidate the equatable static layer.
  @MainActor static var themeKey: Int {
    var hasher = Hasher()
    hasher.combine(Theme.palette.colorCacheKey)
    hasher.combine(ThemeState.shared.accent)
    return hasher.finalize()
  }

  var body: some View {
    let width = GitGraphStyle.railWidth(for: graph.laneCount)
    let height = max(CGFloat(graph.nodes.count) * GitGraphStyle.rowHeight, 1)
    let selected = selectedHash.flatMap(graph.node)

    ZStack(alignment: .topLeading) {
      GitGraphLayer(graph: graph, content: .all(showRemotes: showRemotes), themeKey: Self.themeKey).equatable()
        .opacity(selected == nil || graph.laneCount == 1 ? 1 : 0.42)
      if let selected {
        GitGraphLayer(graph: graph, content: .line(selected.colorIndex), themeKey: Self.themeKey).equatable()
        GitGraphLayer(graph: graph, content: .selection(selected), themeKey: Self.themeKey).equatable()
      }
    }
    .frame(width: width, height: height)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Git commit graph with \(graph.nodes.count) commits across \(graph.laneCount) lanes")
  }
}

/// Equatable canvas layer so unchanged layers skip redrawing on selection changes.
private struct GitGraphLayer: View, Equatable {
  enum Content: Equatable {
    case all(showRemotes: Bool)
    case line(Int)
    case selection(GitGraphNode)
  }

  let graph: GitGraphData
  let content: Content
  let themeKey: Int

  var body: some View {
    let painter = GitGraphPainter(graph: graph)
    Canvas { ctx, _ in
      switch content {
      case .all(let showRemotes):
        painter.drawGuides(showRemotes: showRemotes, ctx)
        painter.drawEdges(graph.edges, ctx)
        for node in graph.nodes { painter.drawNode(node, selected: false, ctx) }
      case .line(let line): painter.drawLine(line, ctx)
      case .selection(let node): painter.drawNode(node, selected: true, ctx)
      }
    }
    .frame(width: GitGraphStyle.railWidth(for: graph.laneCount), height: max(painter.height, 1))
  }
}

/// Highlights and labels the hovered rail; holds its own state so pointer moves don't redraw rows.
struct GitGraphRailHover: View {
  let graph: GitGraphData
  let selected: GitGraphNode?
  /// Click on a commit selects it; click on a passing rail follows to its tip.
  let onSelect: (GitGraphNode) -> Void
  let onFollow: (GitGraphNode) -> Void
  @State private var spot: Spot?

  struct Spot: Equatable {
    let line: Int
    let row: Int
    let lane: Int
  }

  /// `spot` seeds hover state for snapshots.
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
          GitGraphLayer(graph: graph, content: .line(spot.line), themeKey: GitGraphCanvas.themeKey).equatable()
          // Again on top, or the line would paint over its halo.
          if let selected {
            GitGraphLayer(graph: graph, content: .selection(selected), themeKey: GitGraphCanvas.themeKey).equatable()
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
    // A new graph doesn't fire hover exit, so clear stale hover state.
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
