import Foundation

/// Reads plan usage by driving an official CLI's own `/usage` screen in a hidden,
/// detached tmux session on walrus' private socket. The probe only types the local
/// slash command (and accepts a folder-trust prompt); it never sends a prompt to a
/// model, never reads credentials, and always kills its session.
///
/// - claude: `/usage` → "Current session" / "Current week (all models)" /
///   "Current week (<model>)" blocks with "NN% used" and "Resets <when> (<tz>)".
/// - agy: `/usage` → "Models & Quota" with per-group "Weekly/Five Hour Limit
///   Remaining … NN.NN%" and "Refreshes in 3d 5h 46m" / "Quota available".
/// - cursor: `/usage` → "Usage • <plan> … Resets Dec 8" over "Included / Auto / API
///   NN% used" rows for the monthly billing cycle.
public enum UsageProbe {
  public static let agents = ["claude", "agy", "cursor"]

  /// The CLI that serves an agent's `/usage` screen.
  public static func executable(_ agent: String) -> String {
    agent == "cursor" ? "cursor-agent" : agent
  }

  public static func sessionName(_ agent: String) -> String { "usage-probe-\(agent)" }

  public static var probeDir: URL { Paths.supportDir.appendingPathComponent("probe") }

  public enum Failure: Error, Equatable {
    case noTmux, notInstalled, startFailed, timeout(stage: String)
  }

  /// Blocking (up to `timeout` + a little); call off the main thread.
  /// `tmuxConfDir` is required (no default) so tests can't write into `Paths.supportDir` by accident.
  public static func run(
    agent: String, timeout: TimeInterval = 25, tmuxConfDir: URL
  ) -> Result<UsageSnapshot, Failure> {
    guard Tmux.available else { return .failure(.noTmux) }
    guard let exe = Shell.which(executable(agent)) else { return .failure(.notInstalled) }
    let session = sessionName(agent)
    let target = "=\(session):"
    func tmux(_ args: [String]) -> Shell.Result {
      Shell.run(["tmux", "-L", Tmux.socket] + args, timeout: 5)
    }
    // A leftover from a crashed run would block us; it's ours, so remove it.
    if Tmux.hasSession(session) { Tmux.kill(session) }
    defer { Tmux.kill(session) }

    let dir = probeDir
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    Tmux.ensureConf(in: tmuxConfDir)
    var argv = [exe]
    if agent == "claude" {
      // Don't spin up the user's MCP servers just to read a screen.
      argv += ["--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#]
    }
    var env = ["-u", "CLAUDECODE", "-u", "CLAUDE_CODE_ENTRYPOINT"]
    if agent == "cursor" {
      // The probe folder is Walrus' own, so trusting it is safe; it skips the
      // workspace-trust screen. An English locale keeps "Resets Dec 8" parseable.
      argv.append("--trust")
      env += ["LC_ALL=en_US.UTF-8"]
    }
    let cmd = "cd \(Shell.quote(dir.path)) && exec env " + env.map(Shell.quote).joined(separator: " ") + " "
      + argv.map(Shell.quote).joined(separator: " ")
    let started = Shell.run(
      ["tmux", "-L", Tmux.socket, "-f", Tmux.confURL(in: tmuxConfDir).path, "new-session", "-d", "-s", session,
       "-x", "160", "-y", "70", cmd], timeout: 5)
    guard started.ok else { return .failure(.startFailed) }

    let deadline = Date().addingTimeInterval(timeout)
    var stage = "start"
    var trustKeys = 0
    var typedAt: Date?
    var typeTries = 0
    var entered = false
    var prev = ""
    while Date() < deadline {
      Thread.sleep(forTimeInterval: 0.4)
      let cap = tmux(["capture-pane", "-p", "-J", "-t", target])
      guard cap.ok else { return .failure(.timeout(stage: "pane gone at \(stage)")) }
      let screen = cap.stdout
      if !entered, isTrustPrompt(screen) {
        stage = "trust"
        guard trustKeys < 6 else { break }
        trustKeys += 1
        guard tmux(["send-keys", "-t", target, cursorOnYes(screen) ? "Enter" : "Down"]).ok else { break }
        Thread.sleep(forTimeInterval: 0.3)
        continue
      }
      if entered {
        stage = "render"
        let now = Date()
        let gauges = parse(agent: agent, screen, now: now)
        if !gauges.isEmpty, screen == prev {
          return .success(UsageSnapshot(agent: agent, gauges: gauges, updated: now))
        }
        prev = screen
        continue
      }
      if typedAt == nil {
        guard isInputReady(screen, agent: agent) else { stage = "ready"; continue }
        stage = "type"
        Thread.sleep(forTimeInterval: 0.8)  // let the TUI finish booting before typing
        guard tmux(["send-keys", "-t", target, "-l", "/usage"]).ok else { break }
        typedAt = Date()
        typeTries += 1
        continue
      }
      // Only press Enter once the CLI itself offers `/usage` as a command, so the
      // text can never go to a model as a prompt.
      if commandSelected(screen) {
        guard tmux(["send-keys", "-t", target, "Enter"]).ok else { break }
        entered = true
      } else if let t = typedAt, Date().timeIntervalSince(t) > 3 {
        guard typeTries < 3 else { break }
        guard tmux(["send-keys", "-t", target, "C-u"]).ok else { break }  // clear and retype
        typedAt = nil
      }
    }
    return .failure(.timeout(stage: stage))
  }

  // MARK: screen predicates (pure)

  static func lines(_ s: String) -> [String] {
    s.split(separator: "\n", omittingEmptySubsequences: false).map {
      String($0).trimmingCharacters(in: .whitespaces)
    }
  }

  /// Claude and agy mark the selected row with `❯`/`>`, Cursor with `→`.
  static func isCursor(_ l: String) -> Bool { l.hasPrefix("❯") || l.hasPrefix(">") || l.hasPrefix("→") }

  package static func isTrustPrompt(_ s: String) -> Bool {
    s.range(of: "trust this folder", options: .caseInsensitive) != nil
  }

  package static func cursorOnYes(_ s: String) -> Bool {
    lines(s).contains { isCursor($0) && $0.range(of: "Yes", options: .caseInsensitive) != nil }
  }

  /// An input prompt line between horizontal rules. Cursor draws no rules around its
  /// prompt: its `→` input line under the "Cursor Agent" banner means ready.
  package static func isInputReady(_ s: String, agent: String = "claude") -> Bool {
    let ls = lines(s)
    if agent == "cursor" {
      return ls.contains { $0.hasPrefix("Cursor Agent") } && ls.contains { $0.hasPrefix("→ ") }
    }
    guard ls.contains(where: { $0.hasPrefix("────") }) else { return false }
    return ls.contains { isCursor($0) }
  }

  /// The CLI's completion menu shows `/usage` highlighted with its description.
  package static func commandSelected(_ s: String) -> Bool {
    lines(s).contains { l in
      guard isCursor(l) else { return false }
      let rest = l.dropFirst().trimmingCharacters(in: .whitespaces)
      guard rest.hasPrefix("/usage ") else { return false }
      return rest.dropFirst("/usage".count).hasPrefix("  ")
    }
  }

  // MARK: parsers (pure)

  public static func parse(agent: String, _ screen: String, now: Date) -> [UsageGauge] {
    switch agent {
    case "agy": return parseAgy(screen, now: now)
    case "cursor": return parseCursor(screen, now: now)
    default: return parseClaude(screen, now: now)
    }
  }

  /// Patterns are few and fixed, but the screen parsers ask for them per line on every poll of a
  /// probe (every 0.4s), so each is compiled once.
  private static let regexCache = NSCache<NSString, NSRegularExpression>()

  private static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
    let key = "\(options.rawValue):\(pattern)" as NSString
    if let hit = regexCache.object(forKey: key) { return hit }
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
    regexCache.setObject(re, forKey: key)
    return re
  }

  static func firstMatch(_ pattern: String, in s: String, options: NSRegularExpression.Options = [])
    -> [String?]?
  {
    guard let re = regex(pattern, options: options),
      let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    else { return nil }
    return (0..<m.numberOfRanges).map { i in
      Range(m.range(at: i), in: s).map { String(s[$0]) }
    }
  }

  /// "3d 5h 46m", "4h 18m", "12m", "30s" → seconds.
  public static func duration(_ s: String) -> TimeInterval? {
    guard let re = regex(#"(\d+)\s*(d|h|m|s)\b"#) else { return nil }
    var total = 0.0
    var any = false
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
      guard let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s),
        let n = Double(s[a])
      else { continue }
      any = true
      switch s[b] {
      case "d": total += n * 86400
      case "h": total += n * 3600
      case "m": total += n * 60
      default: total += n
      }
    }
    return any ? total : nil
  }

  /// Claude's reset text: "Dec 5 at 11:59am (America/New_York)", "3pm (Europe/Paris)",
  /// "Dec 5, 2027 at 9am", or "in 2h 5m". Absolute times resolve to the next occurrence.
  public static func claudeReset(_ text: String, now: Date) -> Date? {
    if let m = firstMatch(#"^\s*in\s+(.+)$"#, in: text), let d = m[1].flatMap(duration) {
      return now.addingTimeInterval(d)
    }
    let pat =
      #"(?:([A-Za-z]{3,9})\.?\s+(\d{1,2})(?:,\s*(\d{4}))?\s+(?:at\s+)?)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b\s*(?:\(([^)]+)\))?"#
    guard let m = firstMatch(pat, in: text, options: .caseInsensitive),
      var hour = m[4].flatMap({ Int($0) })
    else { return nil }
    let minute = m[5].flatMap { Int($0) } ?? 0
    if m[6]?.lowercased() == "pm", hour < 12 { hour += 12 }
    if m[6]?.lowercased() == "am", hour == 12 { hour = 0 }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = m[7].flatMap { TimeZone(identifier: $0.trimmingCharacters(in: .whitespaces)) } ?? .current
    var c = cal.dateComponents([.year, .month, .day], from: now)
    c.hour = hour
    c.minute = minute
    if let mon = m[1] {
      guard let month = monthNumber(mon), let day = m[2].flatMap({ Int($0) }) else { return nil }
      c.month = month
      c.day = day
      if let y = m[3].flatMap({ Int($0) }) {
        c.year = y
        return cal.date(from: c)
      }
      guard let d = cal.date(from: c) else { return nil }
      // A date more than a day in the past means next year (e.g. "Jan 2" seen in December).
      if d < now.addingTimeInterval(-86400) { c.year = (c.year ?? 0) + 1 }
      return cal.date(from: c)
    }
    guard let d = cal.date(from: c) else { return nil }
    return d < now ? cal.date(byAdding: .day, value: 1, to: d) : d
  }

  /// Gauge label for a Claude `/usage` header, matching the live ACP labels.
  static func claudeLabel(_ header: String) -> String? {
    let h = header.lowercased()
    if h.hasPrefix("current session") { return "5h" }
    guard h.hasPrefix("current week") else { return nil }
    guard let m = firstMatch(#"\(([^)]+)\)"#, in: h), var model = m[1] else { return "7d" }
    model = model.replacingOccurrences(of: " only", with: "").trimmingCharacters(in: .whitespaces)
    if model == "all models" || model.isEmpty { return "7d" }
    return UsageMerge.normalizeLabel("7d " + model)
  }

  public static func parseClaude(_ screen: String, now: Date) -> [UsageGauge] {
    let ls = lines(screen)
    var out: [UsageGauge] = []
    var i = 0
    while i < ls.count {
      guard let label = claudeLabel(ls[i]) else { i += 1; continue }
      var pct: Double?
      var reset: Date?
      var j = i + 1
      while j < ls.count, j <= i + 4, claudeLabel(ls[j]) == nil {
        if pct == nil, let m = firstMatch(#"(\d+(?:\.\d+)?)\s*%\s*used"#, in: ls[j]) {
          pct = m[1].flatMap { Double($0) }
        }
        if reset == nil, let m = firstMatch(#"^Resets\s+(.+)$"#, in: ls[j], options: .caseInsensitive),
          let t = m[1]
        {
          reset = claudeReset(t, now: now)
        }
        j += 1
      }
      if let pct, !out.contains(where: { $0.label == label }) {
        out.append(UsageGauge(label: label, percent: pct, resetsAt: reset))
      }
      i = j
    }
    return UsageMerge.sorted(out)
  }

  /// "GEMINI MODELS" → "gemini", "CLAUDE AND GPT MODELS" → "claude+gpt".
  static func agyGroup(_ header: String) -> String {
    var g = header.lowercased().replacingOccurrences(of: " models", with: "")
    g = g.replacingOccurrences(of: " and ", with: "+").replacingOccurrences(of: " ", with: "-")
    return g
  }

  public static func parseAgy(_ screen: String, now: Date) -> [UsageGauge] {
    let ls = lines(screen)
    var out: [UsageGauge] = []
    var group = ""
    var i = 0
    while i < ls.count {
      let l = ls[i]
      if l.uppercased() == l, l.hasSuffix("MODELS"), l.count < 60 {
        group = agyGroup(l)
        i += 1
        continue
      }
      let lower = l.lowercased()
      guard lower.hasSuffix("limit remaining") else { i += 1; continue }
      let window = lower.hasPrefix("weekly") ? "7d" : lower.hasPrefix("five hour") ? "5h"
        : lower.replacingOccurrences(of: " limit remaining", with: "")
      var remaining: Double?
      var reset: Date?
      var j = i + 1
      while j < ls.count, j <= i + 3, !ls[j].lowercased().hasSuffix("limit remaining") {
        if remaining == nil, let m = firstMatch(#"(\d+(?:\.\d+)?)\s*%\s*$"#, in: ls[j]) {
          remaining = m[1].flatMap { Double($0) }
        }
        if let m = firstMatch(#"^Refreshes in\s+(.+)$"#, in: ls[j], options: .caseInsensitive),
          let d = m[1].flatMap(duration)
        {
          reset = now.addingTimeInterval(d)
        }
        j += 1
      }
      if let remaining {
        let label = group.isEmpty ? window : "\(window) \(group)"
        let used = (max(0, min(100, 100 - remaining)) * 100).rounded() / 100
        out.append(UsageGauge(label: label, percent: used, resetsAt: reset))
      }
      i = j
    }
    return UsageMerge.sorted(out)
  }

  /// Cursor's monthly plan: "Included" is the whole allowance ("month"); "Auto" and
  /// "API" split it by model pool ("month auto", "month api"). The cycle end is shown
  /// as a UTC calendar date only, so it resolves to that day's start in UTC.
  public static func parseCursor(_ screen: String, now: Date) -> [UsageGauge] {
    let ls = lines(screen)
    guard ls.contains(where: { $0.hasPrefix("Usage •") || $0.hasPrefix("Usage ·") }) else { return [] }
    var reset: Date?
    for l in ls {
      if let m = firstMatch(#"Resets\s+([A-Za-z]{3,9})\.?\s+(\d{1,2})\b"#, in: l),
        let mon = m[1], let day = m[2].flatMap({ Int($0) })
      {
        reset = cursorReset(month: mon, day: day, now: now)
        break
      }
    }
    var out: [UsageGauge] = []
    for l in ls {
      guard let m = firstMatch(#"^(Included|Auto|API)\s+(\d+(?:\.\d+)?)\s*%\s*used"#, in: l),
        let row = m[1], let pct = m[2].flatMap({ Double($0) })
      else { continue }
      let label = row == "Included" ? "month" : "month \(row.lowercased())"
      if !out.contains(where: { $0.label == label }) {
        out.append(UsageGauge(label: label, percent: pct, resetsAt: reset))
      }
    }
    // Without the overall row the scoped ones don't say how close the plan is.
    guard out.contains(where: { $0.label == "month" }) else { return [] }
    return UsageMerge.sorted(out)
  }

  package static func cursorReset(month: String, day: Int, now: Date) -> Date? {
    guard let monthNumber = monthNumber(month) else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    var c = cal.dateComponents([.year], from: now)
    c.month = monthNumber
    c.day = day
    guard let d = cal.date(from: c) else { return nil }
    // The cycle ends during that UTC day; only a date over a day gone means next year.
    if d < now.addingTimeInterval(-86400) { c.year = (c.year ?? 0) + 1 }
    return cal.date(from: c)
  }

  /// "Dec" / "december" → 12, from the English name's first three letters.
  private static func monthNumber(_ name: String) -> Int? {
    let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    return names.firstIndex(of: String(name.lowercased().prefix(3))).map { $0 + 1 }
  }
}
