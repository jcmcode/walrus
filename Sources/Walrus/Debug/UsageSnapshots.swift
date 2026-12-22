import SwiftUI
import WalrusCore

/// Banked-reset rows from the expanded usage panel, one per state, with seeded stores
/// (no agent is started and nothing can be spent).
@MainActor enum UsageSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let now = Date()
    let day: TimeInterval = 86400
    let usage = UsageSnapshot(
      agent: "codex", gauges: [UsageGauge(label: "7d", percent: 57, resetsAt: now.addingTimeInterval(5.4 * day))],
      updated: now.addingTimeInterval(-120))
    let two = BankedResets(
      agent: "codex", available: 2,
      credits: [
        BankedReset(id: "a", title: "Full reset", expiresAt: now.addingTimeInterval(5 * day + 3600)),
        BankedReset(id: "b", title: "Full reset", expiresAt: now.addingTimeInterval(18 * day)),
      ],
      updated: now.addingTimeInterval(-60))
    let soon = BankedResets(
      agent: "codex", available: 1,
      credits: [BankedReset(id: "a", title: "Full reset", expiresAt: now.addingTimeInterval(20 * 3600))],
      updated: now)
    let none = BankedResets(agent: "codex", available: 0, credits: [], updated: now)

    func store(_ seed: (BankedResetStore) -> Void) -> BankedResetStore {
      let s = BankedResetStore(
        providers: [
          SnapshotResetProvider(),
          UnsupportedResetProvider(agent: "claude", reason: BankedResetProviders.claudeReason),
          UnsupportedResetProvider(agent: "agy", reason: BankedResetProviders.agyReason),
        ], hub: nil)
      seed(s)
      return s
    }
    let rows: [(String, String, BankedResetStore)] = [
      ("available", "codex", store { $0.seed("codex", state: .loaded(two)) }),
      (
        "confirm", "codex",
        store { $0.seed("codex", state: .loaded(two), pending: two.confirmation(agentName: "Codex", usage: usage)) }
      ),
      (
        "applying", "codex",
        store {
          $0.seed(
            "codex", state: .loaded(two), pending: two.confirmation(agentName: "Codex", usage: usage), applying: true)
        }
      ),
      (
        "applied", "codex",
        store {
          $0.seed(
            "codex", state: .loaded(soon),
            result: .init(ok: true, message: "Reset applied · 1 reset left"))
        }
      ),
      ("expiring", "codex", store { $0.seed("codex", state: .loaded(soon)) }),
      ("none", "codex", store { $0.seed("codex", state: .loaded(none)) }),
      ("loading", "codex", store { $0.seed("codex", state: .loading) }),
      ("failed", "codex", store { $0.seed("codex", state: .failed("Codex CLI isn't installed")) }),
      ("claude", "claude", store { _ in }),
      ("agy", "agy", store { _ in }),
    ]
    r.shot("usage-resets", CGSize(width: 270, height: 840)) {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(rows, id: \.0) { label, agent, s in
          VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Theme.mono(8.5)).foregroundStyle(Theme.textFaint.opacity(0.6))
            let name = agent == "agy" ? "Antigravity" : agent.capitalized
            HStack(spacing: 5) {
              AgentLogo(agent: agent, size: 10)
              Text(name).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
            }
            BankedResetRow(agent: agent, name: name, usage: usage, now: now)
              .environment(\.bankedResetStore, s)
          }
        }
      }
      .frame(maxHeight: .infinity, alignment: .top)
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(Theme.sidebar)
    }
  }
}

/// Claims Codex-like support; never reached because seeded rows don't read.
private struct SnapshotResetProvider: BankedResetProvider {
  let agent = "codex"
  var support: BankedResetSupport { .apply }
  func read() throws -> BankedResets { throw BankedResetError.unsupported }
  func consume(creditID: String?, idempotencyKey: String) throws -> BankedResetOutcome {
    throw BankedResetError.unsupported
  }
}
