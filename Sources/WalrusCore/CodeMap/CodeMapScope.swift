import Foundation

/// Somewhere on the map, by name, so it is still found after the files are read again.
package enum CodeMapPlace: Hashable, Sendable {
  /// A folder and all in it, or (`loose`) only the files directly in it. The root is "".
  case area(String, loose: Bool)
  /// A folder without the subfolders that have a box of their own beside it.
  case rest(String, besides: [String])
  case file(String)
  /// Part of a file too big for one screen (`CodeMapOutline`), by the names down to it.
  case part(file: String, path: [String])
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
  /// A file or part of one with more functions and types than this shows its parts instead.
  static let mostTogether = 30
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
  package func has(_ place: CodeMapPlace, _ outline: CodeMapOutline = .init()) -> Bool {
    switch place {
    case .symbol: symbol(at: place) != nil
    case .part: part(at: place, outline) != nil
    default: place == .root || !files(at: place, tests: true).isEmpty
    }
  }

  func part(at place: CodeMapPlace, _ outline: CodeMapOutline) -> CodeMapOutline.Part? {
    guard case .part(let path, let names) = place else { return nil }
    return file(at: path).flatMap { outline.part(names, in: $0) }
  }

  /// The files at a place, a function's being the one it is in.
  func files(at place: CodeMapPlace, tests: Bool) -> [Int] {
    switch place {
    case .file(let path), .part(let path, _), .symbol(let path, _, _): return file(at: path).map { [$0] } ?? []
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
  package func scope(_ place: CodeMapPlace, _ outline: CodeMapOutline = .init(), tests asked: Bool, all: Bool = false) -> CodeMapScope {
    let tests = showsTests(place, asked)
    switch place {
    case .area, .rest: return areaScope(place, tests: tests, all: all)
    case .file(let path), .part(let path, _): return file(at: path).map { fileScope($0, place, outline, tests: tests, all: all) } ?? CodeMapScope()
    case .symbol: return CodeMapScope()
    }
  }

  /// What is directly inside an area: smaller ones, and files.
  private func boxes(in place: CodeMapPlace, tests: Bool) -> [Area] {
    let inside = files(at: place, tests: tests)
    func each(_ files: [Int]) -> [Area] { files.map { Area(path: self.files[$0].path, files: [$0]) } }
    if place == .root, inside.count > 30 { return areas(tests: tests) }
    if inside.count <= 30 { return each(inside) }
    let parts: [Area]
    switch place {
    case .area(let path, let loose): parts = self.parts(of: Area(path: path, loose: loose, files: inside))
    case .rest(let path, _): parts = self.parts(of: Area(path: path, files: inside))
    default: return []
    }
    if parts.count < 2 { return each(inside) }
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
    let parent = ((area.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    return Item(
      place: area.place, title: area.path.isEmpty ? "Top folder" : (area.path as NSString).lastPathComponent,
      subtitle: (parent.isEmpty ? "" : parent + " · ") + size, word: word, size: area.files.count)
  }

  /// `near` names only the folder it is in: the whole path of an outside file never fits.
  private func item(file n: Int, under folder: String = "", near: Bool = false) -> Item {
    let own = files[n].folder
    let shown = !folder.isEmpty && (own == folder || own.hasPrefix(folder + "/")) ? String(own.dropFirst(folder.count + 1)) : near ? (own as NSString).lastPathComponent : own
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
      for area in areas(tests: tests) {
        let rest = area.files.filter { itemOf[$0] == nil }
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

  /// The functions and types in part of a file, in its order.
  package func symbols(at place: CodeMapPlace, _ outline: CodeMapOutline) -> [Int] { part(at: place, outline)?.symbols ?? [] }

  /// The boxes of a file or a part of one.
  func boxes(in place: CodeMapPlace, _ outline: CodeMapOutline) -> [CodeMapOutline.Content] {
    if let part = part(at: place, outline), let file = files(at: place, tests: true).first { return outline.boxes(in: part, of: file) }
    guard case .file(let path) = place, let file = file(at: path) else { return [] }
    return outline.files[file].map { outline.boxes(in: $0, of: file) } ?? boxed(in: file).map { .symbol($0) }
  }

  private func item(_ content: CodeMapOutline.Content, in file: Int) -> Item {
    switch content {
    case .symbol(let n):
      let s = symbols[n]
      if s.kind == .file {
        return Item(
          place: .symbol(file: files[file].path, title: s.name, number: 0), title: "Top-level code", subtitle: s.word, kind: s.kind, word: s.word,
          size: s.endLine - s.line + 1)
      }
      let owner = s.parent.flatMap { symbols[$0].kind == .file ? nil : symbols[$0].name } ?? ""
      return Item(place: place(of: n), title: s.name, subtitle: owner.isEmpty ? s.word : owner, kind: s.kind, word: s.word, size: s.endLine - s.line + 1)
    case .part(let part):
      let functions = part.symbols.count { symbols[$0].kind == .function }
      let types = part.symbols.count { symbols[$0].kind == .type || symbols[$0].kind == .extension }
      let (many, name) = functions > 0 ? (functions, "function") : types > 0 ? (types, "type") : (part.symbols.count, "constant")
      let count = "\(many) \(name)\(many == 1 ? "" : "s")"
      let (word, kind, subtitle): (String, CodeSymbolKind?, String) = switch part.kind {
      case .section: ("section", nil, count)
      case .type(let n): (symbols[n].word, symbols[n].kind, "\(symbols[n].word) · \(count)")
      case .helpers: ("helpers", nil, "and \(part.symbols.count - 1) only it uses")
      case .values: ("values", .value, "\(part.symbols.count) values")
      case .together(let n): ("together", nil, others(than: n, in: part))
      }
      return Item(place: .part(file: files[file].path, path: part.path), title: part.name, subtitle: subtitle, kind: kind, word: word, size: part.symbols.count)
    }
  }

  /// The names it doesn't go by, which say best what else is in it.
  private func others(than n: Int, in part: CodeMapOutline.Part) -> String {
    // Each name once: overloads would only push the rest out of sight.
    var seen: Set<String> = [symbols[n].name]
    let names = part.symbols.map { symbols[$0].name }.filter { seen.insert($0).inserted }
    return names.isEmpty ? "\(part.symbols.count) of this name" : "and " + names.joined(separator: ", ")
  }

  private func fileScope(_ file: Int, _ place: CodeMapPlace, _ outline: CodeMapOutline, tests: Bool, all: Bool) -> CodeMapScope {
    var items: [Item] = []
    var itemOf: [Int: Int] = [:]
    func add(_ contents: [CodeMapOutline.Content]) {
      for content in contents {
        for n in content.symbols { itemOf[n] = items.count }
        items.append(item(content, in: file))
      }
    }
    add(boxes(in: place, outline))
    let insideCount = items.count
    // The rest of the file, in the boxes passed on the way here.
    if case .part(let path, _) = place {
      let levels = trail(to: place, outline, tests: tests).filter { if case .part = $0 { true } else { $0 == .file(path) } }
      for level in levels where level != place {
        add(boxes(in: level, outline).filter { content in content.symbols.allSatisfy { itemOf[$0] == nil } })
      }
    }
    for n in files[file].symbols where symbols[n].kind == .value && itemOf[n] == nil {
      itemOf[n] = symbols[n].parent.flatMap { itemOf[$0] }
    }
    var outside: [Int: Int] = [:]
    for n in files[file].symbols where itemOf[n].map({ $0 < insideCount }) == true {
      for l in outgoing[n] + incoming[n] {
        let other = symbols[links[l].from == n ? links[l].to : links[l].from].file
        guard other != file, outside[other] == nil, tests || !files[other].isTest else { continue }
        outside[other] = items.count
        items.append(item(file: other, near: true))
      }
    }
    var scope = scope(items, inside: insideCount, tests: tests, all: all, ownFile: file) { n in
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

  private func scope(_ items: [Item], inside: Int, tests: Bool, all: Bool, ownFile: Int? = nil, of itemOf: (Int) -> Int?) -> CodeMapScope {
    struct Pair: Hashable {
      var from: Int
      var to: Int
    }
    var pairs: [Pair: (links: [Int], weight: Int)] = [:]
    for (n, link) in links.enumerated() {
      guard let a = itemOf(link.from), let b = itemOf(link.to), a != b, a < inside || b < inside else { continue }
      // Among a file's own functions the calls are the story. Which of its types each one names
      // or reads would bury them, and is on that function's own screen.
      if let ownFile, symbols[link.from].file == ownFile, symbols[link.to].file == ownFile, link.role != .calls, link.role != .makes, link.role != .inherits,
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
    scope.hiddenBefore = outside.count { outOf[$0] > 0 } - before.count
    scope.hiddenAfter = outside.count { into[$0] > 0 } - after.count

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
      if ownFile != nil, scope.nodes[edge.from].side != .inside || scope.nodes[edge.to].side != .inside { continue }
      out[edge.from, default: []].append(n)
      back[edge.to, default: []].append(n)
    }
    for list in Array(out.values) + Array(back.values) {
      if let n = list.max(by: { scope.edges[$0].weight < scope.edges[$1].weight }) { scope.edges[n].isMain = true }
    }
    if ownFile != nil {
      // Parts of a big file nearly all use each other, so theirs are too many much sooner.
      let parts = scope.nodes.contains { if case .part = $0.place { $0.side == .inside } else { false } }
      let few = scope.edges.count { scope.nodes[$0.from].side == .inside && scope.nodes[$0.to].side == .inside } <= (parts ? shown.count * 3 / 2 : 70)
      for n in scope.edges.indices {
        scope.edges[n].isMain = (few || scope.edges[n].isMain) && scope.nodes[scope.edges[n].from].side == .inside && scope.nodes[scope.edges[n].to].side == .inside
      }
    }
    return scope
  }
}

extension CodeMap {
  /// A place and everything it is in, the whole map first: the boxes to open to get there.
  package func trail(to place: CodeMapPlace, _ outline: CodeMapOutline = .init(), tests asked: Bool) -> [CodeMapPlace] {
    switch place {
    case .symbol(let path, _, _): return trail(to: .file(path), tests: asked) + parts(to: symbol(at: place).map { [$0] } ?? [], in: path, outline) + [place]
    case .part(let path, _):
      let parts = parts(to: part(at: place, outline)?.symbols ?? [], in: path, outline)
      return trail(to: .file(path), tests: asked) + (parts.contains(place) ? parts : parts + [place])
    default: break
    }
    let tests = showsTests(place, asked)
    guard place != .root else { return [.root] }
    let inside = files(at: place, tests: tests)
    guard let some = inside.first else { return [.root] }
    var out = [CodeMapPlace.root]
    while out.count < 20, let last = out.last, let box = boxes(in: last, tests: tests).first(where: { $0.files.contains(some) }) {
      let next = isFile(box) ? .file(box.path) : box.place
      guard next != last else { break }
      out.append(next)
      if next == place { return out }
      if isFile(box) { break }
    }
    // A folder no box stands for: under the last one that holds all of it.
    let own = Set(inside)
    return out.filter { $0 == .root || own.isSubset(of: files(at: $0, tests: tests)) } + [place]
  }

  /// The boxes of a big file to open to get to `symbols`, the file itself not among them.
  private func parts(to symbols: [Int], in path: String, _ outline: CodeMapOutline) -> [CodeMapPlace] {
    var out: [CodeMapPlace] = []
    var level = CodeMapPlace.file(path)
    while let first = symbols.first, out.count < 20 {
      let next = boxes(in: level, outline).lazy.compactMap { if case .part(let part) = $0 { part } else { nil } }
        .first { $0.symbols.contains(first) && $0.symbols.count >= symbols.count }
      guard let next, .part(file: path, path: next.path) != level else { break }
      level = .part(file: path, path: next.path)
      out.append(level)
    }
    return out
  }

  package func name(of place: CodeMapPlace) -> String {
    switch place {
    case .area(let path, _) where path.isEmpty: "Top folder"
    case .area(let path, let loose): (path as NSString).lastPathComponent + (loose ? " files" : "")
    case .rest(let path, _): (path.isEmpty ? "Top folder" : (path as NSString).lastPathComponent) + " (other files)"
    case .file(let path): (path as NSString).lastPathComponent
    case .part(_, let path): path.last ?? ""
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

  package func summary(_ place: CodeMapPlace, _ outline: CodeMapOutline = .init(), tests asked: Bool) -> Summary {
    let tests = showsTests(place, asked)
    let inside = files(at: place, tests: tests)
    var out = Summary()
    var used: [(symbol: Int, files: Int)] = []
    let part = part(at: place, outline)
    for f in inside {
      out.files += 1
      out.lines += part.map { lines(of: $0.symbols) } ?? files[f].lines
      for n in part?.symbols ?? Array(files[f].symbols) {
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

  /// Lines of code in some symbols, counting those inside one another once.
  private func lines(of some: [Int]) -> Int {
    let types = Set(some.filter { symbols[$0].kind == .type || symbols[$0].kind == .extension })
    return some.filter { n in !types.contains(n) && symbols[n].kind != .file }.map { symbols[$0].endLine - symbols[$0].line + 1 }.reduce(0, +)
  }
}
