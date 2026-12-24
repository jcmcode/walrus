import Foundation

/// One function, type or constant with everything that touches it. Left and right mean what they
/// do on the map. For a type that is its data flow: where values of it come from, and where
/// they go.
package struct CodeMapFocus: Sendable {
  package struct Entry: Sendable, Identifiable {
    /// The link, unique within a group.
    package var id: Int
    package var symbol: Int
    package var lines: [Int]
    package var certain: Bool
  }

  package struct Group: Sendable, Identifiable {
    package var title: String
    package var entries: [Entry]
    package var id: String { title }
  }

  package var before: [Group] = []
  package var after: [Group] = []
  /// A type's functions and stored values.
  package var members: [Int] = []

  package init(_ map: CodeMap, _ symbol: Int, tests: Bool) {
    // A type written over several extensions is one thing to whoever asks about it.
    let isType = map.symbols[symbol].kind == .type || map.symbols[symbol].kind == .extension
    func shown(_ n: Int) -> Bool { tests || !map.files[map.symbols[n].file].isTest || map.files[map.symbols[symbol].file].isTest }
    func entries(_ links: [Int], _ other: (CodeMap.Link) -> Int, _ pick: (CodeMap.Link) -> Bool) -> [Entry] {
      links.filter { pick(map.links[$0]) && shown(other(map.links[$0])) }
        .map { Entry(id: $0, symbol: other(map.links[$0]), lines: map.links[$0].lines, certain: map.links[$0].certain) }
    }
    func incoming(_ title: String, _ roles: Set<CodeLinkRole>) -> Group {
      Group(title: title, entries: entries(map.incoming[symbol], \.from) { roles.contains($0.role) })
    }
    func outgoing(_ title: String, _ roles: Set<CodeLinkRole>, _ pick: (CodeMap.Symbol) -> Bool = { _ in true }) -> Group {
      Group(title: title, entries: entries(map.outgoing[symbol], \.to) { roles.contains($0.role) && pick(map.symbols[$0.to]) })
    }
    if isType {
      members = map.members(of: symbol)
      before = [incoming("Made by", [.makes]), incoming("Returned by", [.returns]), incoming("Adopted by", [.inherits])]
      after = [
        incoming("Passed into", [.takes]), incoming("Kept in", [.holds]), incoming("Mentioned by", [.uses]),
        outgoing("Builds on", [.inherits]), outgoing("Made of", [.holds]),
      ]
      // What its stored values are made of is part of what it is.
      let held = members.filter { map.symbols[$0].kind == .value }.flatMap { map.outgoing[$0] }.filter { map.links[$0].role == .holds }
      if let last = after.indices.last {
        let known = Set(after[last].entries.map(\.symbol) + [symbol])
        var seen = known
        after[last].entries += entries(held, \.to) { _ in true }.filter { seen.insert($0.symbol).inserted }
      }
    } else if map.symbols[symbol].kind == .function || map.symbols[symbol].kind == .file {
      before = [incoming("Called by", [.calls]), incoming("Referred to by", [.uses]), outgoing("Takes in", [.takes])]
      after = [
        outgoing("Calls", [.calls]), outgoing("Makes", [.makes]), outgoing("Gives back", [.returns]),
        outgoing("Reads or sets", [.uses]) { $0.kind == .value }, outgoing("Also mentions", [.uses]) { $0.kind != .value },
      ]
    } else {
      before = [incoming("Read or set by", [.uses, .calls])]
      after = [outgoing("Is a", [.holds]), outgoing("Set up with", [.calls, .makes, .uses])]
    }
    before.removeAll { $0.entries.isEmpty }
    after.removeAll { $0.entries.isEmpty }
  }
}

extension CodeMap {
  package struct Match: Sendable, Identifiable {
    package var place: CodeMapPlace
    package var title: String
    package var detail: String
    package var kind: CodeSymbolKind
    package var id: CodeMapPlace { place }
  }

  /// Files, types, functions and constants by name, the best first.
  package func matches(_ query: String, limit: Int = 12) -> [Match] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return [] }
    var found: [(score: Int, symbol: Int)] = []
    for n in symbols.indices {
      let name = symbols[n].name.lowercased()
      let score: Int
      if name == q { score = 0 } else if name.hasPrefix(q) { score = 100 } else if name.contains(q) { score = 200 } else if q.contains("."), title(n).lowercased().contains(q) { score = 50 } else { continue }
      let kind: Int
      switch symbols[n].kind {
      case .type: kind = 0
      case .file: kind = 1
      case .function: kind = 2
      case .value: kind = 30
      case .extension: kind = 40
      }
      found.append((score + kind + min(20, name.count / 3) + (files[symbols[n].file].isTest ? 60 : 0) - min(9, incoming[n].count), n))
    }
    return found.sorted { ($0.score, $0.symbol) < ($1.score, $1.symbol) }.prefix(limit).map { hit in
      let s = symbols[hit.symbol], file = files[s.file]
      return Match(place: s.kind == .file ? place(ofFile: s.file) : place(of: hit.symbol), title: title(hit.symbol), detail: s.kind == .file ? file.folder : "\(file.name):\(s.line)", kind: s.kind)
    }
  }
}
