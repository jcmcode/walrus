import Foundation

/// The questions one click asks about the code on screen. Each is a plain instruction the user
/// could have typed, and shows in the chat as sent.
package enum EditorQuickAsk: String, CaseIterable, Sendable {
  case explain, review, fix, tests

  package var title: String {
    switch self {
    case .explain: "Explain"
    case .review: "Review"
    case .fix: "Fix"
    case .tests: "Write Tests"
    }
  }

  /// About the selected lines, or the whole file.
  package func instruction(selection: Bool) -> String {
    let what = selection ? "this code" : "this file"
    switch self {
    case .explain:
      return "Explain what \(what) does, how it works and what depends on it. \(Self.readOnly)"
    case .review:
      return "Review \(what) for bugs, missed edge cases and anything hard to follow. "
        + "List what you find with line numbers, the most serious first. \(Self.readOnly)"
    case .fix:
      return "Find what is wrong with \(what) and fix it, changing as little as possible. "
        + "Say what the problem was. If nothing is wrong, say so and change nothing."
    case .tests:
      return "Write tests for \(what), the way this project already tests its code, and run them."
    }
  }

  static let readOnly = "Don't change any files."
}

extension EditorHandoff {
  /// A compiler's or language server's complaint about the selected lines.
  package static func explain(problem message: String, isError: Bool) -> String {
    "Explain this \(isError ? "error" : "warning"), what causes it here and how it could be fixed: \(message)\n\(EditorQuickAsk.readOnly)"
  }

  /// `hunk` is `DiffComment.hunk`.
  package static func explain(hunk: String) -> String {
    hunk + "Explain what this change does and why it might have been made. \(EditorQuickAsk.readOnly)\n"
  }

  static let maxNamedFiles = 40

  /// A whole set of changes, named and not quoted: it can be any size, and the agent has git.
  /// `base` is the commit a branch review compares with; nil is the uncommitted work.
  package static func explain(changes files: [GitFileChange], base: BranchBase?) -> String {
    // A partly staged file is listed twice. A line break in a name must not start a line here.
    var seen = Set<String>()
    let names = files.compactMap { file -> String? in
      guard seen.insert(file.path).inserted else { return nil }
      return file.path.components(separatedBy: .controlCharacters).joined(separator: "?")
    }
    var text = base.map {
      "Explain what has changed in this checkout since \($0.label) (`git diff \($0.sha)`), uncommitted work included."
    } ?? "Explain the uncommitted changes in this checkout (`git status`, `git diff HEAD`)."
    text += " Say what they do together, then anything unfinished or risky. \(EditorQuickAsk.readOnly)\n\n"
    text += names.count == 1 ? "Changed file:\n" : "\(names.count) changed files:\n"
    text += names.prefix(maxNamedFiles).map { "- \($0)\n" }.joined()
    if names.count > maxNamedFiles { text += "- and \(names.count - maxNamedFiles) more\n" }
    return text
  }

  // MARK: Handing off

  /// What a new chat is started with: what it should know, then what it should do.
  package static func task(context: String, instruction: String) -> String {
    [context, instruction].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  /// A new task's name in the list: what it is asked to do, else the file it is about.
  package static func taskTitle(instruction: String, file: String) -> String {
    let line = instruction.components(separatedBy: .newlines).lazy
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    guard let line else { return file }
    return line.count > 60 ? String(line.prefix(57)) + "…" : line
  }
}
