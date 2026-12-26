import Foundation

/// The opening line of a fenced code block. A block quoting Markdown opens with a longer fence than
/// the ones inside it, so the closing line has to be at least as long.
public struct MarkdownFence: Equatable, Sendable {
  let mark: Character
  let count: Int
  /// The language, and anything else after the fence.
  public let info: String

  /// Nil when `line` doesn't open a block: "```like this```" is inline code.
  public init?(opening line: some StringProtocol) {
    let line = line.trimmingCharacters(in: .whitespaces)
    guard let mark = line.first, mark == "`" || mark == "~" else { return nil }
    let count = line.prefix { $0 == mark }.count
    let info = line.dropFirst(count).trimmingCharacters(in: .whitespaces)
    guard count >= 3, mark == "~" || !info.contains("`") else { return nil }
    self.mark = mark
    self.count = count
    self.info = info
  }

  public func isClosed(by line: some StringProtocol) -> Bool {
    let line = line.trimmingCharacters(in: .whitespaces)
    return line.count >= count && line.allSatisfy { $0 == mark }
  }
}

public enum MarkdownTable {
  /// The cells of one row. `\|` is a literal bar, in inline code too. With `columns`, extra cells
  /// (usually from an unescaped bar) stay in the last one, so no text disappears.
  public static func cells(_ line: String, columns: Int? = nil) -> [String] {
    var row = line.trimmingCharacters(in: .whitespaces)[...]
    if row.first == "|" { row.removeFirst() }
    var cells: [String] = []
    var cell = ""
    var escaped = false
    for c in row {
      if escaped {
        if c != "|" { cell.append("\\") }
        cell.append(c)
        escaped = false
      } else if c == "\\" {
        escaped = true
      } else if c == "|" {
        cells.append(cell)
        cell = ""
      } else {
        cell.append(c)
      }
    }
    if escaped { cell.append("\\") }
    // The bar that ends the row opens no cell.
    if !cell.isEmpty || cells.isEmpty { cells.append(cell) }
    cells = cells.map { $0.trimmingCharacters(in: .whitespaces) }
    guard let columns, columns > 0, cells.count > columns else { return cells }
    return cells.prefix(columns - 1) + [cells[(columns - 1)...].joined(separator: " | ")]
  }
}

public enum MarkdownLines {
  /// A paragraph's source lines as a Markdown file reads: a line that only wraps joins the next
  /// with a space. Chat keeps its line breaks and doesn't come here.
  public static func joined(_ lines: [String]) -> String {
    guard var out = lines.first else { return "" }
    // Indented code (which the renderer draws as a paragraph) stays as written.
    if out.hasPrefix("    ") || out.hasPrefix("\t") { return lines.joined(separator: "\n") }
    // So does anything with HTML in it, where a line may mean something.
    if lines.contains(where: isHTML) { return lines.joined(separator: "\n") }
    for (previous, line) in zip(lines, lines.dropFirst()) {
      let next = String(line.drop { $0 == " " || $0 == "\t" })
      let backslash = previous.reversed().prefix { $0 == "\\" }.count % 2 == 1
      if backslash || previous.hasSuffix("  ") {
        if backslash, out.hasSuffix("\\") { out.removeLast() }
        out = trimmingEnd(out) + "\n" + next
      } else if standsAlone(previous) || standsAlone(line) {
        out += "\n" + line
      } else {
        out = trimmingEnd(out) + " " + next
      }
    }
    return out
  }

  private static func isHTML(_ line: String) -> Bool {
    line.drop { $0 == " " || $0 == "\t" }.hasPrefix("<") || line.contains("<!--") || line.contains("-->")
  }

  /// What would close the HTML comment or `<pre>` still open after `lines`, nil outside one. Only
  /// a line that starts with the opener begins one, so `<!--` quoted in prose doesn't.
  public static func openHTML(_ closer: String?, after lines: [String]) -> String? {
    var closer = closer
    for line in lines {
      if closer == nil {
        let t = line.drop { $0 == " " || $0 == "\t" }.lowercased()
        if t.hasPrefix("<!--") { closer = "-->" } else if t.hasPrefix("<pre") { closer = "</pre>" }
      }
      if let c = closer, line.lowercased().contains(c) { closer = nil }
    }
    return closer
  }

  private static func trimmingEnd(_ s: String) -> String {
    var s = s
    while s.last == " " || s.last == "\t" { s.removeLast() }
    return s
  }

  /// Lines the renderer shows as written, which running into their neighbours would garble: a
  /// `===` heading underline, a `[name]: url` definition and a `[!NOTE]` marker.
  private static func standsAlone(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    if !t.isEmpty, t.allSatisfy({ $0 == "=" }) { return true }
    guard t.hasPrefix("[") else { return false }
    return t.contains("]:") || (t.hasPrefix("[!") && t.hasSuffix("]"))
  }
}
