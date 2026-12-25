import SwiftUI
import WalrusCore

/// Compact and expanded usage panel, including stale and empty states.
@MainActor
enum UsagePanelSnapshots: SnapshotArea {
  /// One reading per agent: near its limits, stale, and monthly.
  static func samples() -> [UsageSnapshot] {
    let now = Date()
    /// Each gauge is its label, percent used and seconds until it resets.
    func reading(_ agent: String, age: TimeInterval, _ gauges: [(String, Double, TimeInterval)]) -> UsageSnapshot {
      UsageSnapshot(
        agent: agent,
        gauges: gauges.map { UsageGauge(label: $0.0, percent: $0.1, resetsAt: now.addingTimeInterval($0.2)) },
        updated: now.addingTimeInterval(-age))
    }
    return [
      reading("claude", age: 90, [("5h", 42, 7200), ("7d", 78, 172_800), ("7d opus", 91, 172_800)]),
      reading("codex", age: 240, [("5h", 18, 10_800)]),
      reading("agy", age: 3 * 3600, [("5h gemini", 12, 9000), ("7d gemini", 64, 400_000)]),
      reading("cursor", age: 120, [("month", 23, 500_000), ("month api", 9, 500_000), ("month auto", 31, 500_000)]),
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
