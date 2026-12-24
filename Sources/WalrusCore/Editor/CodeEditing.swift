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

/// Where each line of a text starts, so the gutter, the caret readout and an agent
/// reference can turn an offset into a line number without walking the text again.
/// Lines end where `NSString` says they do (`\n`, `\r`, `\r\n`).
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

  /// The 1-based column of `offset`, in UTF-16 units.
  package func column(at offset: Int) -> Int { offset - starts[line(at: offset) - 1] + 1 }

  /// 1-based lines `range` touches. A selection ending at the start of a line doesn't
  /// include that line: dragging over three whole lines selects three, not four.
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

/// What the editor's keys do to the text. Pure, so the tests cover it: the text view only
/// applies the returned edit (which keeps undo in AppKit's hands).
package enum CodeEditing {
  /// The indent one Tab adds, read from the file itself so an edit matches what is there.
  /// A file that says nothing gets the language's usual width.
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
      // A step in from the line above is one level. Continuation lines and comment stars
      // step by odd amounts, but the real width wins by count.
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

  /// Return: keep the line's indentation, go one level deeper after an opening bracket (or
  /// Python's `:`), and open a block when the caret sits between a pair of brackets.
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

  /// A closing bracket typed on a line holding only indentation steps back one level.
  /// Nil when the character should just be typed.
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

  /// ⇧Tab: every touched line moves out one level, or by what little indentation it has. A line
  /// of spaces in a file of tabs loses as many as a tab is wide.
  package static func outdent(in text: NSString, selection: NSRange, unit: String, tabWidth: Int = 4) -> CodeEdit? {
    mapLines(in: text, selection: selection) { line in
      if line.hasPrefix(unit) { return String(line.dropFirst(unit.count)) }
      if line.hasPrefix("\t") { return String(line.dropFirst()) }
      let width = unit == "\t" ? tabWidth : unit.count
      return String(line.dropFirst(min(width, line.prefix { $0 == " " }.count)))
    }
  }

  /// ⌘/: comment the touched lines, or uncomment them when all of them already are.
  /// Nil for a language without comments (JSON, plain text).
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

  /// `second` then `first`. The file's last line may have no line ending: it takes the
  /// other's, so the two don't run together and the file still ends the way it did.
  private static func swapped(_ first: String, _ second: String) -> (String, String) {
    let tail = String(second.reversed().prefix { $0.isNewline }.reversed())
    guard tail.isEmpty else { return (second, first) }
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

  /// Rewrites the touched lines and keeps the selection on the same text. Nil when nothing
  /// changes, so a no-op key leaves no undo step.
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
