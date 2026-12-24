import Foundation

/// What the user is looking at in the editor, as an agent is told about it.
package struct EditorSelection: Equatable, Sendable {
  /// Relative to the agent's folder when the file is in it, else absolute.
  package var path: String
  /// 1-based. A caret is one line. Nil for a file read as a preview, which has no caret.
  package var lines: ClosedRange<Int>?
  /// The selected lines, or nil when there is only a caret.
  package var text: String?
  /// What exactly was selected, when it is only part of one line: the lines alone wouldn't say
  /// which name on them the question is about.
  package var exact: String?
  package var language: Language
  /// The editor holds edits that aren't on disk, so the agent would read something else.
  package var unsaved: Bool

  package init(
    path: String, lines: ClosedRange<Int>?, text: String?, exact: String? = nil, language: Language, unsaved: Bool = false
  ) {
    self.path = path
    self.lines = lines
    self.text = text
    self.exact = exact.flatMap { Self.quotable($0, in: text) }
    self.language = language
    self.unsaved = unsaved
  }

  private static func quotable(_ picked: String, in line: String?) -> String? {
    let part = picked.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !part.isEmpty, part.count <= 160, !part.contains(where: { $0.isNewline || $0 == "`" }),
      part != line?.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return nil }
    return part
  }

  /// `Foo.swift:12-30`, the same form a diff comment uses (and Walrus links back).
  package var reference: String {
    guard text != nil, let lines else { return path }
    return Self.reference(path, lines)
  }

  package static func reference(_ path: String, _ lines: ClosedRange<Int>) -> String {
    lines.count == 1 ? "\(path):\(lines.lowerBound)" : "\(path):\(lines.lowerBound)-\(lines.upperBound)"
  }
}

/// The text the editor puts in a prompt. Plain text any agent can read, like `DiffComment`.
package enum EditorHandoff {
  /// Past this the agent is told to read the file: the lines are named either way.
  static let maxLines = 200
  static let maxBytes = 16_000

  /// "Ask Agent": the reference, the selected code, then the instruction.
  package static func block(_ s: EditorSelection, instruction: String) -> String {
    let ask = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    let end = ask.isEmpty ? "" : ask + "\n"
    guard let code = quoted(s) else {
      let caret = s.text == nil ? s.lines.map { " (cursor on line \($0.lowerBound))" } ?? "" : ""
      return s.reference + caret + "\n" + end
    }
    return s.reference + (s.exact.map { " (selected `\($0)`)" } ?? "") + "\n" + code + "\n" + end
  }

  private static func quoted(_ s: EditorSelection) -> String? {
    guard var text = s.text else { return nil }
    while text.last?.isNewline == true { text.removeLast() }
    guard !text.isEmpty else { return nil }
    guard (s.lines?.count ?? 0) <= maxLines, text.utf8.count <= maxBytes else { return nil }
    let fence = CIFailures.fence(for: text)
    return fence + (s.language == .plain ? "" : s.language.rawValue) + "\n" + text + "\n" + fence
  }

  private static let contextLabel = "Editor context: "

  /// `prompt` with the open file and lines appended, for the composer's "include what I'm
  /// looking at" switch. The label is on its own last line, so the user sees in the chat
  /// exactly what was added. A slash command is left alone (its arguments are parsed), and
  /// so is a prompt that already carries a context (one that came back unsent).
  package static func adding(_ s: EditorSelection, to prompt: String) -> String {
    let typed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typed.hasPrefix("/"), !typed.isEmpty,
      !prompt.components(separatedBy: .newlines).contains(where: { $0.hasPrefix(contextLabel) })
    else { return prompt }
    var line = contextLabel
    line += s.reference
    if s.text != nil { line += s.exact.map { " (selected `\($0)`)" } ?? " (selected)" } else if let at = s.lines { line += ", cursor on line \(at.lowerBound)" }
    // The agent reads the disk. Lines it can't see there have to come with the prompt.
    if s.unsaved {
      line += ". The editor has unsaved edits to this file"
      if let code = quoted(s) { line += "; the selection there reads:\n" + code }
    }
    return typed + "\n\n" + line
  }
}

/// Where the "Ask Agent" card goes, measured down from the top of the editor.
package enum EditorAskPlacement {
  static let gap: CGFloat = 6
  static let margin: CGFloat = 8

  /// Under the selected lines, over them when there is no room, and at the bottom edge when they
  /// fill the view. Always whole and in view, wherever the code has been scrolled to.
  package static func top(selection: ClosedRange<CGFloat>, card: CGFloat, viewport: CGFloat) -> CGFloat {
    let lowest = viewport - card - margin
    var top = selection.upperBound + gap
    if top > lowest {
      top = selection.lowerBound - card - gap
      if top < margin { top = lowest }
    }
    return max(margin, min(top, lowest))
  }
}

/// Tab titles that tell apart files of the same name, which are common here: the same file
/// is often open from two worktrees.
package enum EditorTabTitle {
  /// One label per path: the file name, with the nearest folder that differs when needed.
  package static func titles(_ paths: [String]) -> [String] {
    let parts = paths.map { ($0 as NSString).pathComponents }
    return parts.enumerated().map { i, own in
      let name = own.last ?? ""
      let twins = parts.enumerated().filter { $0.offset != i && $0.element.last == name && $0.element != own }.map(\.element)
      guard !twins.isEmpty else { return name }
      for back in 2...max(2, own.count) where back <= own.count {
        let folder = own[own.count - back]
        if twins.allSatisfy({ $0.count < back || $0[$0.count - back] != folder }) { return "\(name) · \(folder)" }
      }
      return name
    }
  }
}
