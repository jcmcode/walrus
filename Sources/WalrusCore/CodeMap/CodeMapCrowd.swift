import Foundation

/// Fewer boxes for a screen that still has too many after a file's own sections: its constants
/// go in one box, and then functions that stand together in the file. Authors keep what
/// belongs together next to one another, so their order is kept and only cut where the least is
/// torn.
struct CodeMapCrowd {
  /// Few enough to take in at once.
  static let wanted = 24
  /// More than this in one box is a file again.
  static let mostInGroup = 12

  let map: CodeMap
  let all: [CodeMapOutline.Content]
  /// Which boxes use a box, and which use which, by position in `all`.
  private var users: [Set<Int>]
  /// The words in a function's name, and how many names here have each.
  private var words: [Set<String>]
  private var named: [String: Int] = [:]

  init(_ map: CodeMap, _ all: [CodeMapOutline.Content]) {
    self.map = map
    self.all = all
    var boxOf: [Int: Int] = [:]
    for (i, content) in all.enumerated() { for n in content.symbols { boxOf[n] = i } }
    users = all.indices.map { i in
      Set(all[i].symbols.flatMap { map.incoming[$0].compactMap { boxOf[map.links[$0].from] } }).subtracting([i])
    }
    words = all.map { content in Self.lead(content, map).map { Self.words(map.symbols[$0].name) } ?? [] }
    for own in words { for word in own { named[word, default: 0] += 1 } }
  }

  /// `path` is the screen's.
  func boxes(_ path: [String]) -> [CodeMapOutline.Content] {
    var names: [String: Int] = [:]
    func part(_ kind: CodeMapOutline.Part.Kind, _ name: String, _ inside: [CodeMapOutline.Content]) -> CodeMapOutline.Content {
      names[name, default: 0] += 1
      let symbols = inside.flatMap(\.symbols).sorted()
      // The empty name keeps it apart from a section or type of the same name.
      return .part(
        .init(
          kind: kind, name: name, path: path + ["", names[name]! == 1 ? name : "\(name) (\(names[name]!))"], symbols: symbols,
          contents: symbols.map { .symbol($0) }))
    }

    let values = all.indices.filter { if case .symbol(let n) = all[$0] { map.symbols[n].kind == .value } else { false } }
    let folds = values.count > 2
    let left = all.count - (folds ? values.count - 1 : 0)
    let runs = left > CodeMapScope.mostTogether ? runs(besides: left) : []
    let runOf = Dictionary(uniqueKeysWithValues: runs.filter { $0.count > 1 }.map { ($0[0], $0) })
    let inRun = Set(runOf.values.joined())
    var out: [CodeMapOutline.Content] = []
    for i in all.indices {
      if folds, values.contains(i) {
        if i == values[0] { out.append(part(.values, "Constants and variables", values.map { all[$0] })) }
      } else if let run = runOf[i] {
        // It goes by the longest, which is nearly always what the others are there for.
        let leads = run.compactMap { Self.lead(all[$0], map) }
        let first = leads.reduce(leads[0]) { lines($1) > lines($0) ? $1 : $0 }
        out.append(part(.together(first), map.symbols[first].name, run.map { all[$0] }))
      } else if !inRun.contains(i) {
        out.append(all[i])
      }
    }
    return out
  }

  private func lines(_ n: Int) -> Int { map.symbols[n].endLine - map.symbols[n].line }

  /// The function a box is about, or nil when it is something else.
  private static func lead(_ content: CodeMapOutline.Content, _ map: CodeMap) -> Int? {
    switch content {
    case .symbol(let n): map.symbols[n].kind == .function ? n : nil
    case .part(let part): if case .helpers(let n) = part.kind, part.symbols.count <= mostInGroup { n } else { nil }
    }
  }

  // MARK: Neighbors

  /// The functions in their order, cut into runs. How much two must have in common to stay
  /// together is lowered only until there are few enough boxes, so a small edit moves little.
  private func runs(besides left: Int) -> [[Int]] {
    let some = all.indices.filter { Self.lead(all[$0], map) != nil }
    var runs: [[Int]] = []
    for least in [0.25, 0.18, 0.12, 0.08, 0.05, 0.03, 0.01] {
      runs = cut(some, least)
      if left - some.count + runs.count <= Self.wanted { break }
    }
    return runs
  }

  /// The cut that keeps the most in common inside the runs, where every pair costs `least`.
  private func cut(_ some: [Int], _ least: Double) -> [[Int]] {
    var best = [0.0], from = [0]
    for end in 1..<(some.count + 1) {
      var top = -Double.infinity, start = end - 1
      var worth = 0.0, symbols = 0
      for s in stride(from: end - 1, through: max(0, end - Self.mostInGroup), by: -1) {
        symbols += all[some[s]].symbols.count
        // What is in it has to fit on one screen.
        if symbols > CodeMapScope.mostTogether { break }
        for other in s + 1..<max(s + 1, end) { worth += common(some[s], some[other]) - least }
        // One on its own takes a whole box, so it joins a neighbor unless that tears more apart.
        let total = best[s] + worth - (end - s == 1 ? 0.4 : 0)
        if total > top + 1e-9 { (top, start) = (total, s) }
      }
      best.append(top)
      from.append(start)
    }
    var out: [[Int]] = []
    var end = some.count
    while end > 0 {
      out.append(Array(some[from[end]..<end]))
      end = from[end]
    }
    return out.reversed()
  }

  /// How much two functions have to do with each other: one uses the other, or their names
  /// share a word. What everything here uses, or is called, says little.
  private func common(_ a: Int, _ b: Int) -> Double {
    var out = 0.0
    if users[b].contains(a) { out += 1 / Double(users[b].count).squareRoot() }
    if users[a].contains(b) { out += 1 / Double(users[a].count).squareRoot() }
    // Sorted, because adding in another order can give another number.
    for n in words[a].intersection(words[b]).map({ named[$0]! }).sorted() { out += 1 / Double(max(1, n - 1)).squareRoot() }
    return out
  }

  /// `removeQueuedRows`: remove, queued, row.
  static func words(_ name: String) -> Set<String> {
    var out: Set<String> = []
    var word = ""
    func end() {
      if word.count > 3, word.hasSuffix("ies") {
        word = word.dropLast(3) + "y"
      } else if word.count > 3, word.hasSuffix("s"), !["ss", "us", "is"].contains(where: word.hasSuffix) {
        word.removeLast()
      }
      if word.count > 1, !small.contains(word) { out.insert(word) }
      word = ""
    }
    let letters = Array(name)
    for (i, c) in letters.enumerated() {
      guard c.isLetter else {
        end()
        continue
      }
      // `loadURL` and `URLSession`: a run of capitals is one word, but its last starts the next.
      if c.isUppercase, i > 0, !letters[i - 1].isUppercase || (i + 1 < letters.count && letters[i + 1].isLowercase) { end() }
      word += c.lowercased()
    }
    end()
    return out
  }

  private static let small: Set<String> = [
    "an", "the", "of", "in", "on", "to", "for", "with", "from", "by", "if", "is", "has", "and", "or", "at", "as", "it", "its", "not", "no", "can",
    "should", "will", "did", "does", "do", "be", "was", "my", "this", "that", "into", "up", "out", "set", "get", "all", "new", "old", "one", "make",
    "when",
  ]
}
