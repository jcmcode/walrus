import Foundation
import WalrusCore

func usageTests(_ t: T) throws {
  let dir = fixturesDir.appendingPathComponent("usage")
  let text = { (n: String) in try String(contentsOf: dir.appendingPathComponent(n), encoding: .utf8) }

  // codex: real-shape token_count (trailing non-token line ignored)
  let c = UsageReaders.parseCodex(jsonl: try text("codex-rollout.jsonl"))
  t.eq(c?.agent, "codex")
  t.eq(c?.gauges.count, 1)
  t.eq(c?.gauges.first?.label, "7d")
  t.eq(c?.gauges.first?.percent, 20.0)
  t.eq(c?.gauges.first?.resetsAt, Date(timeIntervalSince1970: 1796169600))
  t.expect(c?.updated != nil)

  // codex: two windows, resets_in_seconds relative to the event timestamp
  let two = UsageReaders.parseCodex(jsonl: try text("codex-two-windows.jsonl"))
  t.eq(two?.gauges.map(\.label), ["5h", "7d"])
  t.eq(two?.gauges.first?.percent, 42.5)
  t.eq(two?.gauges.first?.resetsAt, two?.updated?.addingTimeInterval(3600))
  t.expect(UsageReaders.parseCodex(jsonl: "not json\n{}") == nil)

  // window labels
  t.eq(UsageReaders.windowLabel(minutes: 300), "5h")
  t.eq(UsageReaders.windowLabel(minutes: 10080), "7d")
  t.eq(UsageReaders.windowLabel(minutes: 2880), "2d")
  t.eq(UsageReaders.windowLabel(minutes: 120), "2h")
  t.eq(UsageReaders.windowLabel(minutes: 45), "45m")

  // claude statusline limits
  let cl = UsageReaders.parseClaudeLimits(Data(try text("claude-limits.json").utf8))
  t.eq(cl?.gauges.map(\.label), ["5h", "7d", "7d opus"])
  t.eq(cl?.gauges.first?.percent, 23.5)
  t.eq(cl?.updated, Date(timeIntervalSince1970: 1796500000))

  // cache round trip
  let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let snap = UsageSnapshot(
    agent: "claude",
    gauges: [UsageGauge(label: "5h", percent: 33, resetsAt: Date(timeIntervalSince1970: 1796510000))],
    updated: Date(timeIntervalSince1970: 1796500000))
  UsageCache.save(snap, dir: tmp)
  t.expectPrivateFile(tmp.appendingPathComponent("claude.json"))
  t.eq(UsageCache.load(agent: "claude", dir: tmp), snap)
  t.eq(UsageCache.loadAll(dir: tmp).count, 1)
  t.expect(UsageCache.load(agent: "codex", dir: tmp) == nil)

  // merge: the newest complete snapshot wins outright; elapsed windows roll to 0
  let now = Date(timeIntervalSince1970: 1796505000)
  let old = UsageSnapshot(
    agent: "claude",
    gauges: [UsageGauge(label: "5h", percent: 80, resetsAt: Date(timeIntervalSince1970: 1796506000)),
             UsageGauge(label: "7d", percent: 50, resetsAt: Date(timeIntervalSince1970: 1796900000))],
    updated: Date(timeIntervalSince1970: 1796400000))
  let probe = UsageSnapshot(
    agent: "claude", gauges: [UsageGauge(label: "7d", percent: 30), UsageGauge(label: "7d fable", percent: 14)],
    updated: Date(timeIntervalSince1970: 1796500000))
  // A window the newer snapshot no longer lists (old cache's "5h") is dropped.
  let m = UsageMerge.merge(complete: [old, probe], now: now)
  t.eq(m?.gauges.map(\.label), ["7d", "7d fable"])
  t.eq(m?.gauges.first?.percent, 30)
  t.eq(m?.updated, probe.updated)
  // Order doesn't matter; ties go to the later source.
  t.eq(UsageMerge.merge(complete: [probe, old])?.gauges.map(\.label), ["7d", "7d fable"])
  let fresh = UsageSnapshot(agent: "claude", gauges: [UsageGauge(label: "7d", percent: 31)], updated: probe.updated)
  t.eq(UsageMerge.merge(complete: [probe, fresh])?.gauges.map(\.percent), [31])
  let later = UsageMerge.merge(complete: [old], now: now.addingTimeInterval(2000))
  t.eq(later?.gauges.first?.percent, 0)
  t.eq(UsageMerge.merge(complete: [old])?.gauges.first?.percent, 80)  // no `now`: not rolled

  // live gauges refresh known windows when newer, never add windows or win when older
  let liveNew = UsageMerge.Live(gauge: UsageGauge(label: "7d", percent: 33), at: now)
  let liveOld = UsageMerge.Live(gauge: UsageGauge(label: "7d fable", percent: 99), at: Date(timeIntervalSince1970: 1))
  let liveExtra = UsageMerge.Live(gauge: UsageGauge(label: "five_hour", percent: 42), at: now)
  let ov = UsageMerge.merge(complete: [probe], live: [liveNew, liveOld, liveExtra], now: now)
  t.eq(ov?.gauges.map(\.label), ["7d", "7d fable"])
  t.eq(ov?.gauges.map(\.percent), [33, 14])
  t.eq(ov?.updated, now)
  // with no complete source, live gauges stand alone
  let only = UsageMerge.merge(complete: [], live: [liveNew, liveExtra], now: now)
  t.eq(only?.gauges.map(\.label), ["5h", "7d"])
  t.expect(UsageMerge.merge(complete: [], live: []) == nil)

  // headline: the window closest to its limit; ties → the shorter window
  let agy = UsageSnapshot(agent: "agy", gauges: UsageMerge.sorted([
    UsageGauge(label: "5h gemini", percent: 15), UsageGauge(label: "7d gemini", percent: 73),
    UsageGauge(label: "7d claude+gpt", percent: 50)]))
  t.eq(UsageMerge.headline(agy)?.label, "7d gemini")
  let tie = UsageSnapshot(agent: "x", gauges: UsageMerge.sorted([
    UsageGauge(label: "7d", percent: 20), UsageGauge(label: "5h", percent: 20)]))
  t.eq(UsageMerge.headline(tie)?.label, "5h")
  t.expect(UsageMerge.headline(UsageSnapshot(agent: "x", gauges: [])) == nil)
  t.eq(UsageMerge.split("7d claude+gpt").window, "7d")
  t.eq(UsageMerge.split("7d claude+gpt").scope, "claude+gpt")
  t.expect(UsageMerge.split("5h").scope == nil)

  // color thresholds
  t.eq(UsageMerge.level(percent: 0), .ok)
  t.eq(UsageMerge.level(percent: 59.9), .ok)
  t.eq(UsageMerge.level(percent: 60), .warn)
  t.eq(UsageMerge.level(percent: 84.9), .warn)
  t.eq(UsageMerge.level(percent: 85), .critical)
  t.eq(UsageMerge.level(percent: 100), .critical)

  // formatting
  let base = Date(timeIntervalSince1970: 1_000_000)
  t.eq(UsageMerge.resetsIn(base.addingTimeInterval(2 * 3600 + 14 * 60 + 5), now: base), "2h 14m")
  t.eq(UsageMerge.resetsIn(base.addingTimeInterval(86400 * 3 + 3600), now: base), "3d 1h")
  t.eq(UsageMerge.resetsIn(base.addingTimeInterval(-5), now: base), "now")
  t.eq(UsageMerge.ago(base.addingTimeInterval(-180), now: base), "3m ago")

  // label normalization: ACP / statusline / probe spellings merge
  t.eq(UsageMerge.normalizeLabel("7d_fable"), "7d fable")
  t.eq(UsageMerge.normalizeLabel("seven_day_opus"), "7d opus")
  t.eq(UsageMerge.normalizeLabel("five_hour"), "5h")
  t.eq(UsageMerge.normalizeLabel("7d Fable"), "7d fable")
  t.eq(UsageMerge.normalizeLabel("weekly"), "7d")
  t.eq(UsageMerge.sorted([UsageGauge(label: "7d gemini", percent: 1), UsageGauge(label: "5h gemini", percent: 1),
                          UsageGauge(label: "7d", percent: 1), UsageGauge(label: "5h", percent: 1)]).map(\.label),
       ["5h", "7d", "5h gemini", "7d gemini"])
  let acp = TranscriptReducer.rateLimitGauges(JSON.object([
    "unifiedWindows": .object(["seven_day_fable": .object(["utilization": .double(0.2)])]),
  ]))
  let merged = UsageMerge.merge(
    complete: [UsageSnapshot(agent: "claude", gauges: [UsageGauge(label: "7d fable", percent: 14)], updated: Date(timeIntervalSince1970: 1))],
    live: acp.map { UsageMerge.Live(gauge: $0, at: Date(timeIntervalSince1970: 2)) },
    now: Date(timeIntervalSince1970: 3))
  t.eq(merged?.gauges.map(\.label), ["7d fable"])
  t.eq(merged?.gauges.first?.percent, 20)

  // hub: per-window report times; a private hub stays separate from the shared one
  MainActor.assumeIsolated {
    let hub = UsageHub()
    hub.report(agent: "claude", gauge: UsageGauge(label: "seven_day", percent: 10), at: Date(timeIntervalSince1970: 10))
    hub.report(agent: "claude", gauge: UsageGauge(label: "7d_fable", percent: 5), at: Date(timeIntervalSince1970: 20))
    let lg = hub.liveGauges("claude")
    t.eq(lg.map(\.gauge.label), ["7d", "7d fable"])
    t.eq(lg.map(\.at), [Date(timeIntervalSince1970: 10), Date(timeIntervalSince1970: 20)])
    t.expect(UsageHub.shared.live["claude"] == nil)
  }

  try usageProbeParseTests(t, text)
}

func usageProbeParseTests(_ t: T, _ text: (String) throws -> String) throws {
  let tz = TimeZone(identifier: "America/New_York")!
  var cal = Calendar(identifier: .gregorian)
  cal.timeZone = tz
  func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
    cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
  }
  let now = at(2026, 11, 30, 19, 0)

  // claude /usage screen (weekly windows only)
  let cl = UsageProbe.parseClaude(try text("claude-usage-screen.txt"), now: now)
  t.eq(cl.map(\.label), ["7d", "7d fable"])
  t.eq(cl.map(\.percent), [20, 10])
  t.eq(cl.first?.resetsAt, at(2026, 12, 5, 10, 0))

  // claude /usage with a session window, a "(X only)" model and a year rollover
  let cs = UsageProbe.parseClaude(try text("claude-usage-screen-session.txt"), now: at(2026, 12, 30, 13, 0))
  t.eq(cs.map(\.label), ["5h", "7d", "7d sonnet"])
  t.eq(cs.map(\.percent), [43, 24, 5])
  t.eq(cs.first?.resetsAt, at(2026, 12, 30, 15, 0))
  t.eq(cs[1].resetsAt, at(2027, 1, 2, 9, 0))
  t.eq(UsageProbe.parseClaude(try text("claude-usage-loading.txt"), now: now).count, 0)

  // reset text variants
  t.eq(UsageProbe.claudeReset("3pm (America/New_York)", now: at(2026, 11, 30, 16, 0)), at(2026, 12, 1, 15, 0))
  t.eq(UsageProbe.claudeReset("12am (America/New_York)", now: now), at(2026, 12, 1, 0, 0))
  t.eq(UsageProbe.claudeReset("in 2h 5m", now: now), now.addingTimeInterval(7500))
  t.eq(UsageProbe.claudeReset("Dec 5, 2027 at 9:30am (America/New_York)", now: now), at(2027, 12, 5, 9, 30))
  t.expect(UsageProbe.claudeReset("soon", now: now) == nil)
  t.eq(UsageProbe.duration("3d 5h 46m"), TimeInterval(3 * 86400 + 5 * 3600 + 46 * 60))

  // agy /usage screen
  let ag = UsageProbe.parseAgy(try text("agy-usage-screen.txt"), now: now)
  t.eq(ag.map(\.label), ["5h claude+gpt", "5h gemini", "7d claude+gpt", "7d gemini"])
  let byLabel = Dictionary(uniqueKeysWithValues: ag.map { ($0.label, $0) })
  t.eq(byLabel["7d gemini"]?.percent, 76.55)
  t.eq(byLabel["5h gemini"]?.percent, 6.79)
  t.eq(byLabel["7d claude+gpt"]?.percent, 25)
  t.eq(byLabel["5h claude+gpt"]?.percent, 0)
  t.eq(byLabel["5h claude+gpt"]?.resetsAt, nil)
  t.eq(byLabel["7d gemini"]?.resetsAt, now.addingTimeInterval(2 * 86400 + 4 * 3600 + 30 * 60))

  // screen predicates driving the probe
  let claudeShot = try text("claude-usage-screen.txt")
  t.expect(!UsageProbe.isTrustPrompt(claudeShot))
  let trust = "────\n Accessing workspace:\n ❯ No, exit\n   Yes, I trust this folder\n"
  t.expect(UsageProbe.isTrustPrompt(trust))
  t.expect(!UsageProbe.cursorOnYes(trust))
  t.expect(UsageProbe.cursorOnYes("> Yes, I trust this folder\n  No, exit"))
  t.expect(UsageProbe.isInputReady("────\n❯ Try \"how does <filepath> work?\"\n────"))
  t.expect(!UsageProbe.isInputReady("Loading…"))
  t.expect(UsageProbe.commandSelected("❯ /usage\n──\n  ❯ /usage          Show session cost, plan usage"))
  t.expect(UsageProbe.commandSelected("> /usage\n> /usage  View model quota usage"))
  t.expect(!UsageProbe.commandSelected("❯ /usage\n  ❯ /usage-credits    Configure usage credits"))
  t.expect(!UsageProbe.commandSelected("❯ /usage"))

  // cursor /usage screen: monthly allowance split by model pool, UTC cycle-end date
  var utc = Calendar(identifier: .gregorian)
  utc.timeZone = TimeZone(identifier: "UTC")!
  let cu = UsageProbe.parseCursor(try text("cursor-usage-screen.txt"), now: now)
  t.eq(cu.map(\.label), ["month", "month api", "month auto"])
  t.eq(cu.map(\.percent), [5, 0, 5])
  t.eq(cu.first?.resetsAt, utc.date(from: DateComponents(year: 2026, month: 12, day: 10)))
  t.eq(UsageProbe.parse(agent: "cursor", try text("cursor-usage-screen.txt"), now: now), cu)
  // "Resets Jan 3" seen in December is next year; the day itself still counts as this cycle.
  t.eq(UsageProbe.cursorReset(month: "Jan", day: 3, now: now), utc.date(from: DateComponents(year: 2027, month: 1, day: 3)))
  t.eq(
    UsageProbe.cursorReset(month: "Nov", day: 30, now: now),
    utc.date(from: DateComponents(year: 2026, month: 11, day: 30)))
  t.eq(UsageProbe.parseCursor(" Usage • Pro\n Loading…", now: now).count, 0)
  t.eq(UsageProbe.parseCursor(claudeShot, now: now).count, 0)
  t.eq(UsageMerge.windowName("month"), "monthly")
  t.eq(UsageProbe.executable("cursor"), "cursor-agent")
  t.eq(UsageProbe.executable("claude"), "claude")
  // Cursor's prompt has no rules around it and marks the menu row with →.
  let cursorReady = "  Cursor Agent\n  v2026.12.02\n  → Plan, search, build anything\n  Auto"
  t.expect(UsageProbe.isInputReady(cursorReady, agent: "cursor"))
  t.expect(!UsageProbe.isInputReady("  ⚠ Workspace Trust Required\n  ▶ [a] Trust this workspace", agent: "cursor"))
  t.expect(UsageProbe.commandSelected("  → /usage\n   → /usage                    Show plan and on-demand usage"))
  t.expect(!UsageProbe.commandSelected("  → /usage\n   → /usage-limits   Other"))

  // probe scheduling
  let base = Date(timeIntervalSince1970: 1_000_000)
  func due(last: Double? = nil, cached: Double? = nil, busy: Bool = false) -> Bool {
    UsageMonitor.probeDue(
      lastProbe: last.map { base.addingTimeInterval(-$0) }, cachedUpdated: cached.map { base.addingTimeInterval(-$0) },
      inFlight: busy, interval: 300, now: base)
  }
  t.expect(due())
  t.expect(!due(busy: true))
  t.expect(!due(last: 100))
  t.expect(due(last: 301))
  t.expect(!due(cached: 100))
  t.expect(due(last: 400, cached: 1000))
}

/// Real probes against this machine's CLIs. Only with WALRUS_LIVE=1:
///   WALRUS_LIVE=1 swift run walrus-tests usage.live
func usageLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else {
    print("  (skipped; set WALRUS_LIVE=1)")
    return
  }
  if let live = UsageReaders.codex() {
    print("  live codex:", live.gauges.map { "\($0.label)=\($0.percent)% resets \($0.resetsAt.map { UsageMerge.resetsIn($0) } ?? "?")" }, "updated", live.updated.map { UsageMerge.ago($0) } ?? "?")
  }
  // Read-only: lists banked resets, never consumes one.
  if Shell.which("codex") != nil {
    do {
      let r = try CodexResetProvider().read()
      print("  live codex resets: \(r.summary()) (\(r.credits.count) with details)")
      t.expect(r.available >= r.credits.count)
    } catch {
      t.fail("codex reset read failed: \(error)")
    }
  }
  let confDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-usage-tmux-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: confDir) }
  for agent in UsageProbe.agents {
    let start = Date()
    let r = UsageProbe.run(agent: agent, tmuxConfDir: confDir)
    let secs = String(format: "%.1fs", Date().timeIntervalSince(start))
    switch r {
    case .success(let s):
      print("  live \(agent) (\(secs)):")
      for g in s.gauges {
        print("    \(g.label): \(g.percent)% used, resets \(g.resetsAt.map { "in " + UsageMerge.resetsIn($0) + " (\($0))" } ?? "-")")
      }
      t.expect(!s.gauges.isEmpty)
    case .failure(let e):
      print("  live \(agent) (\(secs)): FAILED \(e)")
      t.fail("\(agent) probe failed: \(e)")
    }
    t.expect(!Tmux.hasSession(UsageProbe.sessionName(agent)), "probe session left behind")
  }
}

func usageCompactWindowTests(_ t: T) throws {
  let snap = UsageSnapshot(
    agent: "agy",
    gauges: [
      UsageGauge(label: "5h gemini", percent: 10, resetsAt: nil),
      UsageGauge(label: "7d gemini", percent: 70, resetsAt: nil),
      UsageGauge(label: "5h claude", percent: 30, resetsAt: nil),
    ])
  t.eq(UsageMerge.compactGauge(snap, preference: nil)?.label, "7d gemini")
  t.eq(UsageMerge.compactGauge(snap, preference: "auto")?.label, "7d gemini")
  t.eq(UsageMerge.compactGauge(snap, preference: "5h")?.label, "5h claude")
  t.eq(UsageMerge.compactGauge(snap, preference: "7d")?.label, "7d gemini")
  t.eq(UsageMerge.compactGauge(snap, preference: "30d")?.label, "7d gemini")
  t.expect(UsageMerge.compactGauge(UsageSnapshot(agent: "x", gauges: []), preference: "5h") == nil)
  t.eq(UsageMerge.compactChoices(snap), ["5h", "7d"])
  t.eq(UsageMerge.compactOptions(snapshot: snap, saved: nil), ["auto", "5h", "7d"])
  t.eq(UsageMerge.compactOptions(snapshot: nil, saved: "7d"), ["auto", "7d"])
  t.eq(UsageMerge.compactOptions(snapshot: nil, saved: nil), ["auto"])
  let one = UsageSnapshot(agent: "x", gauges: [UsageGauge(label: "5h", percent: 1, resetsAt: nil)])
  t.eq(UsageMerge.compactOptions(snapshot: one, saved: "7d"), ["auto", "5h", "7d"])
  t.eq(UsageMerge.windowTitle("5h"), "5-hour")
  t.eq(UsageMerge.windowTitle("7d"), "Weekly")

  // old configs without the key load with the default
  let cfg = try JSONDecoder().decode(WalrusConfig.self, from: Data("{}".utf8))
  t.eq(cfg.usageCompactWindow, [:])
  var set = WalrusConfig()
  set.usageCompactWindow = ["agy": "5h"]
  let back = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(set))
  t.eq(back.usageCompactWindow["agy"], "5h")
}
