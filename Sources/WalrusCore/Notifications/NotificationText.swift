import Foundation

/// The words a notification carries, for both the system banner and the in-app feed.
/// A banner is plain text of a line or two, so prose (replies, errors) is flattened: markdown
/// markers removed, whitespace collapsed, and capped to a length a banner shows in full.
/// A permission request is the exception: it is quoted literally (`permission`).
package enum NotificationText {
  /// Banners truncate around two lines; longer bodies only cost feed width.
  package static let bodyLimit = 140
  /// Replies can be megabytes. Only their tail is ever looked at.
  private static let scanLimit = 4_000

  // MARK: Bodies

  /// "Claude: Fixed the flaky test…" from the end of the latest reply, or "Claude finished"
  /// when the turn produced no prose (tool-only turns, transcripts not mirrored yet).
  package static func finished(agent: String, items: [ChatItem]) -> String {
    let ending = replyEnding(in: items, maxLength: max(20, bodyLimit - agent.count - 2))
    return ending.isEmpty ? "\(agent) finished" : "\(agent): \(ending)"
  }

  /// What a permission banner says, and whether it says all of it.
  package struct PermissionSummary: Equatable, Sendable {
    package var body: String
    /// The body shows the whole operation exactly: a shell command, taken from the
    /// request's own input, on one line and in full. Only then may Allow Once / Deny sit
    /// beside it: a button must never approve more than the banner shows. Every other
    /// request (edits, fetches, anything whose input can't be read) is not `complete`.
    package var complete: Bool

    package init(body: String, complete: Bool) {
      self.body = body
      self.complete = complete
    }
  }

  /// The shell command an execute request would run, read from the request's input. Never
  /// from its title, which is for display: agents shorten it, and a request without one
  /// gets the placeholder "Tool call". Nil unless the input is an object carrying exactly
  /// one of the known command fields as a string (Claude and Codex `command`, agy
  /// `CommandLine`); an argument list or an unknown shape is not guessed at.
  package static func command(of tool: ToolInfo) -> String? {
    guard tool.kind == "execute", let raw = tool.rawInput, let data = raw.data(using: .utf8),
      let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return nil }
    let found = ["command", "CommandLine", "cmd"].compactMap { input[$0] }
    return found.count == 1 ? found[0] as? String : nil
  }

  /// "Codex wants to run: swift test", so the banner can be answered without opening the
  /// thread; otherwise what the request is called, or "needs your input".
  ///
  /// A command is quoted literally and checked before anything is done to it: no markdown
  /// stripping, no whitespace folding, no trimming, since each can change what a shell
  /// runs (two lines read as one, a backtick substitution vanishing, an escaped trailing
  /// space). One that can't be shown whole on one line is described instead.
  package static func permission(agent: String, permission: PermissionPrompt?, subagent: Bool = false)
    -> PermissionSummary
  {
    let who = subagent ? "\(agent) subagent" : agent
    func described(_ what: String) -> PermissionSummary {
      PermissionSummary(body: "\(who) \(what). Open the thread to review it.", complete: false)
    }
    guard let tool = permission?.tool else {
      return PermissionSummary(body: "\(who) needs your input", complete: false)
    }
    if let command = command(of: tool) {
      let lines = command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
      if lines > 1 { return described("wants to run a \(lines)-line command") }
      if command.unicodeScalars.contains(where: isUndisplayed) {
        return described("wants to run a command with hidden characters")
      }
      guard let first = command.first, let last = command.last, !first.isWhitespace, !last.isWhitespace else {
        return described(command.isEmpty ? "wants to run a command" : "wants to run a command with spaces at its ends")
      }
      let lead = "\(who) wants to run: "
      let room = max(20, bodyLimit - lead.count)
      guard command.count <= room else {
        return PermissionSummary(body: lead + command.prefix(room - 1) + "…", complete: false)
      }
      return PermissionSummary(body: lead + command, complete: true)
    }
    // Anything else is named by its title and answered in the thread: a title says which
    // file or page, not what will be written to it or sent.
    let title = tool.title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return PermissionSummary(body: "\(who) needs your input", complete: false) }
    let lines = title.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    if lines > 1 {
      return described(tool.kind == "execute" ? "wants to run a \(lines)-line command" : "needs approval for a \(lines)-line request")
    }
    if title.unicodeScalars.contains(where: isUndisplayed) {
      return described("needs approval for a request with hidden characters")
    }
    let lead = "\(who) needs approval: "
    let room = max(20, bodyLimit - lead.count)
    let shown = title.count <= room ? title : title.prefix(room - 1) + "…"
    return PermissionSummary(body: lead + shown, complete: false)
  }

  package static func needsInput(agent: String, permission: PermissionPrompt?, subagent: Bool = false) -> String {
    self.permission(agent: agent, permission: permission, subagent: subagent).body
  }

  /// Control and format characters (tabs, escapes, zero-width and direction marks): a
  /// banner draws nothing for them, so the text would not be what runs.
  private static func isUndisplayed(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator:
      return true
    default: return false
    }
  }

  package static func error(agent: String, message: String) -> String {
    let text = plain(message, maxLength: max(20, bodyLimit - agent.count - 8))
    return text.isEmpty ? "\(agent) hit an error" : "\(agent) error: \(text)"
  }

  /// "5h window is nearly used up. Resets at 3:40 PM" (weekday added when it isn't today).
  package static func usage(
    label: String, resetsAt: Date?, now: Date = Date(), calendar: Calendar = .current,
    locale: Locale = .current
  ) -> String {
    let base = "\(label) window is nearly used up"
    guard let resetsAt, resetsAt > now else { return base }
    let today = calendar.isDate(resetsAt, inSameDayAs: now)
    let f = DateFormatter()
    f.locale = locale
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.setLocalizedDateFormatFromTemplate(today ? "jm" : "EEEjm")
    return "\(base). Resets \(today ? "at " : "")\(f.string(from: resetsAt))"
  }

  // MARK: Flattening

  /// The last paragraph of the latest turn's last assistant message: where agents put the
  /// outcome ("All 212 tests pass."), unlike the opening line, which is usually a plan.
  package static func replyEnding(in items: [ChatItem], maxLength: Int = bodyLimit) -> String {
    for item in items.reversed() {
      if item.kind == .user { break }
      guard item.kind == .assistant else { continue }
      let tail = String(item.text.suffix(scanLimit))
      // Walk paragraphs from the end; skip ones that flatten to nothing (a lone code block).
      for paragraph in paragraphs(droppingCode(tail)).reversed() {
        let line = plain(paragraph, maxLength: maxLength)
        if !line.isEmpty { return line }
      }
    }
    return ""
  }

  /// One plain line: markdown markers removed, runs of whitespace collapsed to single
  /// spaces, cut at `maxLength` characters with an ellipsis.
  package static func plain(_ text: String, maxLength: Int = bodyLimit) -> String {
    var s = String(text.prefix(scanLimit))
    s = s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { stripLinePrefix(String($0)) }
      .joined(separator: " ")
    for (pattern, template) in inlineRules {
      s = pattern.stringByReplacingMatches(
        in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
    s = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard s.count > maxLength, maxLength > 1 else { return s }
    var cut = String(s.prefix(maxLength - 1))
    // Prefer ending on a word when one ends near the limit.
    if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) <= 16 {
      cut = String(cut[..<space])
    }
    return cut.trimmingCharacters(in: .whitespaces) + "…"
  }

  private static let inlineRules: [(NSRegularExpression, String)] = [
    (#"!\[([^\]]*)\]\([^)]*\)"#, "$1"),  // images → alt text
    (#"\[([^\]]+)\]\([^)]*\)"#, "$1"),  // links → their text
    (#"`+"#, ""),
    // Emphasis hugs its text; a spaced "2 * 3" is arithmetic.
    (#"(\*{1,3})([^*\s](?:[^*]*[^*\s])?)\1"#, "$2"),
    (#"~~([^~]+)~~"#, "$1"),
    // Underscore emphasis only at word edges, so snake_case and __init__.py survive.
    (#"(?<![\w/.])_{1,2}([^_\s][^_]*?)_{1,2}(?![\w/.])"#, "$1"),
  ].compactMap { rule in (try? NSRegularExpression(pattern: rule.0)).map { ($0, rule.1) } }

  /// Heading, quote, bullet, numbered-list and fence markers at the start of a line.
  private static func stripLinePrefix(_ line: String) -> String {
    var s = Substring(line).drop(while: { $0 == " " || $0 == "\t" })
    if s.hasPrefix("```") || s.hasPrefix("~~~") { return "" }
    while true {
      if let first = s.first, "#>".contains(first) {
        s = s.drop(while: { $0 == first }).drop(while: { $0 == " " })
      } else if let first = s.first, "-*+".contains(first), s.dropFirst().first == " " {
        s = s.dropFirst(2)
        if s.hasPrefix("[ ] ") || s.hasPrefix("[x] ") || s.hasPrefix("[X] ") { s = s.dropFirst(4) }
      } else {
        break
      }
    }
    let digits = s.prefix(while: \.isNumber)
    if !digits.isEmpty, digits.count <= 3 {
      let rest = s.dropFirst(digits.count)
      if rest.hasPrefix(". ") || rest.hasPrefix(") ") { s = rest.dropFirst(2) }
    }
    return String(s)
  }

  /// Remove fenced code blocks: a diff or log at the end of a reply is not its summary.
  private static func droppingCode(_ text: String) -> String {
    var out: [Substring] = []
    var inFence = false
    for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        inFence.toggle()
        out.append("")  // a fence also ends the paragraph before it
        continue
      }
      if !inFence { out.append(line) }
    }
    return out.joined(separator: "\n")
  }

  private static func paragraphs(_ text: String) -> [String] {
    var out: [String] = []
    var current: [Substring] = []
    for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      if line.allSatisfy(\.isWhitespace) {
        if !current.isEmpty { out.append(current.joined(separator: "\n")) }
        current = []
      } else {
        current.append(line)
      }
    }
    if !current.isEmpty { out.append(current.joined(separator: "\n")) }
    return out
  }
}
