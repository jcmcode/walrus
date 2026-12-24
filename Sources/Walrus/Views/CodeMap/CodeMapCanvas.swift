import SwiftUI
import WalrusCore

/// A scope drawn as boxes in columns, users on the left and what they use on the right. Only the
/// strongest lines show until a box is pointed at or selected: every line at once is a tangle.
struct CodeMapCanvas: View {
  let model: CodeMapModel
  /// Gives the map the keyboard, which the search field may have.
  let takeKeys: () -> Void

  /// The map goes on past the right edge.
  @State private var hasMore = false

  private static let boxHeight: CGFloat = 46
  private static let rowGap: CGFloat = 12
  private static let bottom: CGFloat = 26
  /// Room for "Used by" and "Uses" over the outside columns.
  private static let top: CGFloat = 50

  var body: some View {
    GeometryReader { proxy in
      let widths = widths(proxy.size)
      let size = contentSize(widths)
      let fit = widths.fit
      let scale = model.zoom ?? fit
      ScrollView([.horizontal, .vertical]) {
        drawing(size, widths)
          .frame(width: size.width, height: size.height, alignment: .topLeading)
          .scaleEffect(scale, anchor: .topLeading)
          .frame(width: size.width * scale, height: size.height * scale, alignment: .topLeading)
          .background { CodeMapReveal(request: reveal, box: reveal == nil ? .zero : scaled(frame(model.selected ?? 0, widths), scale)) }
          .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
          .contentShape(Rectangle())
          .onTapGesture {
            model.selected = nil
            takeKeys()
          }
          // Only whether, not how far: scrolling must not draw the map again.
          .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Self.space)).maxX > proxy.size.width + widths.margin * scale } action: { hasMore = $0 }
      }
      .coordinateSpace(name: Self.space)
      .overlay(alignment: .topTrailing) { if hasMore { more } }
      .onChange(of: model.revision) { model.hovered = nil }
      .overlay(alignment: .bottomTrailing) { zoomControl(scale, fit: fit).padding(12) }
    }
  }

  private func zoomControl(_ scale: CGFloat, fit: CGFloat) -> some View {
    HStack(spacing: 0) {
      ChromeIconButton(symbol: "minus", help: "Zoom out", size: 24, iconSize: 10.5) { model.zoom = max(0.4, scale - 0.15) }
        .accessibilityLabel("Zoom out")
      Button { model.zoom = nil } label: {
        Text("\(Int((scale * 100).rounded()))%").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textDim)
          .frame(width: 40, height: 24).contentShape(Rectangle())
      }
      .buttonStyle(.plain).help("Fit the window's width")
      .accessibilityLabel("Zoom to fit").accessibilityValue("\(Int((scale * 100).rounded())) percent")
      ChromeIconButton(symbol: "plus", help: "Zoom in", size: 24, iconSize: 10.5) { model.zoom = min(1.6, scale + 0.15) }
        .accessibilityLabel("Zoom in")
    }
    .padding(2)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border, lineWidth: 1) }
  }

  private static let space = "code-map"

  private var reveal: Int? { model.revealed != nil && model.revealed == model.selected ? model.reveals : nil }

  private func scaled(_ r: CGRect, _ by: CGFloat) -> CGRect { CGRect(x: r.minX * by, y: r.minY * by, width: r.width * by, height: r.height * by) }

  /// The edge fades, and says what is past it, so lines don't seem to lead nowhere.
  private var more: some View {
    ZStack(alignment: .topTrailing) {
      LinearGradient(colors: [Theme.bg.opacity(0), Theme.bg], startPoint: .leading, endPoint: .trailing).frame(width: 56)
      HStack(spacing: 4) {
        Text(model.scope.nodes.contains { $0.side == .after } ? "Uses" : "More").font(Theme.ui(11.5, .semibold))
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
      }
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 8).frame(height: 24)
      .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border, lineWidth: 1) }
      .padding(8)
    }
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("More to the right")
  }

  // MARK: Places

  /// Follows the room there is, not the zoom: zooming in must not move the boxes about.
  private func widths(_ viewport: CGSize) -> CodeMapWidths {
    let w = CodeMapWidths(columns: columns, viewport: viewport.width)
    // A scroll bar that is always there takes its strip from a narrow map, and the last column
    // would lose its edge to it.
    guard w.isNarrow, NSScroller.preferredScrollerStyle == .legacy, contentSize(w).height * w.fit > viewport.height else { return w }
    return CodeMapWidths(columns: columns, viewport: viewport.width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
  }
  private var columns: Int { max(model.layout.columns, model.layout.apart.isEmpty ? 1 : apartColumns) }

  private var apartColumns: Int { max(3, model.layout.columns) }
  private var mapHeight: CGFloat {
    Self.top + CGFloat(model.layout.rows) * (Self.boxHeight + Self.rowGap)
  }

  private func contentSize(_ w: CodeMapWidths) -> CGSize {
    let apartRows = (model.layout.apart.count + apartColumns - 1) / apartColumns
    return CGSize(
      width: w.content, height: mapHeight + (apartRows == 0 ? 0 : 44 + CGFloat(apartRows) * (Self.boxHeight + Self.rowGap)) + Self.bottom)
  }

  private func x(_ column: Int, _ w: CodeMapWidths) -> CGFloat { w.margin + CGFloat(column) * (w.box + w.gap) }

  private func frame(_ node: Int, _ w: CodeMapWidths) -> CGRect {
    let size = CGSize(width: w.box, height: Self.boxHeight)
    if let spot = model.layout.spots[node] {
      return CGRect(origin: CGPoint(x: x(spot.column, w), y: Self.top + spot.row * (Self.boxHeight + Self.rowGap)), size: size)
    }
    let n = model.layout.apart.firstIndex(of: node) ?? 0
    return CGRect(
      origin: CGPoint(x: x(n % apartColumns, w), y: mapHeight + 34 + CGFloat(n / apartColumns) * (Self.boxHeight + Self.rowGap)), size: size)
  }

  /// For checks: a box in the scroll view's content, which is centered when it is smaller than
  /// the view.
  func rect(_ node: Int, in viewport: CGSize) -> CGRect {
    let w = widths(viewport), size = contentSize(w), scale = model.zoom ?? w.fit
    return scaled(frame(node, w), scale)
      .offsetBy(dx: max(0, viewport.width - size.width * scale) / 2, dy: max(0, viewport.height - size.height * scale) / 2)
  }

  func center(_ node: Int, in viewport: CGSize) -> CGPoint {
    let box = rect(node, in: viewport)
    return CGPoint(x: box.midX, y: box.midY)
  }

  // MARK: Drawing

  private func drawing(_ size: CGSize, _ w: CodeMapWidths) -> some View {
    let lit = model.hovered ?? model.selected
    let near = lit.map(model.neighbors) ?? []
    let revision = model.revision
    return ZStack(alignment: .topLeading) {
      lines(lit, w)
      heading("Used by", column: model.scope.nodes.contains { $0.side == .before } ? 0 : nil, more: model.scope.hiddenBefore, w)
      heading("Uses", column: model.scope.nodes.contains { $0.side == .after } ? model.layout.columns - 1 : nil, more: model.scope.hiddenAfter, w)
      if !model.layout.apart.isEmpty {
        Text(model.layout.spots.isEmpty ? "No connections found here" : "Not connected to anything here")
          .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
          .offset(x: w.margin, y: mapHeight + 10)
      }
      ForEach(model.scope.nodes) { node in
        let place = frame(node.id, w)
        CodeMapBox(
          node: node, selected: model.selected == node.id, dimmed: lit != nil && !near.contains(node.id), narrow: w.isNarrow
        )
        .frame(width: place.width, height: place.height)
        .contentShape(Rectangle())
        .onHover { inside in if inside { model.hovered = node.id } else if model.hovered == node.id { model.hovered = nil } }
        // Both end on the second click, and by then the first may have changed the screen: this
        // box's number would then select another one there.
        .gesture(TapGesture(count: 2).onEnded { open(node) })
        .simultaneousGesture(
          TapGesture().onEnded {
            guard model.revision == revision, model.place == model.trail.last else { return }
            model.selected = node.id
            takeKeys()
          })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(model.selected == node.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(connection(node))
        .accessibilityAction { model.selected = node.id }
        .accessibilityAction(named: "Look Inside") { open(node) }
        .offset(x: place.minX, y: place.minY)
      }
    }
  }

  private func connection(_ node: CodeMapScope.Node) -> String {
    switch node.side {
    case .before: "Outside, uses this"
    case .after: "Outside, used by this"
    case .inside: model.layout.spots[node.id] == nil ? "Not connected" : ""
    }
  }

  private func open(_ node: CodeMapScope.Node) {
    model.hovered = nil
    model.go(to: node.place)
  }

  @ViewBuilder private func heading(_ title: String, column: Int?, more: Int, _ w: CodeMapWidths) -> some View {
    if let column {
      HStack(spacing: 6) {
        Text(title).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.textDim)
        if more > 0 { Text("and \(more) more").font(Theme.ui(11)).foregroundStyle(Theme.textMuted) }
      }
      .lineLimit(1)
      .frame(width: w.box, alignment: .leading)
      .offset(x: x(column, w), y: 18)
    }
  }

  private func lines(_ lit: Int?, _ w: CodeMapWidths) -> some View {
    let edges = model.scope.edges
    let strongest = Double(edges.map(\.weight).max() ?? 1)
    return Canvas { context, _ in
      for pass in 0...1 {
        for edge in edges {
          let touches = lit != nil && (edge.from == lit || edge.to == lit)
          guard touches == (pass == 1) else { continue }
          // Unlit: only what gives the shape. A member's line says nothing on its own.
          if !touches, !edge.isMain || edge.links.isEmpty { continue }
          let width = edge.links.isEmpty ? 1 : 1 + 3 * log(Double(edge.weight) + 1) / log(strongest + 2)
          let color = !touches ? Theme.borderStrong.opacity(lit == nil ? 1 : 0.35) : edge.from == lit ? Theme.blue : Theme.green
          let (path, tip, back) = curve(edge, w)
          context.stroke(
            path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, dash: edge.links.isEmpty ? [2, 4] : []))
          var arrow = Path()
          let s: CGFloat = 4 + width / 2, d: CGFloat = back ? 1 : -1
          arrow.move(to: tip)
          arrow.addLine(to: CGPoint(x: tip.x + d * s * 1.5, y: tip.y - s))
          arrow.addLine(to: CGPoint(x: tip.x + d * s * 1.5, y: tip.y + s))
          arrow.closeSubpath()
          context.fill(arrow, with: .color(color))
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// From the user's edge to the used one's. Against the grain (they use each other) it leaves
  /// and arrives on the sides that face, and within a column it bows out to the right.
  private func curve(_ edge: CodeMapScope.Edge, _ w: CodeMapWidths) -> (Path, tip: CGPoint, back: Bool) {
    let a = frame(edge.from, w), b = frame(edge.to, w)
    var path = Path()
    if a.minX == b.minX {
      let from = CGPoint(x: a.maxX, y: a.midY + 7), to = CGPoint(x: b.maxX + 2, y: b.midY - 7)
      let bow = min(w.gap * 0.8, 24 + abs(a.midY - b.midY) * 0.12)
      path.move(to: from)
      path.addCurve(to: to, control1: CGPoint(x: from.x + bow, y: from.y), control2: CGPoint(x: to.x + bow, y: to.y))
      return (path, to, true)
    }
    let back = a.minX > b.minX
    let from = CGPoint(x: back ? a.minX : a.maxX, y: a.midY + (back ? 8 : 0))
    let to = CGPoint(x: back ? b.maxX + 2 : b.minX - 2, y: b.midY + (back ? 8 : 0))
    let reach = (to.x - from.x) * 0.5
    path.move(to: from)
    path.addCurve(to: to, control1: CGPoint(x: from.x + reach, y: from.y), control2: CGPoint(x: to.x - reach, y: to.y))
    return (path, to, back)
  }
}

/// One box: a folder, a file, a type or a function.
struct CodeMapBox: View {
  let node: CodeMapScope.Node
  let selected: Bool
  let dimmed: Bool
  /// Little room: a file goes without its extension, which the icon and the tooltip make up for.
  var narrow = false
  @State private var hover = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    let outside = node.side != .inside
    HStack(spacing: 7) {
      CodeMapIcon(kind: node.kind, word: node.word)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(outside ? Theme.textDim : Theme.text)
          .lineLimit(1).truncationMode(node.word == "section" ? .tail : .middle)
        subtitle.font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(selected ? Theme.selected : hover ? Theme.raised : outside ? Theme.bg : Theme.panel, in: shape)
    .overlay {
      shape.strokeBorder(
        selected ? Theme.accent : Theme.border, style: StrokeStyle(lineWidth: selected ? 1.5 : 1, dash: outside && !selected ? [4, 3] : []))
    }
    .opacity(dimmed ? 0.3 : 1)
    // Opaque under it all, dimmed or not, so no line runs through the names.
    .background(Theme.bg, in: shape)
    .onHover { hover = $0 }
    .help(help)
  }

  private var title: String {
    narrow && node.kind == .file && node.word == "file" ? (node.title as NSString).deletingPathExtension : node.title
  }

  /// Where it is, whole, rather than the end of that and how big it is.
  @ViewBuilder private var subtitle: some View {
    if narrow, let dot = node.subtitle.range(of: " · ") {
      ViewThatFits(in: .horizontal) {
        Text(node.subtitle)
        Text(node.subtitle[..<dot.lowerBound]).truncationMode(.middle)
      }
    } else {
      Text(node.subtitle).truncationMode(.head)
    }
  }

  private var help: String {
    switch node.place {
    case .file(let path): "\(path)\n\(node.size) lines"
    case .area(let path, _), .rest(let path, _): "\(path.isEmpty ? node.title : path)\n\(node.subtitle)"
    default: "\(node.title)\n\(node.subtitle)"
    }
  }
}

/// A kind of box or name.
struct CodeMapIcon: View {
  let kind: CodeSymbolKind?
  var word = ""

  var body: some View {
    Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(color).frame(width: 16)
      .accessibilityHidden(true)
  }

  private var symbol: String {
    switch kind {
    case nil:
      switch word {
      case "loose": "doc.on.doc"
      case "section", "helpers": "square.stack"
      default: "folder"
      }
    case .file: "doc.text"
    case .type: "cube"
    case .extension: "puzzlepiece.extension"
    case .function: "function"
    case .value: "equal.circle"
    }
  }

  private var color: Color {
    switch kind {
    case nil, .file: Theme.textDim
    case .type, .extension: Theme.purple
    case .function: Theme.cyan
    case .value: Theme.amber
    }
  }
}
