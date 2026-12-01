import Foundation
import Observation

/// Live usage figures pushed by running agents (e.g. Claude's rate-limit info arrives
/// inside ACP usage_update `_meta`, one window per event). The monitor overlays these
/// on the complete snapshots from probes and file readers.
@MainActor
@Observable
public final class UsageHub {
  public static let shared = UsageHub()

  /// agent id → latest gauges reported live by that agent
  public private(set) var live: [String: UsageSnapshot] = [:]
  /// agent id → label → when that gauge was last reported (each event carries one window).
  public private(set) var observed: [String: [String: Date]] = [:]

  /// A separate hub (e.g. for sample data that must never reach the real cache).
  public init() {}

  public func report(agent: String, gauge raw: UsageGauge, at now: Date = Date()) {
    // Normalize so live labels match the /usage probe's ("7d fable", not "7d_fable").
    var gauge = raw
    gauge.label = UsageMerge.normalizeLabel(raw.label)
    guard (0...100).contains(gauge.percent) else { return }
    if let previous = observed[agent]?[gauge.label], previous > now { return }
    var snap = live[agent] ?? UsageSnapshot(agent: agent, gauges: [])
    snap.gauges.removeAll { $0.label == gauge.label }
    snap.gauges.append(gauge)
    snap.gauges = UsageMerge.sorted(snap.gauges)
    snap.updated = max(snap.updated ?? now, now)
    live[agent] = snap
    observed[agent, default: [:]][gauge.label] = now
  }

  /// The agent's live gauges, each with its own report time.
  public func liveGauges(_ agent: String) -> [UsageMerge.Live] {
    guard let snap = live[agent] else { return [] }
    let seen = observed[agent] ?? [:]
    return snap.gauges.map { UsageMerge.Live(gauge: $0, at: seen[$0.label] ?? snap.updated ?? .distantPast) }
  }
}
