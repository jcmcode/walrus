import Foundation
import WalrusCore

func usageMonitorTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-usage-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = dir.appendingPathComponent("cache")
    let input = dir.appendingPathComponent("samples.json")
    let agent = "example"
    let time = Date(timeIntervalSince1970: 1_700_000_000)
    func gauge(_ label: String, _ percent: Double) -> UsageGauge { UsageGauge(label: label, percent: percent) }
    @MainActor func launch(_ hub: UsageHub) -> UsageMonitor {
      let monitor = UsageMonitor(hub: hub, cacheDir: cache) {
        guard let data = try? Data(contentsOf: input) else { return [] }
        return (try? JSONDecoder().decode([UsageSnapshot].self, from: data)) ?? []
      }
      monitor.probeAgents = []
      monitor.start(interval: 3600)
      return monitor
    }
    func eventually(_ reason: String, _ ready: () -> Bool) {
      t.expect(spin(3, until: ready), reason)
    }
    @MainActor func expectSaved(_ monitor: UsageMonitor, _ gauges: [UsageGauge]) {
      eventually("display and cache should both contain \(gauges)") {
        monitor.snapshots.first?.gauges == gauges && UsageCache.load(agent: agent, dir: cache)?.gauges == gauges
      }
    }
    func sample(_ gauges: [UsageGauge], _ offset: Double) throws {
      let complete = UsageSnapshot(agent: agent, gauges: gauges, updated: time.addingTimeInterval(offset))
      try JSONEncoder().encode([complete]).write(to: input, options: .atomic)
    }

    let background = UsageMonitor(hub: UsageHub(), cacheDir: dir.appendingPathComponent("background")) {
      [UsageSnapshot(agent: "codex", gauges: [UsageGauge(label: "5h", percent: 93)], updated: time)]
    }
    background.probeAgents = []
    background.probesPaused = true
    background.start(interval: 5)
    eventually("local limit reaches the UI while scheduled probes are paused") {
      background.snapshots.first?.gauges.first?.percent == 93
    }
    background.stop()

    let firstHub = UsageHub()
    let first = launch(firstHub)
    firstHub.report(agent: agent, gauge: gauge("5h", 10), at: time)
    expectSaved(first, [gauge("5h", 10)])
    firstHub.report(agent: agent, gauge: gauge("7d", 70), at: time.addingTimeInterval(0.875))
    expectSaved(first, [gauge("5h", 10), gauge("7d", 70)])
    first.stop()

    // The old 5h can advance independently of the newer cached 7d, even within one second.
    let secondHub = UsageHub()
    let second = launch(secondHub)
    secondHub.report(agent: agent, gauge: gauge("five_hour", 11), at: time.addingTimeInterval(0.25))
    secondHub.report(agent: agent, gauge: gauge("7d", 64), at: time.addingTimeInterval(0.5))
    secondHub.report(agent: agent, gauge: gauge("spend", 4), at: time.addingTimeInterval(0.5))
    expectSaved(second, [gauge("5h", 11), gauge("7d", 70), gauge("spend", 4)])

    // A complete read between the live events defines the windows and refreshes only older readings.
    try sample([gauge("5h", 20), gauge("7d", 22), gauge("7d extra", 30)], 0.5)
    second.refreshNow()
    expectSaved(second, [gauge("5h", 20), gauge("7d", 70), gauge("7d extra", 30)])
    t.eq(second.snapshots.first?.updated, time.addingTimeInterval(0.875))
    secondHub.report(agent: agent, gauge: gauge("5h", 21), at: time.addingTimeInterval(0.5625))
    expectSaved(second, [gauge("5h", 21), gauge("7d", 70), gauge("7d extra", 30)])

    // A switched-off agent drops out of the display but keeps its cache, so turning
    // it back on shows the last reading right away.
    second.shownAgents = ["someone-else"]
    eventually("hidden agent leaves the display") { second.snapshots.isEmpty }
    t.eq(UsageCache.load(agent: agent, dir: cache)?.gauges, [gauge("5h", 21), gauge("7d", 70), gauge("7d extra", 30)])
    second.shownAgents = [agent]
    eventually("shown again") { second.snapshots.first?.agent == agent }
    second.shownAgents = nil
    try sample([gauge("5h", 25), gauge("7d", 28)], 0.625)
    second.refreshNow()
    expectSaved(second, [gauge("5h", 25), gauge("7d", 70)])
    second.stop()

    // Relaunch from a complete sample with a newer overlay. A later file still replaces the base.
    try FileManager.default.removeItem(at: input)
    let third = launch(UsageHub())
    expectSaved(third, [gauge("5h", 25), gauge("7d", 70)])
    let expired = UsageGauge(label: "5h", percent: 31, resetsAt: time)
    try sample([expired, gauge("7d", 34)], 0.75)
    third.refreshNow()
    eventually("elapsed windows roll only for display") {
      third.snapshots.first?.gauges == [gauge("5h", 0), gauge("7d", 70)]
        && UsageCache.load(agent: agent, dir: cache)?.gauges == [expired, gauge("7d", 70)]
    }
    t.eq(UsageCache.load(agent: agent, dir: cache)?.updated, time.addingTimeInterval(0.875))
    third.stop()

    // Old releases wrote an ISO-8601 display snapshot with no way to recover its sources.
    try FileManager.default.removeItem(at: input)
    let old = UsageSnapshot(agent: agent, gauges: [gauge("5h", 51)], updated: time.addingTimeInterval(100))
    let legacyEncoder = JSONEncoder()
    legacyEncoder.dateEncodingStrategy = .iso8601
    try legacyEncoder.encode(old).write(to: cache.appendingPathComponent(agent + ".json"), options: .atomic)
    let legacyHub = UsageHub()
    let legacy = launch(legacyHub)
    expectSaved(legacy, old.gauges)
    legacyHub.report(agent: agent, gauge: gauge("7d", 60), at: time.addingTimeInterval(2))
    expectSaved(legacy, [gauge("5h", 51), gauge("7d", 60)])
    try sample([gauge("7d", 18), gauge("7d extra", 22)], 1)
    legacy.refreshNow()
    expectSaved(legacy, [gauge("7d", 60), gauge("7d extra", 22)])
    legacy.stop()
  }
}

func usageNumericTests(_ t: T) throws {
  func codex(_ primary: [String: Any]) throws -> UsageSnapshot? {
    let limits: [String: Any] = ["primary": primary, "secondary": ["used_percent": 25, "window_minutes": 10080]]
    let data = try JSONSerialization.data(withJSONObject: ["payload": ["type": "token_count", "rate_limits": limits]])
    return UsageReaders.parseCodex(jsonl: String(decoding: data, as: UTF8.self))
  }
  for bad in ["NaN", "Infinity", "-1", "1e308", "4.5", "0"] {
    t.eq(try codex(["window_minutes": bad, "used_percent": 5])?.gauges.map(\.label), ["7d"])
  }
  for bad in ["NaN", "Infinity", "-1", "1e308", "101"] {
    t.eq(try codex(["used_percent": bad])?.gauges.map(\.label), ["7d"])
  }
  t.eq(try codex(["used_percent": true])?.gauges.map(\.label), ["7d"])
  let valid = try codex(["window_minutes": "300", "used_percent": "0", "resets_at": "1e308", "resets_in_seconds": "Inf"])
  t.eq(valid?.gauges.first, UsageGauge(label: "5h", percent: 0))
  let data = Data(#"{"five_hour":{"used_percent":"NaN"},"seven_day":{"percent":"100","resets_at":"1e300"},"captured_at":"Infinity"}"#.utf8)
  let fallback = Date(timeIntervalSince1970: 1_700_000_000)
  let claude = UsageReaders.parseClaudeLimits(data, fallbackDate: fallback)
  t.eq(claude?.gauges, [UsageGauge(label: "7d", percent: 100)])
  t.eq(claude?.updated, fallback)
  t.eq(UsageMerge.resetsIn(Date(timeIntervalSince1970: 1e300), now: fallback), "–")
  t.eq(UsageMerge.ago(Date(timeIntervalSince1970: -1e300), now: fallback), "–")
}
