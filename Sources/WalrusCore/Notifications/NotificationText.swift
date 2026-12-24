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
  /// "Codex on Build box": whoever a banner is about, with the machine it runs on when that
  /// isn't this Mac. A device's name is the user's own text, so it is kept to what a banner
  /// can draw and to a length that leaves room for the command.
  package static func named(_ agent: String, on device: String?) -> String {
    guard let device else { return agent }
    let shown = String(String.UnicodeScalarView(device.unicodeScalars.filter { !isUndisplayed($0) && !$0.properties.isWhitespace || $0 == " " }))
      .trimmingCharacters(in: .whitespaces)
    guard !shown.isEmpty else { return "\(agent) on another device" }
    return "\(agent) on " + (shown.count > maxDeviceName ? String(shown.prefix(maxDeviceName - 1)) + "…" : shown)
  }

  package static let maxDeviceName = 24

  package static func finished(agent: String, device: String? = nil, items: [ChatItem]) -> String {
    let agent = named(agent, on: device)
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

  private static let directoryKeys: Set<String> = [
    "cwd", "workdir", "working_dir", "workingdir", "working_directory", "workingdirectory", "dir", "directory",
  ]

  /// The only keys besides the command and its directory that an execute request may carry
  /// and still get Allow Once / Deny: they don't change what runs. Anything else (Claude's
  /// `dangerouslyDisableSandbox` or `run_in_background`, an environment, an unknown key)
  /// may, and a banner can't show it, so the banner only opens the thread.
  private static let benignKeys: Set<String> = ["description", "timeout"]
  static let commandKeys = ["command", "CommandLine", "cmd"]

  /// Every key of `input` is the command, a directory or one of `benignKeys`.
  private static func onlyKnownKeys(_ input: [String: Any]) -> Bool {
    input.keys.allSatisfy { key in
      commandKeys.contains(key) || directoryKeys.contains(key.lowercased()) || benignKeys.contains(key.lowercased())
    }
  }

  private enum InputDirectory {
    case none
    case named(String)
    case unreadable
  }

  private static func executeInput(of tool: ToolInfo) -> [String: Any]? {
    guard tool.kind == "execute", let raw = tool.rawInput, let data = raw.data(using: .utf8),
      let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return nil }
    return input
  }

  private static func directory(in input: [String: Any]) -> InputDirectory {
    let found = input.compactMap { key, value -> Any? in
      guard directoryKeys.contains(key.lowercased()), !(value is NSNull) else { return nil }
      return value
    }
    if found.isEmpty { return .none }
    guard found.count == 1, let dir = found[0] as? String else { return .unreadable }
    return .named(dir)
  }

  /// True when `dir` clearly names the same checkout as `checkout`. Only clean absolute
  /// paths without `.` or `..` segments match (symlinks make lexical `..` unreliable),
  /// differing at most by trailing slashes.
  private static func sameDirectory(_ dir: String, as checkout: String?) -> Bool {
    guard let checkout, isCleanAbsolutePath(dir), isCleanAbsolutePath(checkout) else { return false }
    return trimTrailingSlashes(dir) == trimTrailingSlashes(checkout)
  }

  private static func isCleanAbsolutePath(_ path: String) -> Bool {
    guard path.hasPrefix("/"),
      !path.unicodeScalars.contains(where: isUndisplayed),
      !path.contains(where: \.isNewline),
      path.last?.isWhitespace != true
    else { return false }
    return !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
  }

  private static func trimTrailingSlashes(_ path: String) -> String {
    var s = path
    while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
    return s
  }

  /// The shell command an execute request would run, read from the request's input. Never
  /// from its title, which is for display: agents shorten it, and a request without one
  /// gets the placeholder "Tool call". Nil unless the input is an object carrying exactly
  /// one of the known command fields as a string (Claude and Codex `command`, agy
  /// `CommandLine`); an argument list or an unknown shape is not guessed at.
  package static func command(of tool: ToolInfo) -> String? { executeInput(of: tool).flatMap(commandLine) }

  private static func commandLine(in input: [String: Any]) -> String? {
    let found = commandKeys.compactMap { input[$0] }
    return found.count == 1 ? found[0] as? String : nil
  }

  /// "Codex wants to run: swift test", so the banner can be answered without opening the
  /// thread; otherwise what the request is called, or "needs your input".
  ///
  /// A command is quoted literally and checked before anything is done to it: no markdown
  /// stripping, no whitespace folding, no trimming, since each can change what a shell
  /// runs (two lines read as one, a backtick substitution vanishing, an escaped trailing
  /// space). One that can't be shown whole on one line is described instead. When the
  /// command would run outside `threadCWD` (the checkout of the thread the banner is filed
  /// under, via a directory field in the input or a subagent's own `sessionCWD`), that
  /// directory is shown in the banner and checked with the same completeness and length
  /// rules across the whole displayed text.
  ///
  /// Only `complete` when the input states its working directory itself: an agent's shell
  /// may have changed directory since the thread started (Claude's Bash keeps a `cd`), so
  /// a request without one could run anywhere. And only when the input carries nothing but
  /// the command, its directory and `benignKeys`. Otherwise the banner still shows what it
  /// can but opens the thread instead of answering.
  package static func permission(
    agent: String, permission: PermissionPrompt?, subagent: Bool = false, device: String? = nil,
    threadCWD: String? = nil, sessionCWD: String? = nil
  ) -> PermissionSummary {
    // The device is part of what is approved: it counts toward the same length limit, and a
    // command that no longer fits beside it is reviewed in the thread.
    let who = named(subagent ? "\(agent) subagent" : agent, on: device)
    func described(_ what: String) -> PermissionSummary {
      PermissionSummary(body: "\(who) \(what). Open the thread to review it.", complete: false)
    }
    guard let tool = permission?.tool else {
      return PermissionSummary(body: "\(who) needs your input", complete: false)
    }
    if let input = executeInput(of: tool), let command = commandLine(in: input) {
      let lines = command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
      if lines > 1 { return described("wants to run a \(lines)-line command") }
      if command.unicodeScalars.contains(where: isUndisplayed) {
        return described("wants to run a command with hidden characters")
      }
      guard let first = command.first, let last = command.last, !first.isWhitespace, !last.isWhitespace else {
        return described(command.isEmpty ? "wants to run a command" : "wants to run a command with spaces at its ends")
      }
      let extraDir: String?
      switch directory(in: input) {
      case .unreadable:
        return described("wants to run a command in another directory")
      case .named(let dir):
        if sameDirectory(dir, as: threadCWD) {
          extraDir = nil
        } else if !dir.hasPrefix("/"), let sessionCWD, !sameDirectory(sessionCWD, as: threadCWD) {
          return described("wants to run a command in another directory")
        } else {
          extraDir = dir
        }
      case .none:
        if let sessionCWD, !sameDirectory(sessionCWD, as: threadCWD) {
          extraDir = sessionCWD
        } else {
          extraDir = nil
        }
      }
      var statesDirectory = false
      if case .named = directory(in: input) { statesDirectory = true }
      let answerable = statesDirectory && onlyKnownKeys(input)
      let lead: String
      if let dir = extraDir {
        guard !dir.isEmpty,
          !dir.contains(where: \.isNewline),
          !dir.unicodeScalars.contains(where: isUndisplayed),
          dir.first?.isWhitespace != true, dir.last?.isWhitespace != true
        else {
          return described("wants to run a command in another directory")
        }
        lead = "\(who) wants to run in \(dir): "
      } else {
        lead = "\(who) wants to run: "
      }
      let full = lead + command
      guard full.count <= bodyLimit else {
        return PermissionSummary(body: String(full.prefix(bodyLimit - 1)) + "…", complete: false)
      }
      return PermissionSummary(body: full, complete: answerable)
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

  package static func needsInput(
    agent: String, permission: PermissionPrompt?, subagent: Bool = false, device: String? = nil,
    threadCWD: String? = nil, sessionCWD: String? = nil
  ) -> String {
    self.permission(
      agent: agent, permission: permission, subagent: subagent, device: device,
      threadCWD: threadCWD, sessionCWD: sessionCWD
    ).body
  }

  /// Control and format characters (tabs, escapes, zero-width and direction marks): a
  /// banner draws nothing for them, so the text would not be what runs.
  static func isUndisplayed(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator:
      return true
    default: return false
    }
  }

  package static func error(agent: String, device: String? = nil, message: String) -> String {
    let agent = named(agent, on: device)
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
