import Foundation

/// How the lines on screen differ from the committed version: the colored marks in the
/// editor's gutter, and what "Revert" puts back.
package struct LineChange: Equatable, Sendable {
  package enum Kind: Sendable { case added, modified, deleted }
  /// 0-based lines of the new text. Empty for a deletion, which sits before `new.lowerBound`.
  package var new: Range<Int>
  /// 0-based lines of the committed text these replaced. Empty for an addition.
  package var old: Range<Int>

  package var kind: Kind { old.isEmpty ? .added : new.isEmpty ? .deleted : .modified }
  /// The 1-based line the mark is drawn on. A deletion at the end of the file marks the last line.
  package func line(of count: Int) -> Int { min(new.lowerBound + 1, max(1, count)) }

  package init(new: Range<Int>, old: Range<Int>) {
    self.new = new
    self.old = old
  }
}

package enum LineChanges {
  /// Lines with their endings kept: a changed line ending is a change.
  package static func split(_ text: String) -> [Substring.UTF8View.SubSequence] {
    var out: [Substring.UTF8View.SubSequence] = []
    let bytes = Substring(text).utf8
    var start = bytes.startIndex
    // The same endings as `LineIndex`, or Revert would replace other lines than it shows.
    while let end = bytes[start...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
      var next = bytes.index(after: end)
      if bytes[end] == 0x0D, next < bytes.endIndex, bytes[next] == 0x0A { next = bytes.index(after: next) }
      out.append(bytes[start..<next])
      start = next
    }
    if start < bytes.endIndex { out.append(bytes[start...]) }
    return out
  }

  /// The changes from `old` to `new`, top to bottom. Cost stays near linear however different
  /// the two are: `CollectionDifference` is quadratic in the number of changes, so a file an
  /// agent rewrote is first cut at lines that appear once on both sides (as patience diff
  /// does), and a stretch with nothing to cut at is reported as one modified block.
  package static func between(_ old: String, _ new: String) -> [LineChange] {
    var old = old, new = new
    old.makeContiguousUTF8()
    new.makeContiguousUTF8()
    // Lines as small numbers, so comparing two is comparing two integers.
    var ids: [Data: Int] = [:]
    func intern(_ s: String) -> [Int] {
      split(s).map { line in
        let key = Data(line)
        if let id = ids[key] { return id }
        ids[key] = ids.count
        return ids.count - 1
      }
    }
    let a = intern(old), b = intern(new)
    var out: [LineChange] = []
    diff(a, 0..<a.count, b, 0..<b.count, into: &out)
    return out
  }

  /// Myers runs on stretches up to this many lines, old and new together.
  private static let smallStretch = 1_500

  private static func diff(_ a: [Int], _ ra: Range<Int>, _ b: [Int], _ rb: Range<Int>, into out: inout [LineChange]) {
    var (a0, a1, b0, b1) = (ra.lowerBound, ra.upperBound, rb.lowerBound, rb.upperBound)
    while a0 < a1, b0 < b1, a[a0] == b[b0] { a0 += 1; b0 += 1 }
    while a0 < a1, b0 < b1, a[a1 - 1] == b[b1 - 1] { a1 -= 1; b1 -= 1 }
    if a0 == a1 && b0 == b1 { return }
    if a0 == a1 || b0 == b1 { return add(LineChange(new: b0..<b1, old: a0..<a1), to: &out) }
    if (a1 - a0) + (b1 - b0) <= smallStretch { return myers(a, a0..<a1, b, b0..<b1, into: &out) }
    let cuts = anchors(a, a0..<a1, b, b0..<b1)
    guard !cuts.isEmpty else { return add(LineChange(new: b0..<b1, old: a0..<a1), to: &out) }
    for (i, j) in cuts {
      diff(a, a0..<i, b, b0..<j, into: &out)
      (a0, b0) = (i + 1, j + 1)
    }
    diff(a, a0..<a1, b, b0..<b1, into: &out)
  }

  private static func myers(_ a: [Int], _ ra: Range<Int>, _ b: [Int], _ rb: Range<Int>, into out: inout [LineChange]) {
    var removed = Set<Int>(), inserted = Set<Int>()
    for change in b[rb].difference(from: a[ra]) {
      switch change {
      case .remove(let i, _, _): removed.insert(ra.lowerBound + i)
      case .insert(let i, _, _): inserted.insert(rb.lowerBound + i)
      }
    }
    var i = ra.lowerBound, j = rb.lowerBound
    while i < ra.upperBound || j < rb.upperBound {
      let (i0, j0) = (i, j)
      while i < ra.upperBound, removed.contains(i) { i += 1 }
      while j < rb.upperBound, inserted.contains(j) { j += 1 }
      if i > i0 || j > j0 { add(LineChange(new: j0..<j, old: i0..<i), to: &out) }
      if i < ra.upperBound, j < rb.upperBound { i += 1; j += 1 }
    }
  }

  /// Changes that touch are one change: a cut can fall between the two halves of a rewrite.
  private static func add(_ change: LineChange, to out: inout [LineChange]) {
    if let last = out.last, last.new.upperBound == change.new.lowerBound, last.old.upperBound == change.old.lowerBound {
      out[out.count - 1] = LineChange(
        new: last.new.lowerBound..<change.new.upperBound, old: last.old.lowerBound..<change.old.upperBound)
    } else {
      out.append(change)
    }
  }

  /// Lines found once on each side, in the longest order both agree on.
  private static func anchors(_ a: [Int], _ ra: Range<Int>, _ b: [Int], _ rb: Range<Int>) -> [(Int, Int)] {
    func unique(_ x: [Int], _ r: Range<Int>) -> [Int: Int] {
      var at: [Int: Int] = [:], repeated = Set<Int>()
      for i in r { if at.updateValue(i, forKey: x[i]) != nil { repeated.insert(x[i]) } }
      return at.filter { !repeated.contains($0.key) }
    }
    let inB = unique(b, rb)
    let pairs = unique(a, ra).compactMap { id, i in inB[id].map { (i, $0) } }.sorted { $0.0 < $1.0 }
    // Longest increasing run of new positions (patience sorting with back links).
    var tops: [Int] = [], back = [Int](repeating: -1, count: pairs.count)
    for (k, pair) in pairs.enumerated() {
      var lo = 0, hi = tops.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if pairs[tops[mid]].1 < pair.1 { lo = mid + 1 } else { hi = mid }
      }
      if lo > 0 { back[k] = tops[lo - 1] }
      if lo == tops.count { tops.append(k) } else { tops[lo] = k }
    }
    var out: [(Int, Int)] = []
    var k = tops.last ?? -1
    while k >= 0 {
      out.append(pairs[k])
      k = back[k]
    }
    return out.reversed()
  }
}

/// The committed version of one file, for the gutter's marks.
package enum GitFileBase: Equatable, Sendable {
  /// Not in a repository, ignored, or unreadable: no marks at all.
  case none
  /// Tracked by Git's rules but not in HEAD: the whole file is new.
  case new
  case text(String, blob: String)

  /// Reads HEAD's version of `file`. `known` is the blob the caller already holds; when HEAD
  /// still has it the text isn't read again (nil), so asking often is cheap.
  package static func read(_ file: URL, known: String? = nil) -> GitFileBase? {
    // The editor shows what a link points at. Git's copy of the link itself is only a path.
    let file = file.resolvingSymlinksInPath()
    let dir = file.deletingLastPathComponent().path
    let spec = "HEAD:./" + file.lastPathComponent
    func git(_ args: [String]) -> Shell.Result {
      Shell.runBounded(
        ["git", "--no-optional-locks", "-C", dir] + args, timeout: 10,
        maxStdoutBytes: ScratchFile.maxDocumentBytes)
    }
    let blob = git(["rev-parse", "--verify", "--quiet", spec])
    guard blob.ok else {
      guard git(["rev-parse", "--is-inside-work-tree"]).stdout.hasPrefix("true"),
        // check-ignore takes names, not patterns, and refuses --literal-pathspecs. The "./"
        // keeps a name such as `:(top)` from being read as pathspec magic.
        !git(["check-ignore", "--quiet", "--", "./" + file.lastPathComponent]).ok
      else { return GitFileBase.none }
      return .new
    }
    let id = blob.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if id == known { return nil }
    let show = git(["cat-file", "blob", id])
    // A stored LFS pointer isn't the file's text, and would mark every line.
    guard show.ok, !show.stdout.hasPrefix("version https://git-lfs") else { return GitFileBase.none }
    return .text(show.stdout, blob: id)
  }
}
