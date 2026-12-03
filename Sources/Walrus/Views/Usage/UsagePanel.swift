import SwiftUI
import WalrusCore

/// Plan usage at the bottom of the sidebar. Always shows one chip per agent — its logo
/// and the % of its most-constrained window — and expands to every window with bars,
/// reset times and freshness.
struct UsagePanel: View {
  @Environment(AppModel.self) private var model
  @AppStorage("usagePanelExpanded") private var expanded = false
  /// The agent whose detail area is open (one at a time keeps the panel short).
  @State private var selectedAgent: String?
  /// Fixed data for design snapshots; nil reads the live monitor.
  var overrideSnapshots: [UsageSnapshot]? = nil
  /// Snapshot-only: render expanded, with this agent's detail open.
  var previewExpanded: Bool? = nil

  init(overrideSnapshots: [UsageSnapshot]? = nil, previewExpanded: Bool? = nil, previewSelected: String? = nil) {
    self.overrideSnapshots = overrideSnapshots
    self.previewExpanded = previewExpanded
    _selectedAgent = State(initialValue: previewSelected)
  }

  private var snapshots: [UsageSnapshot] { overrideSnapshots ?? monitor.snapshots }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { ctx in
      VStack(alignment: .leading, spacing: 8) {
        summary(now: ctx.date)
        if isExpanded, !snapshots.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(snapshots) { snap in
              UsageAgentDetail(
                snapshot: snap, name: displayName(snap.agent), now: ctx.date,
                selected: selectedAgent == snap.agent
              ) {
                withAnimation(.easeInOut(duration: 0.18)) {
                  selectedAgent = selectedAgent == snap.agent ? nil : snap.agent
                }
              }
            }
          }
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .clipped()
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(Theme.sidebar)
    // A disabled agent's snapshot disappears; drop the stale selection so the next tap
    // selects normally instead of first toggling a phantom id.
    .onChange(of: snapshots.map(\.agent)) { _, agents in
      if let id = selectedAgent, !agents.contains(id) { selectedAgent = nil }
    }
    .task(id: model.config.usageRefresh) {
      guard !Snapshots.isIsolatedRun, overrideSnapshots == nil else { return }
      monitor.start(interval: model.config.usageRefresh)
    }
  }

  private var isExpanded: Bool { previewExpanded ?? expanded }

  private var monitor: UsageMonitor { model.usageMonitor }

  private func displayName(_ id: String) -> String {
    model.config.agents.first { $0.id == id }?.name ?? id.capitalized
  }

  /// The always-visible row: logo + headline % per agent, and the expand chevron.
  private func summary(now: Date) -> some View {
    HStack(spacing: 8) {
      summaryToggle(now: now)
      if isExpanded {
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
      withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
    } label: {
      HStack(spacing: 12) {
        if snapshots.isEmpty {
          Text("No usage data yet").font(Theme.ui(11)).foregroundStyle(Theme.textFaint)
        } else {
          ForEach(snapshots) { snap in
            UsageChip(snapshot: snap, now: now, window: model.config.usageCompactWindow[snap.agent])
          }
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.up")
          .font(.system(size: 8, weight: .bold))
          .rotationEffect(.degrees(isExpanded ? 180 : 0))
          .foregroundStyle(Theme.textFaint)
      }
      .frame(height: 16)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(isExpanded ? "Hide usage details" : "Show usage details")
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
  /// Configured window token (Settings → Usage); nil → the most-constrained window.
  var window: String? = nil

  var body: some View {
    let head = UsageMerge.compactGauge(snapshot, preference: window)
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

/// One agent in the expanded panel: a header row (tap to select) over its windows. The
/// selected agent opens a detail area with exact reset times and `UsageAgentExtras`.
private struct UsageAgentDetail: View {
  let snapshot: UsageSnapshot
  let name: String
  let now: Date
  let selected: Bool
  let onToggle: () -> Void
  @State private var hovering = false

  var body: some View {
    let stale = isStale(snapshot, now: now)
    VStack(alignment: .leading, spacing: 0) {
      Button(action: onToggle) { header(stale: stale) }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
      if snapshot.gauges.isEmpty {
        Text(snapshot.updated == nil ? "No usage data yet" : "No limits reported")
          .font(Theme.ui(10.5)).foregroundStyle(Theme.textFaint)
          .padding(.horizontal, 8).padding(.bottom, 8)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(snapshot.gauges) { g in
            UsageBar(gauge: g, now: now, dim: stale, showExact: selected)
          }
        }
        .padding(.horizontal, 8).padding(.bottom, 8)
      }
      if selected {
        VStack(alignment: .leading, spacing: 6) {
          Hairline()
          UsageAgentExtras(snapshot: snapshot, name: name, now: now)
        }
        .padding(.horizontal, 8).padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .top)))
      }
    }
    .background(
      RoundedRectangle(cornerRadius: Theme.radiusLarge)
        .fill(selected ? Theme.selected : hovering ? Theme.raised.opacity(0.6) : Theme.panel.opacity(0.6)))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radiusLarge)
        .strokeBorder(selected ? Theme.borderStrong : Theme.border, lineWidth: 0.5))
    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .contentShape(Rectangle())
  }

  private func header(stale: Bool) -> some View {
    HStack(spacing: 6) {
      AgentLogo(agent: snapshot.agent, size: 11)
      Text(name).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text)
      Spacer(minLength: 4)
      if let u = snapshot.updated {
        HStack(spacing: 3) {
          if stale { Image(systemName: "clock.badge.exclamationmark").font(.system(size: 8.5)) }
          Text(UsageMerge.ago(u, now: now))
        }
        .font(Theme.mono(9.5))
        .foregroundStyle(stale ? Theme.amber.opacity(0.85) : Theme.textFaint)
        .help((stale ? "Stale — " : "") + "updated \(u.formatted(date: .abbreviated, time: .shortened))")
      }
      Image(systemName: "chevron.down")
        .font(.system(size: 7.5, weight: .bold))
        .rotationEffect(.degrees(selected ? 180 : 0))
        .foregroundStyle(Theme.textFaint)
    }
    .padding(.horizontal, 8).padding(.vertical, 7)
    .contentShape(Rectangle())
  }
}

/// Slot for per-agent extras shown in the selected agent's detail area (e.g. banked
/// resets with an Apply action). Add agent-specific views here.
private struct UsageAgentExtras: View {
  let snapshot: UsageSnapshot
  let name: String
  let now: Date

  var body: some View {
    BankedResetRow(agent: snapshot.agent, name: name, usage: snapshot, now: now)
  }
}

private struct UsageBar: View {
  let gauge: UsageGauge
  let now: Date
  var dim = false
  /// Also spell out the absolute reset time.
  var showExact = false

  var body: some View {
    let color = levelColor(gauge.percent)
    let pct = min(max(gauge.percent, 0), 100)
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(describe(gauge.label))
          .font(Theme.ui(10.5)).foregroundStyle(Theme.textDim)
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 4)
        Text(resetText)
          .font(Theme.mono(9.5)).monospacedDigit()
          .foregroundStyle(Theme.textFaint).lineLimit(1)
        Text("\(Int(gauge.percent.rounded()))%")
          .font(Theme.mono(10.5, .medium)).monospacedDigit()
          .foregroundStyle(gauge.percent >= 60 ? color : Theme.textDim)
          .frame(width: 34, alignment: .trailing)
      }
      GeometryReader { geo in
        ZStack(alignment: .leading) {
          Capsule().fill(Theme.raised)
          Capsule().fill(color.opacity(dim ? 0.5 : 0.9))
            .frame(width: max(pct > 0 ? 3 : 0, geo.size.width * pct / 100))
        }
      }
      .frame(height: 4)
      if showExact, let r = gauge.resetsAt {
        Text("Resets " + r.formatted(date: .abbreviated, time: .shortened))
          .font(Theme.mono(9)).foregroundStyle(Theme.textFaint)
      }
    }
    .help(tooltip)
  }

  private var resetText: String {
    gauge.resetsAt.map { "resets in " + UsageMerge.resetsIn($0, now: now) } ?? ""
  }

  private var tooltip: String {
    var s = String(format: "%@: %.1f%% used", describe(gauge.label), gauge.percent)
    if let r = gauge.resetsAt {
      s += " · resets in \(UsageMerge.resetsIn(r, now: now)) (\(r.formatted(date: .abbreviated, time: .shortened)))"
    }
    return s
  }
}
