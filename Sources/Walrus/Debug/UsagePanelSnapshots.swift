import SwiftUI
import WalrusCore

/// Compact and expanded usage panel, including stale and empty states.
@MainActor
enum UsagePanelSnapshots: SnapshotArea {
  /// One reading per agent: near its limits, stale, and monthly.
  static func samples() -> [UsageSnapshot] {
    let now = Date()
    return [
      UsageSnapshot(
        agent: "claude",
        gauges: [
          UsageGauge(label: "5h", percent: 42, resetsAt: now.addingTimeInterval(7200)),
          UsageGauge(label: "7d", percent: 78, resetsAt: now.addingTimeInterval(172_800)),
          UsageGauge(label: "7d opus", percent: 91, resetsAt: now.addingTimeInterval(172_800)),
        ],
        updated: now.addingTimeInterval(-90)),
      UsageSnapshot(
        agent: "codex",
        gauges: [UsageGauge(label: "5h", percent: 18, resetsAt: now.addingTimeInterval(10_800))],
        updated: now.addingTimeInterval(-240)),
      UsageSnapshot(
        agent: "agy",
        gauges: [
          UsageGauge(label: "5h gemini", percent: 12, resetsAt: now.addingTimeInterval(9000)),
          UsageGauge(label: "7d gemini", percent: 64, resetsAt: now.addingTimeInterval(400_000)),
        ],
        updated: now.addingTimeInterval(-3 * 3600)),
      UsageSnapshot(
        agent: "cursor",
        gauges: [
          UsageGauge(label: "month", percent: 23, resetsAt: now.addingTimeInterval(500_000)),
          UsageGauge(label: "month api", percent: 9, resetsAt: now.addingTimeInterval(500_000)),
          UsageGauge(label: "month auto", percent: 31, resetsAt: now.addingTimeInterval(500_000)),
        ],
        updated: now.addingTimeInterval(-120)),
    ]
  }

  static func render(_ r: Snapshots.Renderer) {
    let snaps = samples()
    func panel(_ view: UsagePanel) -> some View {
      VStack(spacing: 0) { Hairline(); view }.background(Theme.sidebar)
    }
    r.shot("usage-compact", CGSize(width: 270, height: 60)) { panel(UsagePanel(overrideSnapshots: snaps, previewExpanded: false)) }
    r.shot("usage-expanded", CGSize(width: 270, height: 520), settle: 0.4) {
      panel(UsagePanel(overrideSnapshots: snaps, previewExpanded: true))
    }
    r.shot("usage-expanded-selected", CGSize(width: 270, height: 570), settle: 0.4) {
      panel(UsagePanel(overrideSnapshots: snaps, previewExpanded: true, previewSelected: "claude"))
    }
    r.shot("usage-expanded-cursor", CGSize(width: 270, height: 570), settle: 0.4) {
      panel(UsagePanel(overrideSnapshots: snaps, previewExpanded: true, previewSelected: "cursor"))
    }
    r.shot("usage-empty", CGSize(width: 270, height: 60)) { panel(UsagePanel(overrideSnapshots: [], previewExpanded: false)) }
  }
}
