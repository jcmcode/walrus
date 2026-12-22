import Foundation

public struct MarkdownTable: Equatable, Sendable {
  public enum Align: Sendable { case left, center, right }
  public var header: [String]
  public var aligns: [Align]
  public var rows: [[String]]

  /// Parse a GFM table starting at `lines[start]`. Returns the table and the number of
  /// lines consumed, or nil when the lines aren't a table (header row + delimiter row).
  public static func parse(_ lines: [String], start: Int) -> (table: MarkdownTable, consumed: Int)? {
    guard start + 1 < lines.count, lines[start].contains("|") else { return nil }
    let head = cells(lines[start])
    guard head.count >= 1, let aligns = delimiter(lines[start + 1]), aligns.count == head.count
    else { return nil }
    var rows: [[String]] = []
    var i = start + 2
    while i < lines.count {
      let l = lines[i]
      if l.trimmingCharacters(in: .whitespaces).isEmpty || !l.contains("|") { break }
      var c = cells(l)
      if c.count < head.count { c += Array(repeating: "", count: head.count - c.count) }
      rows.append(Array(c.prefix(head.count)))
      i += 1
    }
    return (MarkdownTable(header: head, aligns: aligns, rows: rows), i - start)
  }

  /// Split a row on unescaped pipes (pipes inside `code` spans are kept).
  package static func cells(_ line: String) -> [String] {
    var s = line.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("|") { s.removeFirst() }
    var out: [String] = []
    var cur = ""
    var inCode = false
    var esc = false
    for ch in s {
      // Only `\|` is unescaped here; any other escape stays for the inline parser, which
      // would otherwise see `*x*` and render emphasis the author escaped.
      if esc {
        if ch != "|" { cur.append("\\") }
        cur.append(ch); esc = false; continue
      }
      if ch == "\\" { esc = true; continue }
      if ch == "`" { inCode.toggle() }
      if ch == "|" && !inCode {
        out.append(cur.trimmingCharacters(in: .whitespaces))
        cur = ""
      } else {
        cur.append(ch)
      }
    }
    if esc { cur.append("\\") }
    let last = cur.trimmingCharacters(in: .whitespaces)
    if !last.isEmpty || !s.hasSuffix("|") { out.append(last) }
    return out
  }

  static func delimiter(_ line: String) -> [Align]? {
    let cs = cells(line)
    guard !cs.isEmpty else { return nil }
    var out: [Align] = []
    for c in cs {
      guard c.allSatisfy({ $0 == "-" || $0 == ":" }), c.contains("-") else { return nil }
      let l = c.hasPrefix(":"), r = c.hasSuffix(":")
      out.append(l && r ? .center : r ? .right : .left)
    }
    return out
  }
}
