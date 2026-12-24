import Foundation

/// Somewhere on the map, by name, so it is still found after the files are read again.
package enum CodeMapPlace: Hashable, Sendable {
  /// A folder and all in it, or (`loose`) only the files directly in it. The root is "".
  case area(String, loose: Bool)
  /// A folder without the subfolders that have a box of their own beside it.
  case rest(String, besides: [String])
  case file(String)
  /// A function, type or constant: its file, its title and which one of that title it is.
  case symbol(file: String, title: String, number: Int)

  package static let root = CodeMapPlace.area("", loose: false)
}

/// What one screen of the map shows: what is inside a place, how that is connected, and what
/// outside it uses it (before) or is used by it (after).
package struct CodeMapScope: Sendable {
  package enum Side: Sendable { case inside, before, after }

  package struct Node: Sendable, Identifiable {
    package var id: Int
    package var place: CodeMapPlace
    package var side: Side
    package var title: String
    package var subtitle: String
    package var kind: CodeSymbolKind?
    package var word: String
    /// Files for an area, lines for the rest.
    package var size: Int
  }

  package struct Edge: Sendable {
    package var from: Int
    package var to: Int
    /// The links it stands for. Empty for a type and a member nothing else in the file uses.
    package var links: [Int]
    /// How many places in the code.
    package var weight: Int
    /// Among the strongest of either end: enough of them to see the shape without the rest.
    package var isMain = false
  }

  package var nodes: [Node] = []
  package var edges: [Edge] = []
  /// Left out to keep the screen readable.
  package var hiddenInside = 0
  package var hiddenBefore = 0
  package var hiddenAfter = 0

  package init() {}

  package static let mostInside = 45
  package static let mostOutside = 12
}

extension CodeMap {
  // MARK: Places

  package func place(ofFile file: Int) -> CodeMapPlace { .file(files[file].path) }

  package func place(of symbol: Int) -> CodeMapPlace {
    let file = files[symbols[symbol].file], title = title(symbol)
    let number = (file.symbols.lowerBound..<symbol).lazy.filter { self.symbols[$0].name == self.symbols[symbol].name && self.title($0) == title }.count
    return .symbol(file: file.path, title: title, number: number)
  }

  package func file(at path: String) -> Int? {
    // In path order, as they were read.
    var low = 0, high = files.count
    while low < high {
      let mid = (low + high) / 2
      if files[mid].path < path { low = mid + 1 } else { high = mid }
    }
    return low < files.count && files[low].path == path ? low : nil
  }

  package func symbol(at place: CodeMapPlace) -> Int? {
    guard case .symbol(let path, let title, let number) = place, let file = file(at: path) else { return nil }
    let named = files[file].symbols.filter { self.title($0) == title }
    // Not another of the same name: what was here is gone.
    return named.count > number ? named[number] : nil
  }

  /// The code a file runs by itself, or the file when it has none.
  package func placeOfTopLevel(_ symbol: Int) -> CodeMapPlace {
    symbols[symbol].kind == .file && outgoing[symbol].isEmpty ? place(ofFile: symbols[symbol].file) : place(of: symbol)
  }

  /// Whether a place still exists: a file can go between two readings.
  package func has(_ place: CodeMapPlace) -> Bool {
    switch place {
    case .symbol: symbol(at: place) != nil
    default: place == .root || !files(at: place, tests: true).isEmpty
    }
  }

  /// The files at a place, a function's being the one it is in.
  func files(at place: CodeMapPlace, tests: Bool) -> [Int] {
    switch place {
    case .file(let path), .symbol(let path, _, _): return file(at: path).map { [$0] } ?? []
    case .area(let area, let loose):
      return files.indices.filter { n in
        guard tests || !files[n].isTest else { return false }
        if loose { return files[n].folder == area }
        return area.isEmpty || files[n].path.hasPrefix(area + "/")
      }
    case .rest(let area, let besides):
      return files(at: .area(area, loose: false), tests: tests).filter { n in !besides.contains { files[n].path.hasPrefix($0 + "/") } }
    }
  }

  /// Whether to show tests at a place. Somewhere with nothing else, leaving them out would leave
  /// a blank screen.
  func showsTests(_ place: CodeMapPlace, _ asked: Bool) -> Bool {
    asked || files(at: place, tests: true).allSatisfy { files[$0].isTest }
  }

  // MARK: Areas

  struct Area: Sendable {
    var path: String
    var loose = false
    /// Subfolders left out of `files`, because they have their own box.
    var besides: [String] = []
    var files: [Int]

    var place: CodeMapPlace { besides.isEmpty ? .area(path, loose: loose) : .rest(path, besides: besides) }
  }

  /// A folder's parts: its subfolders, past any that hold only one other, and its own files.
  private func parts(of area: Area) -> [Area] {
    guard !area.loose else { return [area] }
    var path = area.path
    while true {
      var folders: [String: [Int]] = [:]
      var own: [Int] = []
      for n in area.files {
        let rest = path.isEmpty ? files[n].path[...] : files[n].path.dropFirst(path.count + 1)
        if let slash = rest.firstIndex(of: "/") { folders[String(rest[..<slash]), default: []].append(n) } else { own.append(n) }
      }
      if folders.count == 1, own.isEmpty, let only = folders.first {
        path = path.isEmpty ? only.key : path + "/" + only.key
        continue
      }
      var out = folders.sorted { $0.key < $1.key }.map { Area(path: path.isEmpty ? $0.key : path + "/" + $0.key, files: $0.value) }
      if !own.isEmpty { out.append(Area(path: path, loose: true, files: own)) }
      return out
    }
  }

  /// The parts of the code worth a box each. The top folders alone say little ("Sources",
  /// "Tests"), so the biggest are opened until there are enough boxes to show a shape.
  func areas(tests: Bool) -> [Area] { tests ? testAreas : plainAreas }

  func findAreas(tests: Bool, enough: Int = 12, most: Int = 20) -> [Area] {
    let all = files(at: .root, tests: tests)
    var areas = parts(of: Area(path: "", files: all))
    var whole: Set<String> = []
    while areas.count < most {
      let biggest = areas.enumerated().filter { !$0.element.loose && !whole.contains($0.element.path) }.max { $0.element.files.count < $1.element.files.count }
      guard let (at, area) = biggest, area.files.count >= max(6, all.count / (areas.count < enough ? 14 : 5)) else { break }
      var parts = parts(of: area)
      whole.insert(area.path)
      guard parts.count > 1 else { continue }
      // Too many to open them all: the biggest get a box, and the folder's own stands for the rest.
      let room = min(6, most - areas.count)
      if parts.count > room {
        let own = Set(parts.filter { !$0.loose && $0.files.count > 2 }.sorted { ($1.files.count, $0.path) < ($0.files.count, $1.path) }.prefix(room).map(\.path))
        let rest = parts.filter { $0.loose || !own.contains($0.path) }.flatMap(\.files).sorted()
        parts = parts.filter { !$0.loose && own.contains($0.path) }
        if !rest.isEmpty { parts.append(Area(path: area.path, besides: own.sorted(), files: rest)) }
      }
      areas.replaceSubrange(at...at, with: parts)
    }
    return areas
  }

  // MARK: Scopes

  /// What to show at an area or a file. A function or type has `CodeMapFocus`.
  package func scope(_ place: CodeMapPlace, tests asked: Bool, all: Bool = false) -> CodeMapScope {
    let tests = showsTests(place, asked)
    switch place {
    case .area, .rest: return areaScope(place, tests: tests, all: all)
    case .file(let path): return file(at: path).map { fileScope($0, tests: tests, all: all) } ?? CodeMapScope()
    case .symbol: return CodeMapScope()
    }
  }

  /// What is directly inside an area: smaller ones, and files.
  private func boxes(in place: CodeMapPlace, tests: Bool) -> [Area] {
    let inside = files(at: place, tests: tests)
    func each(_ files: [Int]) -> [Area] { files.map { Area(path: self.files[$0].path, files: [$0]) } }
    if place == .root, inside.count > 30 { return areas(tests: tests) }
    let parts: [Area]
    switch place {
    case .area(let path, let loose): parts = self.parts(of: Area(path: path, loose: loose, files: inside))
    case .rest(let path, _): parts = self.parts(of: Area(path: path, files: inside))
    default: return []
    }
    if inside.count <= 30 || parts.count < 2 { return each(inside) }
    return parts.flatMap { $0.loose || $0.files.count == 1 ? each($0.files) : [$0] }
  }

  private func isFile(_ box: Area) -> Bool { box.files.count == 1 && files[box.files[0]].path == box.path }

  private struct Item {
    var place: CodeMapPlace
    var title: String
    var subtitle: String
    var kind: CodeSymbolKind?
    var word: String
    var size: Int
  }

  private func item(_ area: Area) -> Item {
    let word = area.loose ? "loose" : area.besides.isEmpty ? "area" : "rest"
    let size = area.besides.isEmpty ? count(area.files.count) : area.files.count == 1 ? "1 other file" : "\(area.files.count) other files"
    let parent = (area.path as NSString).deletingLastPathComponent
    return Item(
      place: area.place, title: area.path.isEmpty ? "Top folder" : (area.path as NSString).lastPathComponent,
      subtitle: (parent.isEmpty ? "" : parent + " · ") + size, word: word, size: area.files.count)
  }

  private func item(file n: Int, under folder: String = "") -> Item {
    let own = files[n].folder
    let shown = !folder.isEmpty && (own == folder || own.hasPrefix(folder + "/")) ? String(own.dropFirst(folder.count + 1)) : own
    return Item(
      place: .file(files[n].path), title: files[n].name, subtitle: (shown.isEmpty ? "" : shown + " · ") + "\(files[n].lines) lines", kind: .file,
      word: "file", size: files[n].lines)
  }

  private func count(_ files: Int) -> String { files == 1 ? "1 file" : "\(files) files" }

  private func areaScope(_ place: CodeMapPlace, tests: Bool, all: Bool) -> CodeMapScope {
    let folder = switch place {
    case .area(let path, _), .rest(let path, _): path
    default: ""
    }
    var items: [Item] = []
    var itemOf = [Int?](repeating: nil, count: files.count)
    func add(_ item: Item, _ members: [Int]) {
      for n in members { itemOf[n] = items.count }
      items.append(item)
    }
    for box in boxes(in: place, tests: tests) { add(isFile(box) ? item(file: box.files[0], under: folder) : item(box), box.files) }
    // Outside, the same boxes as the whole map's, so they are recognized.
    let insideCount = items.count
    if place != .root {
      let own = Set(files(at: place, tests: tests))
      for area in areas(tests: tests) {
        let rest = area.files.filter { !own.contains($0) }
        guard !rest.isEmpty else { continue }
        var shown = item(area)
        if rest.count < area.files.count {
          shown.subtitle = item(Area(path: area.path, loose: area.loose, besides: [""], files: rest)).subtitle
          shown.size = rest.count
        }
        add(shown, rest)
      }
    }
    return scope(items, inside: insideCount, tests: tests, all: all) { itemOf[self.symbols[$0].file] }
  }

  private func fileScope(_ file: Int, tests: Bool, all: Bool) -> CodeMapScope {
    var items: [Item] = []
    var itemOf: [Int: Int] = [:]
    for n in files[file].symbols {
      let s = symbols[n]
      let member = s.parent.map { symbols[$0].kind != .file } ?? false
      // A property is part of its type's box; there are too many, and they connect to little.
      if s.kind == .value, member {
        itemOf[n] = s.parent.flatMap { itemOf[$0] }
        continue
      }
      if s.kind == .file, outgoing[n].isEmpty { continue }
      itemOf[n] = items.count
      let owner = member ? symbols[s.parent!].name : ""
      items.append(
        Item(
          place: s.kind == .file ? .symbol(file: files[file].path, title: s.name, number: 0) : place(of: n),
          title: s.kind == .file ? "Top-level code" : s.name, subtitle: owner.isEmpty ? s.word : owner, kind: s.kind, word: s.word,
          size: s.endLine - s.line + 1))
    }
    let insideCount = items.count
    var outside: [Int: Int] = [:]
    for n in files[file].symbols {
      for l in outgoing[n] + incoming[n] {
        let other = symbols[links[l].from == n ? links[l].to : links[l].from].file
        guard other != file, outside[other] == nil, tests || !files[other].isTest else { continue }
        outside[other] = items.count
        items.append(item(file: other))
      }
    }
    var scope = scope(items, inside: insideCount, tests: tests, all: all, ownFile: true) { n in
      self.symbols[n].file == file ? itemOf[n] : outside[self.symbols[n].file]
    }
    // A type leads to the members nothing else here uses: the ways into it.
    var nodeOf: [Int: Int] = [:]
    for node in scope.nodes where node.side == .inside {
      if let n = symbol(at: node.place) { nodeOf[n] = node.id }
    }
    let used = Set(scope.edges.filter { scope.nodes[$0.from].side == .inside && $0.from != $0.to }.map(\.to))
    for (n, node) in nodeOf.sorted(by: { $0.key < $1.key }) where !used.contains(node) {
      if let parent = symbols[n].parent.flatMap({ nodeOf[$0] }) {
        scope.edges.append(.init(from: parent, to: node, links: [], weight: 0))
      }
    }
    return scope
  }

  private func scope(_ items: [Item], inside: Int, tests: Bool, all: Bool, ownFile: Bool = false, of itemOf: (Int) -> Int?) -> CodeMapScope {
    struct Pair: Hashable {
      var from: Int
      var to: Int
    }
    var pairs: [Pair: (links: [Int], weight: Int)] = [:]
    for (n, link) in links.enumerated() {
      guard let a = itemOf(link.from), let b = itemOf(link.to), a != b, a < inside || b < inside else { continue }
      // Among a file's own functions the calls are the story. Which of its types each one names
      // or reads would bury them, and is on that function's own screen.
      if ownFile, a < inside, b < inside, link.role != .calls, link.role != .makes, link.role != .inherits,
        symbols[link.to].kind != .function, items[b].kind != .value
      { continue }
      if !tests, files[symbols[link.from].file].isTest || files[symbols[link.to].file].isTest { continue }
      pairs[Pair(from: a, to: b), default: ([], 0)].links.append(n)
      pairs[Pair(from: a, to: b)]!.weight += link.lines.count
    }
    var scope = CodeMapScope()
    var strength = [Int](repeating: 0, count: items.count)
    var into = strength, outOf = strength
    for (pair, value) in pairs {
      if pair.from < inside { strength[pair.from] += value.weight }
      if pair.to < inside { strength[pair.to] += value.weight }
    }
    var shown = Array(0..<inside)
    if !all, inside > CodeMapScope.mostInside {
      shown = shown.sorted { (strength[$1], $0) < (strength[$0], $1) }.prefix(CodeMapScope.mostInside).sorted()
      scope.hiddenInside = inside - shown.count
    }
    // Only what a box on screen is connected to, or it would stand there with no line.
    let isShown = Set(shown)
    for (pair, value) in pairs {
      if pair.from >= inside, isShown.contains(pair.to) { outOf[pair.from] += value.weight }
      if pair.to >= inside, isShown.contains(pair.from) { into[pair.to] += value.weight }
    }

    var nodeOf: [Int: Int] = [:], before: [Int: Int] = [:], after: [Int: Int] = [:]
    func node(_ item: Int, _ side: CodeMapScope.Side) -> Int {
      let i = items[item]
      scope.nodes.append(
        .init(id: scope.nodes.count, place: i.place, side: side, title: i.title, subtitle: i.subtitle, kind: i.kind, word: i.word, size: i.size))
      return scope.nodes.count - 1
    }
    func strongest(_ range: Range<Int>, _ by: [Int], _ most: Int) -> [Int] {
      Array(range.filter { by[$0] > 0 }.sorted { (by[$1], $0) < (by[$0], $1) }.prefix(most))
    }
    for item in shown { nodeOf[item] = node(item, .inside) }
    let outside = inside..<items.count
    for item in strongest(outside, outOf, CodeMapScope.mostOutside) { before[item] = node(item, .before) }
    for item in strongest(outside, into, CodeMapScope.mostOutside) { after[item] = node(item, .after) }
    scope.hiddenBefore = outside.filter { outOf[$0] > 0 }.count - before.count
    scope.hiddenAfter = outside.filter { into[$0] > 0 }.count - after.count

    for (pair, value) in pairs.sorted(by: { ($0.key.from, $0.key.to) < ($1.key.from, $1.key.to) }) {
      let from = pair.from < inside ? nodeOf[pair.from] : before[pair.from]
      let to = pair.to < inside ? nodeOf[pair.to] : after[pair.to]
      guard let from, let to else { continue }
      scope.edges.append(.init(from: from, to: to, links: value.links, weight: value.weight))
    }
    // Enough lines to see the shape: the strongest each way of every box inside. A file shows
    // all of its own calls, unless there are too many to follow, and leaves what is outside for when a box is chosen.
    var out: [Int: [Int]] = [:], back: [Int: [Int]] = [:]
    for (n, edge) in scope.edges.enumerated() {
      if ownFile, scope.nodes[edge.from].side != .inside || scope.nodes[edge.to].side != .inside { continue }
      out[edge.from, default: []].append(n)
      back[edge.to, default: []].append(n)
    }
    for list in Array(out.values) + Array(back.values) {
      for n in list.sorted(by: { scope.edges[$0].weight > scope.edges[$1].weight }).prefix(1) { scope.edges[n].isMain = true }
    }
    if ownFile {
      let few = scope.edges.count { scope.nodes[$0.from].side == .inside && scope.nodes[$0.to].side == .inside } <= 70
      for n in scope.edges.indices {
        scope.edges[n].isMain = (few || scope.edges[n].isMain) && scope.nodes[scope.edges[n].from].side == .inside && scope.nodes[scope.edges[n].to].side == .inside
      }
    }
    return scope
  }
}

extension CodeMap {
  /// A place and everything it is in, the whole map first: the boxes to open to get there.
  package func trail(to place: CodeMapPlace, tests asked: Bool) -> [CodeMapPlace] {
    if case .symbol(let path, _, _) = place { return trail(to: .file(path), tests: asked) + [place] }
    let tests = showsTests(place, asked)
    guard place != .root, let some = files(at: place, tests: tests).first else { return [.root] }
    var out = [CodeMapPlace.root]
    while out.count < 20, let last = out.last, let box = boxes(in: last, tests: tests).first(where: { $0.files.contains(some) }) {
      let next = isFile(box) ? .file(box.path) : box.place
      guard next != last else { break }
      out.append(next)
      if next == place { return out }
      if isFile(box) { break }
    }
    // A folder no box stands for: under the last one that holds all of it.
    let own = Set(files(at: place, tests: tests))
    return out.filter { $0 == .root || own.isSubset(of: files(at: $0, tests: tests)) } + [place]
  }

  package func name(of place: CodeMapPlace) -> String {
    switch place {
    case .area(let path, _) where path.isEmpty: "Top folder"
    case .area(let path, let loose): (path as NSString).lastPathComponent + (loose ? " files" : "")
    case .rest(let path, _): (path.isEmpty ? "Top folder" : (path as NSString).lastPathComponent) + " (other files)"
    case .file(let path): (path as NSString).lastPathComponent
    case .symbol(let file, let title, _): title == (file as NSString).lastPathComponent ? "Top-level code" : title
    }
  }

  package struct Summary: Sendable {
    package var files = 0
    package var lines = 0
    package var functions = 0
    package var types = 0
    /// What the most other files use, and how many do.
    package var mostUsed: [(symbol: Int, files: Int)] = []
    package init() {}
  }

  package func summary(_ place: CodeMapPlace, tests asked: Bool) -> Summary {
    let tests = showsTests(place, asked)
    let inside = files(at: place, tests: tests)
    var out = Summary()
    var used: [(symbol: Int, files: Int)] = []
    for f in inside {
      out.files += 1
      out.lines += files[f].lines
      for n in files[f].symbols {
        switch symbols[n].kind {
        case .function: out.functions += 1
        case .type: out.types += 1
        default: break
        }
        guard symbols[n].kind != .file else { continue }
        let users = Set(incoming[n].map { symbols[links[$0].from].file }).filter { $0 != f && (tests || !files[$0].isTest) }.count
        if users > 0 { used.append((n, users)) }
      }
    }
    out.mostUsed = Array(used.sorted { ($1.files, $0.symbol) < ($0.files, $1.symbol) }.prefix(7))
    return out
  }
}
