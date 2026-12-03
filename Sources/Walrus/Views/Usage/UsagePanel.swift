import SwiftUI
import WalrusCore

/// Plan usage at the bottom of the sidebar. Always shows one chip per agent — its logo
/// and the % of its most-constrained window — and expands to every window with bars,
/// reset times and freshness.
struct UsagePanel: View {
  @Environment(AppModel.self) private var model
  @AppStorage("usagePanelExpanded") private var expanded = false
  /// Fixed data for design snapshots; nil reads the live monitor.
  var overrideSnapshots: [UsageSnapshot]? = nil

  private var snapshots: [UsageSnapshot] { overrideSnapshots ?? monitor.snapshots }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { ctx in
      VStack(alignment: .leading, spacing: 8) {
        summary(now: ctx.date)
        if expanded, !snapshots.isEmpty {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(snapshots) { snap in
              UsageAgentDetail(snapshot: snap, name: displayName(snap.agent), now: ctx.date)
            }
          }
          .transition(.opacity)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(Theme.sidebar)
    .task(id: model.config.usageRefresh) {
      guard !Snapshots.isIsolatedRun, overrideSnapshots == nil else { return }
      monitor.start(interval: model.config.usageRefresh)
    }
  }

  private var monitor: UsageMonitor { model.usageMonitor }

  private func displayName(_ id: String) -> String {
    model.config.agents.first { $0.id == id }?.name ?? id.capitalized
  }

  /// The always-visible row: logo + headline % per agent, and the expand chevron.
  private func summary(now: Date) -> some View {
    HStack(spacing: 8) {
      summaryToggle(now: now)
      if expanded {
        Button {
          guard !Snapshots.isIsolatedRun, overrideSnapshots == nil else { return }
          monitor.refreshNow()
        } label: {
          Image(systemName: "arrow.clockwise")
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textFaint)
        }
        .buttonStyle(.plain)
        .help("Refresh usage now")
      }
    }
  }

  private func summaryToggle(now: Date) -> some View {
    Button {
      withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
    } label: {
      HStack(spacing: 12) {
        if snapshots.isEmpty {
          Text("No usage data yet").font(Theme.ui(11)).foregroundStyle(Theme.textFaint)
        } else {
          ForEach(snapshots) { snap in
            UsageChip(snapshot: snap, now: now)
          }
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.up")
          .font(.system(size: 8, weight: .bold))
          .rotationEffect(.degrees(expanded ? 180 : 0))
          .foregroundStyle(Theme.textFaint)
      }
      .frame(height: 16)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(expanded ? "Hide usage details" : "Show usage details")
  }
}

/// Snapshots older than this are probably out of date.
private func isStale(_ s: UsageSnapshot, now: Date) -> Bool {
  guard let u = s.updated else { return true }
  return now.timeIntervalSince(u) > 30 * 60
}

private func levelColor(_ percent: Double) -> Color {
  switch UsageMerge.level(percent: percent) {
  case .ok: return Theme.green
  case .warn: return Theme.amber
  case .critical: return Theme.red
  }
}

/// "7d fable" → "weekly · fable", "5h" → "5-hour".
private func describe(_ label: String) -> String {
  let p = UsageMerge.split(label)
  let w = UsageMerge.windowName(p.window)
  return p.scope.map { "\(w) · \($0)" } ?? w
}

private func gaugeSummary(_ g: UsageGauge, now: Date) -> String {
  var s = String(format: "%@: %.0f%% used", describe(g.label), g.percent)
  if let r = g.resetsAt { s += ", resets in \(UsageMerge.resetsIn(r, now: now))" }
  return s
}

private struct UsageChip: View {
  let snapshot: UsageSnapshot
  let now: Date

  var body: some View {
    let head = UsageMerge.headline(snapshot)
    let stale = isStale(snapshot, now: now)
    HStack(spacing: 4) {
      AgentLogo(agent: snapshot.agent, size: 11)
        .opacity(stale ? 0.5 : 1)
      Text(head.map { "\(Int($0.percent.rounded()))%" } ?? "–")
        .font(Theme.mono(10.5, .medium)).monospacedDigit()
        .foregroundStyle(head.map { $0.percent >= 60 ? levelColor($0.percent) : Theme.textDim } ?? Theme.textMuted)
        .opacity(stale ? 0.6 : 1)
    }
    .help(tooltip(head, stale: stale))
  }

  private func tooltip(_ head: UsageGauge?, stale: Bool) -> String {
    var lines = [snapshot.agent]
    lines += snapshot.gauges.map { gaugeSummary($0, now: now) }
    if let u = snapshot.updated {
      lines.append((stale ? "Stale — updated " : "Updated ") + UsageMerge.ago(u, now: now))
    }
    return lines.joined(separator: "\n")
  }
}

private struct UsageAgentDetail: View {
  let snapshot: UsageSnapshot
  let name: String
  let now: Date

  var body: some View {
    let stale = isStale(snapshot, now: now)
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 5) {
        AgentLogo(agent: snapshot.agent, size: 10)
        Text(name).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
        Spacer()
        if let u = snapshot.updated {
          HStack(spacing: 3) {
            if stale { Image(systemName: "clock.badge.exclamationmark").font(.system(size: 8.5)) }
            Text(UsageMerge.ago(u, now: now))
          }
          .font(Theme.mono(9.5))
          .foregroundStyle(stale ? Theme.amber.opacity(0.8) : Theme.textFaint)
          .help((stale ? "Stale — " : "") + "updated \(u.formatted(date: .abbreviated, time: .shortened))")
        }
      }
      ForEach(snapshot.gauges) { g in
        UsageBar(gauge: g, now: now, dim: stale)
      }
    }
  }
}

private struct UsageBar: View {
  let gauge: UsageGauge
  let now: Date
  var dim = false

  var body: some View {
    let color = levelColor(gauge.percent)
    HStack(spacing: 6) {
      Text(gauge.label)
        .font(Theme.mono(10)).foregroundStyle(Theme.textMuted)
        .frame(width: 84, alignment: .leading)
        .lineLimit(1).truncationMode(.tail)
      ZStack(alignment: .leading) {
        Rectangle().fill(Theme.raised)
        GeometryReader { geo in
          Rectangle().fill(color.opacity(dim ? 0.5 : 0.9))
            .frame(width: geo.size.width * min(max(gauge.percent, 0), 100) / 100)
        }
      }
      .frame(height: 3)
      .clipShape(Capsule())
      Text("\(Int(gauge.percent.rounded()))%")
        .font(Theme.mono(10)).monospacedDigit()
        .foregroundStyle(gauge.percent >= 60 ? color : Theme.textDim)
        .frame(width: 30, alignment: .trailing)
      Text(gauge.resetsAt.map { UsageMerge.resetsIn($0, now: now) } ?? "")
        .font(Theme.mono(9.5)).monospacedDigit()
        .foregroundStyle(Theme.textFaint)
        .frame(width: 40, alignment: .trailing)
        .lineLimit(1)
    }
    .contentShape(Rectangle())
    .help(tooltip)
  }

  private var tooltip: String {
    var s = String(format: "%@: %.1f%% used", describe(gauge.label), gauge.percent)
    if let r = gauge.resetsAt {
      s += " · resets in \(UsageMerge.resetsIn(r, now: now)) (\(r.formatted(date: .abbreviated, time: .shortened)))"
    }
    return s
  }
}
