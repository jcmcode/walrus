import Foundation

/// Where each box of a scope goes. Reading left to right follows use: what starts things is on
/// the left, what everything rests on is on the right. The same code always lands in the same
/// place, because nothing here is random or animated into position.
package struct CodeMapLayout: Sendable {
  package struct Spot: Sendable, Equatable {
    package var column: Int
    /// From the top of its column. Not whole when a short column is centered.
    package var row: Double
  }

  package var spots: [Int: Spot] = [:]
  package var columns = 0
  package var rows = 0
  /// Boxes inside that nothing shown connects to, listed apart.
  package var apart: [Int] = []
  /// First and last column of what is inside.
  package var inside: ClosedRange<Int> = 0...0

  package init(_ scope: CodeMapScope, mostRows: Int = 18) {
    let inner = scope.nodes.filter { $0.side == .inside }.map(\.id)
    let before = scope.nodes.filter { $0.side == .before }.map(\.id)
    let after = scope.nodes.filter { $0.side == .after }.map(\.id)
    var joined: Set<Int> = []
    for edge in scope.edges { joined.formUnion([edge.from, edge.to]) }
    let placed = inner.filter(joined.contains)
    apart = inner.filter { !joined.contains($0) }

    let isInside = Set(placed)
    // A type's own members only guide the layout, less than any real use.
    let edges = scope.edges.filter { isInside.contains($0.from) && isInside.contains($0.to) }
      .map { (from: $0.from, to: $0.to, weight: Double($0.weight) + ($0.links.isEmpty ? 0.5 : 0)) }
    // What everything here uses needs a column to itself, or it stands among its users.
    let isGrouped = scope.nodes.contains { $0.side == .inside && ($0.word == "together" || $0.word == "values") }
    let layers = Self.layers(placed, edges, most: 5 - (before.isEmpty ? 0 : 1) - (after.isEmpty ? 0 : 1) + (placed.count > 24 || isGrouped ? 1 : 0))
    let order = Self.untangle(layers, scope.edges.map { ($0.from, $0.to, Double(max(1, $0.weight))) }, before: before, after: after)

    var columns: [[Int]] = []
    if !order.before.isEmpty { columns.append(order.before) }
    let first = columns.count
    let rowsWanted = max(mostRows, Int((Double(placed.count) / 6).rounded(.up)))
    for layer in order.layers {
      // A long column is folded into several, still in order.
      let parts = max(1, (layer.count + rowsWanted - 1) / rowsWanted)
      let size = (layer.count + parts - 1) / parts
      for start in stride(from: 0, to: layer.count, by: max(1, size)) { columns.append(Array(layer[start..<min(layer.count, start + size)])) }
    }
    inside = first...max(first, columns.count - 1)
    if !order.after.isEmpty { columns.append(order.after) }
    self.columns = columns.count
    rows = columns.map(\.count).max() ?? 0
    for (c, column) in columns.enumerated() {
      let top = Double(rows - column.count) / 2
      for (r, node) in column.enumerated() { spots[node] = Spot(column: c, row: top + Double(r)) }
    }
  }

  /// Puts users before what they use. Where two use each other the stronger side decides.
  private static func layers(_ nodes: [Int], _ edges: [(from: Int, to: Int, weight: Double)], most limit: Int) -> [[Int]] {
    guard !nodes.isEmpty else { return [] }
    // Take away what nothing uses from the front, what uses nothing from the back, and when only
    // circles are left, what uses most compared with how much it is used.
    var out: [Int: Double] = [:], into: [Int: Double] = [:]
    var next: [Int: [(Int, Double)]] = [:], previous: [Int: [(Int, Double)]] = [:]
    for e in edges {
      out[e.from, default: 0] += e.weight
      into[e.to, default: 0] += e.weight
      next[e.from, default: []].append((e.to, e.weight))
      previous[e.to, default: []].append((e.from, e.weight))
    }
    var left = Set(nodes)
    var front: [Int] = [], back: [Int] = []
    func take(_ n: Int) {
      left.remove(n)
      for (m, w) in next[n] ?? [] { into[m, default: 0] -= w }
      for (m, w) in previous[n] ?? [] { out[m, default: 0] -= w }
    }
    while !left.isEmpty {
      let waiting = nodes.filter(left.contains)
      if let sink = waiting.last(where: { (out[$0] ?? 0) < 0.01 }) {
        back.append(sink)
        take(sink)
      } else if let source = waiting.first(where: { (into[$0] ?? 0) < 0.01 }) {
        front.append(source)
        take(source)
      } else {
        // Relative, so a box with many links doesn't win only by its size.
        func lead(_ n: Int) -> Double { ((out[n] ?? 0) - (into[n] ?? 0)) / max(1, (out[n] ?? 0) + (into[n] ?? 0)) }
        let n = waiting.max { lead($0) < lead($1) }!
        front.append(n)
        take(n)
      }
    }
    let order = front + back.reversed()
    let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    var depth = [Int: Int]()
    for n in order {
      let users = (previous[n] ?? []).filter { position[$0.0]! < position[n]! }
      depth[n] = (users.map { depth[$0.0]! }.max() ?? -1) + 1
    }
    // What uses something but is used by nothing goes right before it, not at the far left.
    for n in order.reversed() where (previous[n] ?? []).isEmpty {
      if let nearest = (next[n] ?? []).filter({ position[$0.0]! > position[n]! }).map({ depth[$0.0]! }).min() { depth[n] = max(depth[n]!, nearest - 1) }
    }
    // A long chain would make a strip nobody can take in, so neighboring depths share columns,
    // of about the same length: one crowded column has to be folded, and then reads backwards.
    let deepest = depth.values.max() ?? 0
    let most = min(limit, max(3, Int(Double(nodes.count).squareRoot().rounded(.up)) + 1))
    var byDepth = [[Int]](repeating: [], count: deepest + 1)
    for n in order { byDepth[depth[n]!].append(n) }
    guard byDepth.count > most else { return byDepth.filter { !$0.isEmpty } }
    var layers: [[Int]] = [[]]
    var waiting = nodes.count
    for (d, group) in byDepth.enumerated() {
      // What is left, shared among the columns that are left.
      let fair = Double(waiting + layers[layers.count - 1].count) / Double(most - layers.count + 1)
      let overfull = Double(layers[layers.count - 1].count) + Double(group.count) / 2 > fair
      if !layers[layers.count - 1].isEmpty, layers.count < most, overfull || byDepth.count - d <= most - layers.count { layers.append([]) }
      layers[layers.count - 1] += group
      waiting -= group.count
    }
    return layers
  }

  /// Orders each column by where its neighbors are, so fewer lines cross.
  private static func untangle(
    _ layers: [[Int]], _ edges: [(from: Int, to: Int, weight: Double)], before: [Int], after: [Int]
  ) -> (layers: [[Int]], before: [Int], after: [Int]) {
    var columns = [before] + layers + [after]
    var near: [Int: [(Int, Double)]] = [:]
    for e in edges {
      let w = 1 + log(e.weight)
      near[e.from, default: []].append((e.to, w))
      near[e.to, default: []].append((e.from, w))
    }
    var y: [Int: Double] = [:]
    func settle(_ column: [Int]) { for (n, node) in column.enumerated() { y[node] = Double(n) + 0.5 - Double(column.count) / 2 } }
    columns.forEach(settle)
    let members = columns.map { Set($0) }
    for round in 0..<12 {
      let sweep = round % 2 == 0 ? Array(columns.indices) : columns.indices.reversed()
      for c in sweep {
        let own = members[c]
        let wanted = columns[c].map { node -> (Int, Double) in
          let others = (near[node] ?? []).filter { !own.contains($0.0) && y[$0.0] != nil }
          let total = others.reduce(0) { $0 + $1.1 }
          return (node, total > 0 ? others.reduce(0) { $0 + y[$1.0]! * $1.1 } / total : y[node]!)
        }
        columns[c] = wanted.sorted { $0.1 < $1.1 }.map(\.0)
        settle(columns[c])
      }
    }
    return (Array(columns.dropFirst().dropLast()), columns[0], columns[columns.count - 1])
  }
}

/// How wide the boxes and the gaps between them are drawn, and how far out the map is zoomed to
/// fit. With little room the columns give way before the text does.
package struct CodeMapWidths: Sendable, Equatable {
  package var box: Double
  package var gap: Double
  package var margin: Double
  /// The whole map's, before zooming.
  package var content: Double
  package var fit: Double
  package var isNarrow: Bool { box < Self.wide.box }

  private static let wide = (box: 200.0, gap: 50.0, margin: 26.0)
  /// A name still reads: about sixteen letters, and the tooltip has the rest.
  private static let narrow = (box: 144.0, gap: 28.0, margin: 14.0)
  /// Smaller than this the text can't be read, so what doesn't fit is scrolled to.
  package static let smallest = 0.65

  package init(columns: Int, viewport: Double) {
    let n = Double(max(1, columns)), room = viewport - 2
    func total(_ w: (box: Double, gap: Double, margin: Double)) -> Double { n * w.box + (n - 1) * w.gap + 2 * w.margin }
    // From 1080 points on nothing is squeezed, and at 680 as much as is needed. Between, in
    // proportion, so nothing jumps while the window is resized.
    let least = min(1, max(0, (viewport - 680) / 400))
    let fits = (room - total(Self.narrow)) / (total(Self.wide) - total(Self.narrow))
    let s = min(1, max(least, fits))
    func between(_ a: Double, _ b: Double) -> Double { a + (b - a) * s }
    box = between(Self.narrow.box, Self.wide.box)
    gap = between(Self.narrow.gap, Self.wide.gap)
    margin = between(Self.narrow.margin, Self.wide.margin)
    content = n * box + (n - 1) * gap + 2 * margin
    fit = min(1, max(Self.smallest, room / content))
  }
}
