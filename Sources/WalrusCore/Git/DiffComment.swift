import Foundation

// MARK: - Review comments for the composer

/// Text blocks the diff viewer puts in a composer: a `path:line` reference, the quoted diff in a
/// fence, then the comment. Nothing here sends a message.
package enum DiffComment {
  /// Minified or generated lines would swamp the composer.
  static let maxLineChars = 400
  static let maxHunkLines = 200

  /// `path:42`. A removed line has no number in the new file, so it is marked.
  package static func reference(path: String, row: DiffLine) -> String {
    if let n = row.newNo { return "\(path):\(n)" }
    if let o = row.oldNo { return "\(path):\(o) (removed)" }
    return path
  }

  /// `path:31-42` in the new file (the old file when the hunk only removes).
  package static func reference(path: String, lines: [DiffLine]) -> String {
    let new = lines.compactMap(\.newNo)
    if let lo = new.first, let hi = new.last { return lo == hi ? "\(path):\(lo)" : "\(path):\(lo)-\(hi)" }
    let old = lines.compactMap(\.oldNo)
    if let lo = old.first, let hi = old.last {
      return (lo == hi ? "\(path):\(lo)" : "\(path):\(lo)-\(hi)") + " (removed)"
    }
    return path
  }

  /// As Git prints it.
  package static func text(_ row: DiffLine) -> String {
    switch row.kind {
    case .add: "+" + row.text
    case .del: "-" + row.text
    case .context: " " + row.text
    case .hunk, .note: row.text
    }
  }

  /// What "Copy Hunk" copies.
  package static func hunkText(header: String, lines: [DiffLine]) -> String {
    ([header] + lines.map(text)).joined(separator: "\n")
  }

  package static func line(path: String, row: DiffLine, comment: String) -> String {
    let body = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    return reference(path: path, row: row) + "\n" + fenced([clip(text(row))])
      + (body.isEmpty ? "" : body + "\n")
  }

  /// The question is left for the user to type after it.
  package static func hunk(path: String, header: String, lines: [DiffLine]) -> String {
    var quoted = [header] + lines.prefix(maxHunkLines).map { clip(text($0)) }
    if lines.count > maxHunkLines { quoted.append("… \(lines.count - maxHunkLines) more lines") }
    return reference(path: path, lines: lines) + "\n" + fenced(quoted)
  }

  private static func clip(_ s: String) -> String {
    s.count > maxLineChars ? String(s.prefix(maxLineChars)) + "…" : s
  }

  /// Outgrows any backtick run in the quoted code, so the code can't close it early.
  private static func fenced(_ lines: [String]) -> String {
    let body = lines.joined(separator: "\n")
    let fence = CIFailures.fence(for: body)
    return fence + "diff\n" + body + "\n" + fence + "\n"
  }
}
