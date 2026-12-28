import Foundation

/// One change to an editor's text: replace `range` (UTF-16), then select `selection`.
package struct CodeEdit: Equatable {
  package var range: NSRange
  package var replacement: String
  package var selection: NSRange

  package init(range: NSRange, replacement: String, selection: NSRange) {
    self.range = range
    self.replacement = replacement
    self.selection = selection
  }
}

/// Share line offsets across gutter, caret and references using NSString's LF, CR and CRLF
/// boundaries.
package struct LineIndex: Equatable, Sendable {
  /// UTF-16 offset of every line's first character. Never empty.
  package private(set) var starts: [Int] = [0]
  /// Where each line's text stops, before its line ending.
  package private(set) var ends: [Int] = []
  package private(set) var length = 0

  package init(_ text: String = "") {
    var text = text
    text.makeContiguousUTF8()
    var offset = 0
    var afterCR = false
    for unit in text.utf16 {
      offset += 1
      switch unit {
      case 0x0A:
        // The second half of a \r\n: the line starts after it, not between the two.
        if afterCR {
          starts[starts.count - 1] = offset
        } else {
          starts.append(offset)
          ends.append(offset - 1)
        }
        afterCR = false
      case 0x0D:
        starts.append(offset)
        ends.append(offset - 1)
        afterCR = true
      default:
        afterCR = false
      }
    }
    length = offset
    ends.append(offset)
  }

  package var count: Int { starts.count }

  /// The 1-based line holding `offset`.
  package func line(at offset: Int) -> Int {
    var lo = 0, hi = starts.count
    while hi - lo > 1 {
      let mid = (lo + hi) / 2
      if starts[mid] <= offset { lo = mid } else { hi = mid }
    }
    return lo + 1
  }

  /// Lines are 1-based. Exclude a line when the selection ends at its start.
  package func lines(in range: NSRange) -> ClosedRange<Int> {
    let first = line(at: range.location)
    guard range.length > 0 else { return first...first }
    return first...max(first, line(at: NSMaxRange(range) - 1))
  }

  /// The UTF-16 range of 1-based `lines`, line endings included, clamped to the text.
  package func range(ofLines lines: ClosedRange<Int>) -> NSRange {
    let first = min(max(1, lines.lowerBound), count), last = min(max(first, lines.upperBound), count)
    let end = last < count ? starts[last] : length
    return NSRange(location: starts[first - 1], length: end - starts[first - 1])
  }
}

/// Pure text editing transforms returning one undoable `CodeEdit` for AppKit.
package enum CodeEditing {
  /// Parses `42`, `42:10`, `#L42`, `L42`, `#L42C10`, or `file#L42` into a 1-based line and optional column.
  package static func parseLineTarget(_ raw: String) -> (line: Int, column: Int?)? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if let range = s.range(of: "#L", options: .caseInsensitive) {
      s = String(s[range.upperBound...])
      if let sep = s.firstIndex(where: { $0 == "C" || $0 == "c" || $0 == ":" }) {
        let linePart = s[..<sep]
        let colPart = s[s.index(after: sep)...]
        guard let line = Int(linePart), line >= 1 else { return nil }
        if colPart.isEmpty { return (line, nil) }
        guard let col = Int(colPart), col >= 1 else { return nil }
        return (line, col)
      }
      guard let line = Int(s), line >= 1 else { return nil }
      return (line, nil)
    }
    if let first = s.first, first == "L" || first == "l" {
      s.removeFirst()
    }
    let parts = s.split(separator: ":", omittingEmptySubsequences: false)
    guard let line = parts.first.flatMap({ Int($0) }), line >= 1 else { return nil }
    let column: Int?
    if parts.count >= 2, !parts[1].isEmpty {
      guard let parsed = Int(parts[1]), parsed >= 1 else { return nil }
      column = parsed
    } else {
      column = nil
    }
    return (line, column)
  }
  /// Prefer the file's indentation over language defaults.
  package static func indentUnit(of text: String, language: Language) -> String {
    var tabs = 0
    var widths: [Int: Int] = [:]
    var previous = 0
    var seen = 0
    text.enumerateLines { line, stop in
      seen += 1
      if seen > 2_000 { stop = true }
      if line.hasPrefix("\t") { tabs += 1; return }
      let spaces = line.prefix { $0 == " " }.count
      guard spaces < line.count else { return }  // blank
      // Count positive indent steps so odd continuations and comment stars lose to the common width.
      if spaces > previous, [2, 3, 4, 8].contains(spaces - previous) { widths[spaces - previous, default: 0] += 1 }
      previous = spaces
    }
    let steps = widths.values.reduce(0, +)
    if tabs > steps { return "\t" }
    if let best = widths.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }) {
      return String(repeating: " ", count: best.key)
    }
    return language.usesHardTabs ? "\t" : String(repeating: " ", count: language.indentWidth)
  }

  /// The line ending the file uses, so Return doesn't leave a Windows file half converted.
  package static func lineEnding(of text: String) -> String {
    let ns = text as NSString
    let first = ns.range(of: "\n")
    guard first.location != NSNotFound, first.location > 0 else { return "\n" }
    return ns.character(at: first.location - 1) == 0x0D ? "\r\n" : "\n"
  }

  /// Indent after opening brackets or Python colons. Expand paired brackets into a block.
  package static func newline(
    in text: NSString, selection: NSRange, unit: String, ending: String = "\n", language: Language
  ) -> CodeEdit {
    let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
    let before = text.substring(with: NSRange(location: line.location, length: selection.location - line.location))
    let indent = String(before.prefix { $0 == " " || $0 == "\t" })
    let last = before.last { $0 != " " && $0 != "\t" }
    let opens = last.map { "{([".contains($0) || ($0 == ":" && language == .python) } ?? false
    guard opens else { return replacing(selection, with: ending + indent) }
    let deeper = ending + indent + unit
    let end = NSMaxRange(selection)
    if end < text.length, let open = last, let close = pairs[open],
      text.substring(with: NSRange(location: end, length: 1)) == String(close)
    {
      return CodeEdit(
        range: selection, replacement: deeper + ending + indent,
        selection: NSRange(location: selection.location + (deeper as NSString).length, length: 0))
    }
    return replacing(selection, with: deeper)
  }

  private static let pairs: [Character: Character] = ["{": "}", "(": ")", "[": "]"]

  /// Outdent closing brackets on otherwise blank lines. Nil allows normal typing.
  package static func closingBracket(_ typed: String, in text: NSString, selection: NSRange, unit: String) -> CodeEdit? {
    guard selection.length == 0, ["}", ")", "]"].contains(typed) else { return nil }
    let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
    let lead = NSRange(location: line.location, length: selection.location - line.location)
    let before = text.substring(with: lead)
    guard before.hasSuffix(unit), before.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
    return replacing(lead, with: String(before.dropLast(unit.count)) + typed)
  }

  /// Tab with a selection across lines, or ⌘]: every touched line moves in one level.
  package static func indent(in text: NSString, selection: NSRange, unit: String) -> CodeEdit? {
    mapLines(in: text, selection: selection) { $0.isEmpty ? $0 : unit + $0 }
  }

  /// In tab-indented files remove up to a tab width of spaces.
  package static func outdent(in text: NSString, selection: NSRange, unit: String, tabWidth: Int = 4) -> CodeEdit? {
    mapLines(in: text, selection: selection) { line in
      if line.hasPrefix(unit) { return String(line.dropFirst(unit.count)) }
      if line.hasPrefix("\t") { return String(line.dropFirst()) }
      let width = unit == "\t" ? tabWidth : unit.count
      return String(line.dropFirst(min(width, line.prefix { $0 == " " }.count)))
    }
  }

  /// Uncomment only if all touched lines are commented. Unsupported languages return nil.
  package static func toggleComment(in text: NSString, selection: NSRange, language: Language) -> CodeEdit? {
    guard let marks = language.commentMarks else { return nil }
    func body(_ line: String) -> (indent: String, rest: String) {
      let indent = String(line.prefix { $0 == " " || $0 == "\t" })
      return (indent, String(line.dropFirst(indent.count)))
    }
    let touched = lines(in: text, selection: selection).map(\.text)
    let filled = touched.filter { !body($0).rest.isEmpty }
    guard !filled.isEmpty else { return nil }
    let commented = filled.allSatisfy {
      let rest = body($0).rest
      return rest.hasPrefix(marks.open) && (marks.close.isEmpty || rest.hasSuffix(marks.close))
    }
    // The marker goes at the shallowest indent, so a block's shape survives commenting it.
    let shared = filled.map { body($0).indent }.min { $0.count < $1.count } ?? ""
    return mapLines(in: text, selection: selection) { line in
      let (indent, rest) = body(line)
      guard !rest.isEmpty else { return line }
      guard commented else {
        let cut = line.hasPrefix(shared) ? shared : indent
        return cut + marks.open + " " + line.dropFirst(cut.count) + (marks.close.isEmpty ? "" : " " + marks.close)
      }
      var inner = rest.dropFirst(marks.open.count)
      if inner.hasPrefix(" ") { inner = inner.dropFirst() }
      if !marks.close.isEmpty {
        inner = inner.dropLast(marks.close.count)
        if inner.hasSuffix(" ") { inner = inner.dropLast() }
      }
      return indent + inner
    }
  }

  /// ⌥↑ / ⌥↓: swap the touched lines with the one above or below. Nil at the file's edge.
  package static func moveLines(in text: NSString, selection: NSRange, up: Bool) -> CodeEdit? {
    let touched = lines(in: text, selection: selection)
    guard let first = touched.first, let last = touched.last else { return nil }
    let block = NSRange(location: first.start, length: last.end - first.start)
    if up {
      guard first.start > 0 else { return nil }
      let above = text.lineRange(for: NSRange(location: first.start - 1, length: 0))
      let (moved, displaced) = swapped(text.substring(with: above), text.substring(with: block))
      return CodeEdit(
        range: NSUnionRange(above, block), replacement: moved + displaced,
        selection: NSRange(location: selection.location - above.length, length: selection.length))
    }
    // The empty line after a final newline is not a line to swap with.
    guard last.end < text.length else { return nil }
    let below = text.lineRange(for: NSRange(location: last.end, length: 0))
    let (moved, displaced) = swapped(text.substring(with: block), text.substring(with: below))
    let start = selection.location + (moved as NSString).length
    let total = first.start + block.length + below.length
    return CodeEdit(
      range: NSUnionRange(block, below), replacement: moved + displaced,
      selection: NSRange(location: min(start, total), length: min(selection.length, max(0, total - start))))
  }

  /// Swap line endings as needed to preserve a missing final newline without merging lines.
  private static func swapped(_ first: String, _ second: String) -> (String, String) {
    guard second.last?.isNewline != true else { return (second, first) }
    // Only the last one: a blank line above ends in two, and one of them is the blank line.
    let ending = first.last.map { $0.isNewline ? String($0) : "" } ?? ""
    return (second + ending, String(first.dropLast(ending.count)))
  }

  // MARK: Helpers

  private static func replacing(_ range: NSRange, with s: String) -> CodeEdit {
    CodeEdit(
      range: range, replacement: s,
      selection: NSRange(location: range.location + (s as NSString).length, length: 0))
  }

  private struct Line {
    var start: Int
    /// After the line ending.
    var end: Int
    /// Without the line ending.
    var text: String
    var ending: String
  }

  private static func lines(in text: NSString, selection: NSRange) -> [Line] {
    var out: [Line] = []
    // A selection ending at a line's start leaves that line alone (as `LineIndex.lines`).
    let last = selection.length > 0 ? NSMaxRange(selection) - 1 : selection.location
    var at = selection.location
    repeat {
      var start = 0, end = 0, contents = 0
      text.getLineStart(&start, end: &end, contentsEnd: &contents, for: NSRange(location: at, length: 0))
      out.append(Line(
        start: start, end: end, text: text.substring(with: NSRange(location: start, length: contents - start)),
        ending: text.substring(with: NSRange(location: contents, length: end - contents))))
      if end <= at { break }
      at = end
    } while at <= last
    return out
  }

  /// Preserve selection and return nil for no change to avoid empty undo steps.
  private static func mapLines(in text: NSString, selection: NSRange, _ change: (String) -> String) -> CodeEdit? {
    let touched = lines(in: text, selection: selection)
    guard let first = touched.first, let last = touched.last else { return nil }
    let changed = touched.map { change($0.text) }
    guard changed != touched.map(\.text) else { return nil }
    let replacement = zip(changed, touched).map { $0 + $1.ending }.joined()
    let range = NSRange(location: first.start, length: last.end - first.start)
    let delta = (replacement as NSString).length - range.length
    guard selection.length > 0 else {
      let caret = max(first.start, selection.location + delta)
      return CodeEdit(range: range, replacement: replacement, selection: NSRange(location: caret, length: 0))
    }
    // Whole lines stay selected, so pressing the key again acts on the same ones.
    let length = (replacement as NSString).length - (last.ending as NSString).length
    return CodeEdit(range: range, replacement: replacement, selection: NSRange(location: first.start, length: length))
  }
}
