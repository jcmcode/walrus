import SwiftUI
import WalrusCore

private struct BankedResetStoreKey: EnvironmentKey {
  static let defaultValue: BankedResetStore? = nil
}

extension EnvironmentValues {
  /// Overrides the app's `BankedResetStore` (design snapshots seed their own).
  var bankedResetStore: BankedResetStore? {
    get { self[BankedResetStoreKey.self] }
    set { self[BankedResetStoreKey.self] = newValue }
  }
}

/// One agent's banked usage resets inside the expanded usage panel: how many it holds and
/// when the next expires, with Apply → an inline confirmation that says exactly what gets
/// spent. Agents whose resets Walrus can't read show one faint line whose tooltip says why.
/// Self-contained so the usage panel only needs one line to host it.
struct BankedResetRow: View {
  @Environment(AppModel.self) private var model
  @Environment(\.bankedResetStore) private var override
  let agent: String
  let name: String
  /// The agent's current gauges, quoted in the confirmation.
  var usage: UsageSnapshot? = nil
  let now: Date

  private var store: BankedResetStore { override ?? model.bankedResets }

  var body: some View {
    let support = store.support(for: agent)
    VStack(alignment: .leading, spacing: 5) {
      if support.canRead {
        summaryLine(support)
        if let pending = store.pending[agent] {
          confirmBox(pending)
        }
        if let result = store.results[agent] {
          resultLine(result)
        }
      } else {
        unsupportedLine(support.reason ?? "")
      }
    }
    .padding(.top, 1)
    .task(id: agent) {
      if override == nil { await store.refresh(agent) }
    }
  }

  // MARK: lines

  @ViewBuilder
  private func summaryLine(_ support: BankedResetSupport) -> some View {
    switch store.state(for: agent) {
    case .idle, .loading:
      caption("Checking banked resets…", color: Theme.textFaint)
    case .failed(let error):
      Button {
        Task { await store.refresh(agent, force: true) }
      } label: {
        caption("Couldn't read banked resets", color: Theme.textFaint, icon: "exclamationmark.circle")
      }
      .buttonStyle(.plain)
      .help("\(error)\nClick to try again.")
    case .loaded(let resets):
      HStack(spacing: 6) {
        Button {
          Task { await store.refresh(agent, force: true) }
        } label: {
          caption(
            resets.summary(now: now),
            color: resets.available == 0 ? Theme.textFaint : resets.expiresSoon(now: now) ? Theme.amber : Theme.textDim)
        }
        .buttonStyle(.plain)
        .disabled(store.applying.contains(agent) || store.isReading(agent))
        .help(tooltip(resets, support: support))
        Spacer(minLength: 4)
        if resets.available > 0 {
          applyButton(support)
        }
      }
    }
  }

  @ViewBuilder
  private func applyButton(_ support: BankedResetSupport) -> some View {
    let busy = store.applying.contains(agent)
    if busy {
      ProgressView().controlSize(.mini).help("Applying the reset…")
    } else if store.pending[agent] == nil {
      Button {
        withAnimation(Theme.snappy) {
          _ = store.requestConfirmation(agent, agentName: name, usage: usage)
        }
      } label: {
        pill("Apply", fg: support.canApply ? Theme.text : Theme.textFaint, bg: Theme.raised)
      }
      .buttonStyle(.plain)
      .disabled(!support.canApply)
      .help(support.canApply ? "Spend one banked reset to refill \(name)'s limits (asks first)" : support.reason ?? "")
    }
  }

  private func confirmBox(_ c: BankedResetConfirmation) -> some View {
    let busy = store.applying.contains(agent)
    let retry = store.results[agent]?.ok == false
    return VStack(alignment: .leading, spacing: 6) {
      Text(c.title)
        .font(Theme.ui(11, .semibold)).foregroundStyle(Theme.text)
      Text(c.message)
        .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 6) {
        Spacer(minLength: 0)
        Button {
          withAnimation(Theme.snappy) { store.cancel(agent) }
        } label: {
          pill("Keep it", fg: Theme.textDim, bg: Theme.raised)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .disabled(busy)
        Button {
          Task { await store.apply(c) }
        } label: {
          pill(retry ? "Retry" : c.actionLabel, fg: Theme.onAccent, bg: Theme.accent)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .help("Spends the reset now. This can't be undone.")
      }
    }
    .padding(8)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border))
    .transition(.opacity)
  }

  private func resultLine(_ r: BankedResetStore.Result) -> some View {
    caption(
      r.message, color: r.ok ? Theme.green : Theme.amber,
      icon: r.ok ? "checkmark.circle" : "exclamationmark.triangle")
      .help(r.message)
  }

  private func unsupportedLine(_ reason: String) -> some View {
    HStack(spacing: 4) {
      caption(
        store.knows(agent) ? "Resets via \(name)'s Terminal UI" : "Banked resets not supported",
        color: Theme.textFaint)
      Image(systemName: "info.circle").font(.system(size: 8.5)).foregroundStyle(Theme.textFaint)
    }
    .contentShape(Rectangle())
    .help(reason)
  }

  // MARK: pieces

  private func caption(_ text: String, color: Color, icon: String = "arrow.counterclockwise.circle") -> some View {
    HStack(spacing: 4) {
      Image(systemName: icon).font(.system(size: 9))
      Text(text).font(Theme.mono(10)).lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
    }
    .foregroundStyle(color)
    .contentShape(Rectangle())
  }

  private func pill(_ text: String, fg: Color, bg: Color) -> some View {
    Text(text)
      .font(Theme.ui(10.5, .medium))
      .foregroundStyle(fg)
      .padding(.horizontal, 8)
      .padding(.vertical, 2.5)
      .background(bg, in: Capsule())
      .overlay(Capsule().strokeBorder(Theme.border))
      .contentShape(Capsule())
  }

  private func tooltip(_ r: BankedResets, support: BankedResetSupport) -> String {
    var lines: [String] = []
    for c in r.credits {
      var s = "• " + (c.title ?? "Reset")
      s += c.expiresAt.map { ", expires \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ", doesn't expire"
      lines.append(s)
    }
    if r.available > r.credits.count {
      let more = r.available - r.credits.count
      lines.append(r.credits.isEmpty ? "\(name) reported \(r.available) without details" : "+ \(more) more without details")
    }
    if let reason = support.reason { lines.append(reason) }
    lines.append("Checked \(UsageMerge.ago(r.updated, now: now)). Click to check again.")
    return lines.joined(separator: "\n")
  }
}
