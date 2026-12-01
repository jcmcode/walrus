import Foundation

/// Read-only readers for locally persisted plan-usage info, plus walrus' own cache.
/// Never writes outside `UsageCache.dir`; never touches credentials or the network.
public enum UsageReaders {
  // MARK: Codex

  /// Newest `rollout-*.jsonl` files under `sessions` (YYYY/MM/DD layout), newest first.
  static func newestRollouts(in sessions: URL, dayDirs: Int = 4, max: Int = 12) -> [URL] {
    let fm = FileManager.default
    func subdirs(_ u: URL) -> [URL] {
      let items = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
      return items.filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    var days: [URL] = []
    outer: for y in subdirs(sessions) {
      for m in subdirs(y) {
        for d in subdirs(m) {
          days.append(d)
          if days.count >= dayDirs { break outer }
        }
      }
    }
    var files: [(Date, URL)] = []
    for d in days {
      let items = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
      for f in items where f.lastPathComponent.hasPrefix("rollout-") && f.pathExtension == "jsonl" {
        let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
        files.append((m ?? .distantPast, f))
      }
    }
    return files.sorted { $0.0 > $1.0 }.prefix(max).map { $0.1 }
  }

  /// Last `bytes` of a file, starting at a line boundary.
  static func tail(_ url: URL, bytes: Int = 256 * 1024) -> String {
    guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
    defer { try? h.close() }
    let len = (try? h.seekToEnd()) ?? 0
    let start = len > UInt64(bytes) ? len - UInt64(bytes) : 0
    try? h.seek(toOffset: start)
    let data = (try? h.readToEnd()) ?? Data()
    var s = String(decoding: data, as: UTF8.self)
    if start > 0, let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }
    return s
  }

  /// "5h" / "7d" / "2d" / "90m" from a window length in minutes.
  public static func windowLabel(minutes: Int) -> String {
    switch minutes {
    case 300: return "5h"
    case 10080: return "7d"
    case let m where m > 0 && m % 1440 == 0: return "\(m / 1440)d"
    case let m where m > 0 && m % 60 == 0: return "\(m / 60)h"
    case let m: return "\(m)m"
    }
  }

  /// Parse the last `token_count` event carrying `rate_limits` from JSONL text.
  public static func parseCodex(jsonl: String, now: Date = Date()) -> UsageSnapshot? {
    for line in jsonl.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
      guard line.contains("\"token_count\""), line.contains("rate_limits"),
        let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
        let payload = obj["payload"] as? [String: Any],
        payload["type"] as? String == "token_count",
        let rl = payload["rate_limits"] as? [String: Any]
      else { continue }
      let at = stamp(obj["timestamp"])
      var gauges: [UsageGauge] = []
      for key in ["primary", "secondary"] {
        guard let w = rl[key] as? [String: Any], let pct = num(w["used_percent"]) else { continue }
        let label = num(w["window_minutes"]).map { windowLabel(minutes: Int($0)) } ?? key
        var resets: Date?
        if let t = num(w["resets_at"]) {
          resets = Date(timeIntervalSince1970: t)
        } else if let s = num(w["resets_in_seconds"]) {
          resets = (at ?? now).addingTimeInterval(s)
        }
        gauges.append(UsageGauge(label: label, percent: pct, resetsAt: resets))
      }
      guard !gauges.isEmpty else { continue }
      return UsageSnapshot(agent: "codex", gauges: UsageMerge.sorted(gauges), updated: at ?? now)
    }
    return nil
  }

  public static func codex(sessionsDir: URL? = nil, now: Date = Date()) -> UsageSnapshot? {
    let dir = sessionsDir ?? URL(fileURLWithPath: Paths.home).appendingPathComponent(".codex/sessions")
    for f in newestRollouts(in: dir) {
      if let s = parseCodex(jsonl: tail(f), now: now) { return s }
    }
    return nil
  }

  // MARK: Claude (statusline file written by the old walrus hooks)

  public static func claudeStatuslineFile() -> URL {
    let env = ProcessInfo.processInfo.environment
    let base = env["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
      ?? URL(fileURLWithPath: Paths.home).appendingPathComponent(".local/state")
    return base.appendingPathComponent("walrus/limits/claude.json")
  }

  /// `{five_hour:{used_percentage,resets_at}, seven_day:{…}, seven_day_<model>, spend_limit}`
  /// optionally wrapped in `rate_limits`, plus `captured_at`.
  public static func parseClaudeLimits(_ data: Data, fallbackDate: Date? = nil) -> UsageSnapshot? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let rl = (root["rate_limits"] as? [String: Any]) ?? root
    var out: [UsageGauge] = []
    for (k, v) in rl {
      guard let w = v as? [String: Any] else { continue }
      let label: String
      switch k {
      case "five_hour": label = "5h"
      case "seven_day": label = "7d"
      case "spend_limit": label = "spend"
      case let k where k.hasPrefix("seven_day_"): label = UsageMerge.normalizeLabel(k)
      default: continue
      }
      guard let pct = ["used_percentage", "used_percent", "utilization", "percent"].lazy.compactMap({ num(w[$0]) }).first
      else { continue }
      let r = (num(w["resets_at"]) ?? num(w["resetsAt"])).map(epoch)
      out.append(UsageGauge(label: label, percent: pct, resetsAt: r))
    }
    guard !out.isEmpty else { return nil }
    let cap = num(root["captured_at"]).map(epoch)
    return UsageSnapshot(agent: "claude", gauges: UsageMerge.sorted(out), updated: cap ?? fallbackDate)
  }

  public static func claude(file: URL? = nil) -> UsageSnapshot? {
    let f = file ?? claudeStatuslineFile()
    guard let d = try? Data(contentsOf: f) else { return nil }
    let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
    return parseClaudeLimits(d, fallbackDate: m)
  }

  // MARK: helpers

  static func epoch(_ t: Double) -> Date { Date(timeIntervalSince1970: t > 1e11 ? t / 1000 : t) }

  static func num(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
    return nil
  }

  static func stamp(_ v: Any?) -> Date? {
    guard let s = v as? String else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
  }
}

/// walrus' own persisted snapshots: `Paths.supportDir/usage-v2/<agent>.json`.
public enum UsageCache {
  /// "usage-v2": snapshots under the old "usage" dir could carry windows that no longer
  /// exist (and sample data from design snapshots), so they are not read.
  public static var dir: URL { Paths.supportDir.appendingPathComponent("usage-v2") }

  static func encoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.sortedKeys]
    return e
  }
  static func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
  }

  public static func save(_ s: UsageSnapshot, dir: URL = UsageCache.dir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let d = try? encoder().encode(s) {
      try? d.write(to: dir.appendingPathComponent("\(s.agent).json"), options: .atomic)
    }
  }

  public static func load(agent: String, dir: URL = UsageCache.dir) -> UsageSnapshot? {
    guard let d = try? Data(contentsOf: dir.appendingPathComponent("\(agent).json")) else { return nil }
    return try? decoder().decode(UsageSnapshot.self, from: d)
  }

  public static func loadAll(dir: URL = UsageCache.dir) -> [UsageSnapshot] {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }
      .compactMap { load(agent: $0.deletingPathExtension().lastPathComponent, dir: dir) }
  }
}

/// Merging, ordering and presentation helpers (pure, testable).
public enum UsageMerge {
  static func rank(_ label: String) -> Int {
    if label == "5h" { return 0 }
    if label == "7d" { return 1 }
    if label.hasPrefix("5h ") { return 2 }
    if label.hasPrefix("7d") { return 3 }
    if label == "spend" { return 5 }
    return 4
  }

  /// One spelling per window so live (ACP), probe, statusline and cache gauges merge:
  /// "seven_day_fable" / "7d_Fable" / "7d fable" → "7d fable"; "five_hour" → "5h".
  public static func normalizeLabel(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
    s = s.replacingOccurrences(of: "seven_day", with: "7d")
      .replacingOccurrences(of: "five_hour", with: "5h")
      .replacingOccurrences(of: "_", with: " ")
    if s == "weekly" { s = "7d" }
    while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
    return s
  }

  public static func sorted(_ g: [UsageGauge]) -> [UsageGauge] {
    g.sorted { (rank($0.label), $0.label) < (rank($1.label), $1.label) }
  }

  /// A window whose reset time passed has restarted at 0%.
  public static func rolled(_ g: UsageGauge, now: Date) -> UsageGauge {
    guard let r = g.resetsAt, r <= now else { return g }
    return UsageGauge(label: g.label, percent: 0, resetsAt: nil)
  }

  /// A gauge reported live by a running agent, with when it was reported.
  public struct Live: Equatable, Sendable {
    public var gauge: UsageGauge
    public var at: Date
    public init(gauge: UsageGauge, at: Date) {
      self.gauge = gauge
      self.at = at
    }
  }

  /// `complete` sources (probe, file readers, cache) each list every window the agent
  /// has, so the newest one replaces the others: a window it doesn't list is gone,
  /// never carried over from an older source. Ties go to the later source in the array.
  /// `live` gauges (one window per ACP event) then refresh windows that base already
  /// has, when they are newer; they only stand alone when no complete source exists.
  /// With `now`, windows whose reset time passed roll to 0%.
  public static func merge(
    complete: [UsageSnapshot], live: [Live] = [], now: Date? = nil
  ) -> UsageSnapshot? {
    let base = complete.filter { !$0.gauges.isEmpty }.reduce(nil as UsageSnapshot?) { best, s in
      guard let best else { return s }
      return (s.updated ?? .distantPast) >= (best.updated ?? .distantPast) ? s : best
    }
    var gauges: [String: UsageGauge] = [:]
    var updated = base?.updated
    var agent = base?.agent
    for g in base?.gauges ?? [] { gauges[normalizeLabel(g.label)] = g }
    for l in live {
      var g = l.gauge
      g.label = normalizeLabel(g.label)
      if base != nil {
        guard gauges[g.label] != nil, l.at > (base?.updated ?? .distantPast) else { continue }
      }
      gauges[g.label] = g
      updated = max(updated ?? .distantPast, l.at)
    }
    guard !gauges.isEmpty else { return nil }
    if agent == nil { agent = complete.first?.agent }
    var out = gauges.map { k, g in UsageGauge(label: k, percent: g.percent, resetsAt: g.resetsAt) }
    if let now { out = out.map { rolled($0, now: now) } }
    return UsageSnapshot(agent: agent ?? "", gauges: sorted(out), updated: updated)
  }

  /// The gauge to show at a glance: the window closest to its limit (ties → the
  /// shorter window, which resets sooner).
  public static func headline(_ s: UsageSnapshot) -> UsageGauge? {
    s.gauges.enumerated().max { a, b in
      a.element.percent != b.element.percent ? a.element.percent < b.element.percent : a.offset > b.offset
    }?.element
  }

  /// "7d gemini" → ("7d", "gemini"); "5h" → ("5h", nil).
  public static func split(_ label: String) -> (window: String, scope: String?) {
    guard let sp = label.firstIndex(of: " ") else { return (label, nil) }
    return (String(label[..<sp]), String(label[label.index(after: sp)...]))
  }

  /// "5h" → "5-hour", "7d" → "weekly".
  public static func windowName(_ window: String) -> String {
    switch window {
    case "5h": return "5-hour"
    case "7d", "weekly": return "weekly"
    case "spend": return "spend"
    default: return window
    }
  }

  public enum Level: Equatable { case ok, warn, critical }

  public static func level(percent: Double) -> Level {
    percent >= 85 ? .critical : percent >= 60 ? .warn : .ok
  }

  public static func resetsIn(_ date: Date, now: Date = Date()) -> String {
    let s = Int(date.timeIntervalSince(now))
    if s <= 0 { return "now" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(max(m, 1))m"
  }

  public static func ago(_ date: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
  }
}
