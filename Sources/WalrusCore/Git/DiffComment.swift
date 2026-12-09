import Foundation

// MARK: - Review comments for the composer

/// Text blocks the diff viewer puts in a thread's composer: a line the user commented on, or
/// a hunk to ask about. They are plain text any agent can read: a `path:line` reference, the
/// quoted diff in a fence, then the comment. Nothing here sends a message.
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

  /// `path:31-42` for the lines a hunk covers in the new file (the old file when it only removes).
  package static func reference(path: String, lines: [DiffLine]) -> String {
    let new = lines.compactMap(\.newNo)
    if let lo = new.first, let hi = new.last { return lo == hi ? "\(path):\(lo)" : "\(path):\(lo)-\(hi)" }
    let old = lines.compactMap(\.oldNo)
    if let lo = old.first, let hi = old.last {
      return (lo == hi ? "\(path):\(lo)" : "\(path):\(lo)-\(hi)") + " (removed)"
    }
    return path
  }

  /// One diff line as Git prints it.
  package static func text(_ row: DiffLine) -> String {
    switch row.kind {
    case .add: "+" + row.text
    case .del: "-" + row.text
    case .context: " " + row.text
    case .hunk, .note: row.text
    }
  }

  /// A hunk as unified diff text (what "Copy Hunk" copies), whole.
  package static func hunkText(header: String, lines: [DiffLine]) -> String {
    ([header] + lines.map(text)).joined(separator: "\n")
  }

  /// The block for a comment on one line.
  package static func line(path: String, row: DiffLine, comment: String) -> String {
    let body = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    return reference(path: path, row: row) + "\n" + fenced([clip(text(row))])
      + (body.isEmpty ? "" : body + "\n")
  }

  /// The block for asking about a hunk. The question is left for the user to type after it.
  package static func hunk(path: String, header: String, lines: [DiffLine]) -> String {
    var quoted = [header] + lines.prefix(maxHunkLines).map { clip(text($0)) }
    if lines.count > maxHunkLines { quoted.append("… \(lines.count - maxHunkLines) more lines") }
    return reference(path: path, lines: lines) + "\n" + fenced(quoted)
  }

  /// What to insert so a block starts on its own line after whatever is already in the draft.
  package static func insertion(_ block: String, afterDraft draft: String) -> String {
    draft.isEmpty || draft.hasSuffix("\n") ? block : "\n" + block
  }

  private static func clip(_ s: String) -> String {
    s.count > maxLineChars ? String(s.prefix(maxLineChars)) + "…" : s
  }

  /// The fence outgrows any backtick run in the quoted code, so the code can't close it early.
  private static func fenced(_ lines: [String]) -> String {
    var longest = 0, run = 0
    for ch in lines.joined(separator: "\n") {
      run = ch == "`" ? run + 1 : 0
      longest = max(longest, run)
    }
    let fence = String(repeating: "`", count: max(3, longest + 1))
    return fence + "diff\n" + lines.joined(separator: "\n") + "\n" + fence + "\n"
  }
}
