import Foundation

/// How a file too big for one screen is arranged: by the parts its author gave it (`// MARK:`
/// sections, types, extensions), and where there are none, by functions that only serve another.
/// Each part is a box that opens like a folder does.
package struct CodeMapOutline: Sendable {
  struct Part: Sendable {
    enum Kind: Sendable {
      case section
      /// A type or extension with what is in it.
      case type(Int)
      /// A function with those only it uses.
      case helpers(Int)
      /// Constants and variables of a crowded screen.
      case values
      /// A function with some that stand by it in the file (`CodeMapCrowd`).
      case together(Int)
    }

    var kind: Kind
    var name: String
    /// Names down to this one, each unique among its neighbors: how it is found again.
    var path: [String]
    /// The functions, types and constants in it, in the file's order.
    var symbols: [Int]
    /// What it is made of: parts, and symbols on their own.
    var contents: [Content] = []
  }

  enum Content: Sendable {
    case part(Part)
    case symbol(Int)

    var symbols: [Int] {
      switch self {
      case .part(let part): part.symbols
      case .symbol(let n): [n]
      }
    }
  }

  /// A `// MARK: Name`, `// #region Name` or `#pragma mark`: its line and name.
  struct Mark: Sendable, Equatable {
    var line: Int
    var name: String
  }

  /// By file. Only the ones that need it.
  private(set) var files: [Int: Part] = [:]
  /// The boxes of the screens that had too many, by file and path, and the parts made for them.
  private var crowds: [Int: [[String]: [Content]]] = [:]
  private var made: [Int: [[String]: Part]] = [:]

  package init() {}

  /// `text` is asked for the source of each file that needs arranging. Reads files, so call it
  /// off the main thread.
  package init(_ map: CodeMap, text: (String) -> String?) {
    for f in map.files.indices where map.boxed(in: f).count > CodeMapScope.mostTogether {
      var builder = Builder(map: map, marks: text(map.files[f].path).map(Self.marks) ?? [])
      let whole = builder.file(f)
      files[f] = whole
      var open = [whole]
      while let part = open.popLast() {
        var boxes = boxes(in: part, of: f)
        if boxes.count > CodeMapScope.mostTogether, part.symbols.count > CodeMapScope.mostTogether {
          boxes = CodeMapCrowd(map, boxes).boxes(part.path)
          crowds[f, default: [:]][part.path] = boxes
        }
        for case .part(let inner) in boxes {
          switch inner.kind {
          case .values, .together: made[f, default: [:]][inner.path] = inner
          default: open.append(inner)
          }
        }
      }
    }
  }

  private static let markPrefixes = ["// MARK:", "//MARK:", "// #region", "//#region", "#pragma mark", "#region"]
  private static let markTrim = CharacterSet(charactersIn: " -\t\r")

  static func marks(_ text: String) -> [Mark] {
    var out: [Mark] = []
    for (n, raw) in text.utf8.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
      // Nearly every line stops here, before it is made a string.
      guard let first = raw.first(where: { $0 != 32 && $0 != 9 }), first == 47 || first == 35, raw.count < 200 else { continue }
      var line = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces)
      guard let start = markPrefixes.first(where: line.hasPrefix) else { continue }
      line = line.dropFirst(start.count).trimmingCharacters(in: markTrim)
      if !line.isEmpty { out.append(Mark(line: n + 1, name: line)) }
    }
    return out
  }

  // MARK: Finding

  /// The part at a path, or nil when the file no longer has it.
  func part(_ path: [String], in file: Int) -> Part? {
    guard let whole = files[file] else { return nil }
    if let part = made[file]?[path] { return part }
    func find(_ part: Part) -> Part? {
      if part.path == path { return part }
      for case .part(let inner) in part.contents where path.starts(with: inner.path) {
        if let hit = find(inner) { return hit }
      }
      return nil
    }
    return find(whole)
  }

  /// The boxes to show for a part. One that fits on a screen shows its functions, like a small
  /// file; a bigger one its parts.
  func boxes(in part: Part, of file: Int) -> [Content] {
    if let boxes = crowds[file]?[part.path] { return boxes }
    guard part.symbols.count > CodeMapScope.mostTogether else { return part.symbols.map { .symbol($0) } }
    var out = part.contents
    // A file that is one class says nothing as one box, and a section of one or two is no part.
    func isSmall(_ content: Content) -> Bool {
      if case .part(let p) = content, case .section = p.kind { p.symbols.count <= 2 } else { false }
    }
    func size(_ content: Content) -> Int { if case .part(let p) = content { p.symbols.count } else { 1 } }
    while true {
      let parts = out.indices.filter { if case .part = out[$0] { true } else { false } }
      guard let at = parts.first(where: { isSmall(out[$0]) })
        ?? parts.max(by: { size(out[$0]) < size(out[$1]) }).flatMap({ size(out[$0]) * 3 > part.symbols.count * 2 && out.count < 8 ? $0 : nil }),
        case .part(let inner) = out[at], !inner.contents.isEmpty
      else { return out }
      out.replaceSubrange(at...at, with: inner.contents)
    }
  }

  // MARK: Building

  private struct Builder {
    let map: CodeMap
    let marks: [Mark]

    mutating func file(_ f: Int) -> Part {
      let all = map.boxed(in: f)
      return Part(kind: .section, name: "", path: [], symbols: all, contents: contents(of: map.files[f].symbols.lowerBound, all, path: []))
    }

    private func isType(_ n: Int) -> Bool { map.symbols[n].kind == .type || map.symbols[n].kind == .extension }

    /// What is directly in a type or the file (`owner`), out of `all` that is in it at any depth.
    private func contents(of owner: Int, _ all: [Int], path: [String]) -> [Content] {
      var top: [(n: Int, inside: [Int])] = []
      for n in all where n != owner {
        if let last = top.last, map.symbols[n].line >= map.symbols[last.n].line, map.symbols[n].endLine <= map.symbols[last.n].endLine, isType(last.n) {
          top[top.count - 1].inside.append(n)
        } else {
          top.append((n, []))
        }
      }
      var names: [String: Int] = [:]
      func unique(_ name: String) -> String { Self.uniqueName(name, in: &names) }
      func content(_ item: (n: Int, inside: [Int]), _ path: [String], _ unique: (String) -> String) -> Content {
        guard !item.inside.isEmpty else { return .symbol(item.n) }
        let name = title(item.n), here = path + [unique(name)]
        return .part(
          Part(kind: .type(item.n), name: name, path: here, symbols: [item.n] + item.inside, contents: contents(of: item.n, [item.n] + item.inside, path: here)))
      }

      let from = map.symbols[owner].kind == .file ? 0 : map.symbols[owner].line, to = map.symbols[owner].kind == .file ? Int.max : map.symbols[owner].endLine
      let own = marks.filter { mark in
        mark.line > from && mark.line < to && !top.contains { map.symbols[$0.n].line < mark.line && mark.line < map.symbols[$0.n].endLine }
      }
      var out: [Content] = all.contains(owner) ? [.symbol(owner)] : []
      if own.isEmpty {
        out += top.map { content($0, path, unique) }
        return clustered(out, path: path, unique)
      }
      // Before the first mark is the type itself: what it keeps, how it is made.
      let head = top.filter { map.symbols[$0.n].line < own[0].line }
      let first = out + head.map { content($0, path, unique) }
      let headSymbols = first.flatMap(\.symbols)
      if headSymbols.count > 2, map.symbols[owner].kind != .file {
        let name = map.symbols[owner].name, here = path + [unique(name)]
        out = [.part(Part(kind: .type(owner), name: name, path: here, symbols: headSymbols, contents: clustered(first, path: here, unique)))]
      } else {
        out = first
      }
      for (i, mark) in own.enumerated() {
        let end = i + 1 < own.count ? own[i + 1].line : Int.max
        let inside = top.filter { map.symbols[$0.n].line > mark.line && map.symbols[$0.n].line < end }
        guard !inside.isEmpty else { continue }
        let name = mark.name, here = path + [unique(name)]
        var inner: [String: Int] = [:]
        func uniqueInside(_ name: String) -> String { Self.uniqueName(name, in: &inner) }
        let parts = inside.map { content($0, here, uniqueInside) }
        out.append(.part(Part(kind: .section, name: name, path: here, symbols: parts.flatMap(\.symbols), contents: clustered(parts, path: here, uniqueInside))))
      }
      return out
    }

    private static func uniqueName(_ name: String, in counts: inout [String: Int]) -> String {
      let n = counts[name, default: 0] + 1
      counts[name] = n
      return n == 1 ? name : "\(name) (\(n))"
    }

    /// `AppModel: SubagentHost`: a type's extensions are told apart by what they add.
    private func title(_ n: Int) -> String {
      let s = map.symbols[n]
      guard s.kind == .extension, let colon = s.signature.firstIndex(of: ":") else { return s.name }
      let adds = s.signature[s.signature.index(after: colon)...].prefix { $0 != "{" }.trimmingCharacters(in: .whitespaces)
      return adds.isEmpty ? s.name : "\(s.name): \(adds)"
    }

    /// Too many functions with nothing to tell them apart: those that only one here uses go
    /// in with it, and with them what only they use.
    private func clustered(_ all: [Content], path: [String], _ unique: (String) -> String) -> [Content] {
      guard all.count > CodeMapScope.mostTogether else { return all }
      let alone = all.compactMap { if case .symbol(let n) = $0, map.symbols[n].kind == .function { n } else { nil } }
      let here = Set(alone)
      let users = Dictionary(uniqueKeysWithValues: alone.map { n in (n, Set(map.incoming[n].map { map.links[$0].from })) })
      var clusters = Dictionary(uniqueKeysWithValues: alone.map { ($0, [$0]) })
      var top = Dictionary(uniqueKeysWithValues: alone.map { ($0, $0) })
      var moved = true
      while moved {
        moved = false
        // Backwards, so of a ring the first in the file has the rest.
        for n in alone.reversed() {
          guard let own = clusters[n] else { continue }
          let outside = own.reduce(into: Set<Int>()) { $0.formUnion(users[$1]!) }.subtracting(own)
          guard !outside.isEmpty, outside.isSubset(of: here), Set(outside.map { top[$0]! }).count == 1, let one = outside.first.flatMap({ top[$0] }) else { continue }
          clusters[one]! += own
          clusters[n] = nil
          for m in own { top[m] = one }
          moved = true
        }
      }
      var out: [Content] = []
      for content in all {
        guard case .symbol(let n) = content, here.contains(n) else {
          out.append(content)
          continue
        }
        guard let members = clusters[n]?.sorted(), members.count > 1 else {
          if clusters[top[n]!]!.count == 1 { out.append(content) }
          continue
        }
        let name = map.symbols[n].name
        out.append(.part(Part(kind: .helpers(n), name: name, path: path + [unique(name)], symbols: members, contents: members.map { .symbol($0) })))
      }
      return out
    }
  }
}

extension CodeMap {
  /// What gets a box in a file. A property is part of its type's; there are too many, and they
  /// connect to little.
  func boxed(in file: Int) -> [Int] {
    files[file].symbols.filter { n in
      switch symbols[n].kind {
      case .file: !outgoing[n].isEmpty
      case .value: symbols[n].parent.map { symbols[$0].kind == .file } ?? true
      default: true
      }
    }
  }
}
