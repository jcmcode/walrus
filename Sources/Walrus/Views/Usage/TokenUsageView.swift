import Charts
import SwiftUI
import WalrusCore

/// Tokens and what they would cost on the API, by day, model, agent and project. The top of
/// Settings > Usage.
struct TokenUsageSections: View {
  @Environment(AppModel.self) private var model
  let store: TokenUsageStore
  @AppStorage("tokenUsageRange") private var savedRange = TokenUsageRange.month
  @AppStorage("tokenUsageGrouping") private var savedGrouping = TokenUsageGrouping.model
  @State private var showsAll = false
  @Environment(\.tokenUsagePreview) private var preview

  private static let shortList = 8

  private var range: Binding<TokenUsageRange> { preview.map { .constant($0.range) } ?? $savedRange }
  private var grouping: Binding<TokenUsageGrouping> { preview.map { .constant($0.grouping) } ?? $savedGrouping }

  var body: some View {
    let report = TokenUsageReport(store.rows, range: range.wrappedValue)
    SettingsSection(note: report.isEmpty ? (store.hasLoaded ? coverage(report) : nil) : Self.costNote) {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          SettingLabel(.tokenUsage)
          Spacer()
          Picker("Period", selection: range) {
            ForEach(TokenUsageRange.allCases, id: \.self) { Text($0.title).tag($0) }
          }
          .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        if report.isEmpty {
          empty
        } else {
          TokenUsageSummary(report: report)
          TokenUsageChart(report: report, name: agentName)
        }
        if let p = store.progress, p.total > 100 {
          ProgressView(value: Double(p.done), total: Double(p.total)) {
            Text("Reading session logs: \(p.done) of \(p.total)").settingsNote()
          }
        }
        if let error = store.error {
          Text("Couldn’t read usage: \(error)").settingsNote(Theme.red)
        }
      }
      .setting(.tokenUsage)
      .task {
        // Sessions keep running while the page is open.
        while !Task.isCancelled {
          await store.refresh()
          try? await Task.sleep(for: .seconds(30))
        }
      }
    }
    if !report.isEmpty {
      SettingsSection(note: coverage(report)) {
        breakdown(report)
      }
    }
  }

  // MARK: Breakdown

  @ViewBuilder private func breakdown(_ report: TokenUsageReport) -> some View {
    let groups = report.groups(by: grouping.wrappedValue)
    let shown = showsAll ? groups : Array(groups.prefix(Self.shortList))
    TokenUsageColumns {
      Picker("Group by", selection: grouping) {
        Text("Models").tag(TokenUsageGrouping.model)
        Text("Agents").tag(TokenUsageGrouping.agent)
        Text("Projects").tag(TokenUsageGrouping.project)
      }
      .pickerStyle(.segmented).labelsHidden().fixedSize()
    } values: {
      ["New input", "Cached", "Output", "API cost"].map { ($0, Theme.textMuted) }
    }
    ForEach(shown) { g in
      TokenUsageColumns {
        HStack(spacing: 7) {
          AgentLogo(agent: g.agent, size: 13)
          Text(title(g)).lineLimit(1).truncationMode(.middle).help(g.id)
        }
      } values: {
        [
          (TokenUsageText.tokens(g.tokens.newInput), Theme.textDim),
          (TokenUsageText.tokens(g.tokens.cached), Theme.textDim),
          (TokenUsageText.tokens(g.tokens.output), Theme.textDim),
          (g.cost.map(TokenUsageText.dollars) ?? "No price", g.cost == nil ? Theme.textMuted : Theme.text),
        ]
      }
      .accessibilityElement(children: .combine)
    }
    if groups.count > Self.shortList {
      Button(showsAll ? "Show fewer" : "Show all \(groups.count)") { showsAll.toggle() }
        .buttonStyle(.plain).foregroundStyle(Theme.accent)
    }
  }

  private func title(_ g: TokenUsageReport.Group) -> String {
    switch grouping.wrappedValue {
    case .model: TokenUsageText.model(g.id)
    case .agent: agentName(g.id)
    case .project: g.id
    }
  }

  private func agentName(_ id: String) -> String {
    model.config.agent(id)?.name ?? AgentSpec.defaults.first { $0.id == id }?.name ?? id.capitalized
  }

  // MARK: Words

  @ViewBuilder private var empty: some View {
    if store.error != nil, !store.isLoading {
      EmptyView()
    } else if store.isLoading || !store.hasLoaded {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Reading your agents’ session logs. The first time can take a minute.").settingsNote()
      }
    } else if store.rows.isEmpty {
      Text("No usage yet. Tokens show up here after you use Claude, Codex or Antigravity on this Mac.").settingsNote()
    } else {
      Text("Nothing used in this period.").settingsNote()
    }
  }

  private static let costNote =
    "What these tokens would cost at API list prices (\(ModelPrice.checked)). Your subscriptions don’t charge this."

  /// What is and isn't in the numbers.
  private func coverage(_ report: TokenUsageReport) -> String {
    var lines = ["Counts every Claude, Codex and Antigravity session on this Mac, including those outside Walrus."]
    if !report.unpriced.isEmpty {
      let names = report.unpriced.prefix(3).map(TokenUsageText.model).formatted(.list(type: .and))
      let more = report.unpriced.count > 3 ? " and \(report.unpriced.count - 3) more" : ""
      lines.append("The total leaves out \(names)\(more), which \(report.unpriced.count == 1 ? "has" : "have") no known list price.")
    }
    if model.config.agent("cursor") != nil { lines.append("Cursor doesn’t report token counts.") }
    if store.needZstd > 0 {
      lines.append("\(store.needZstd) older Codex logs are compressed. To include them, run “brew install zstd”.")
    }
    if store.failed > 0 {
      lines.append("\(store.failed) \(store.failed == 1 ? "log" : "logs") couldn’t be read and will be tried again.")
    }
    return lines.joined(separator: " ")
  }
}

/// The headline numbers.
private struct TokenUsageSummary: View {
  let report: TokenUsageReport

  var body: some View {
    let t = report.tokens
    HStack(alignment: .firstTextBaseline, spacing: 28) {
      figure(TokenUsageText.dollars(report.cost), "at API prices", size: 26)
      figure(TokenUsageText.tokens(t.total), "tokens", size: 26)
      Spacer(minLength: 0)
      if t.prompt > 0 {
        figure("\(Int((Double(t.cached) / Double(t.prompt) * 100).rounded(.down)))%", "of input from cache", size: 15)
      }
    }
  }

  private func figure(_ value: String, _ label: String, size: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(value).font(Theme.ui(size, .semibold)).foregroundStyle(Theme.text)
      Text(label).font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
    }
    .lineLimit(1).fixedSize()
    .accessibilityElement(children: .combine)
  }
}

/// Cost over time, stacked by agent. The line above it is the legend, and gives one bar's
/// numbers while the pointer is on it, so nothing covers the chart or moves.
private struct TokenUsageChart: View {
  let report: TokenUsageReport
  let name: (String) -> String
  @Environment(\.tokenUsagePreview) private var preview
  @State private var pointer: Date?

  var body: some View {
    let hovered = hoveredStart
    VStack(alignment: .leading, spacing: 8) {
      legend(hovered)
      Chart(report.bars) { bar in
        BarMark(
          x: .value("Date", bar.start, unit: report.unit), y: .value("API cost", bar.cost),
          width: .ratio(isWeek ? 0.5 : 0.75)
        )
        .foregroundStyle(Theme.agentColor(bar.agent))
        .opacity(hovered == nil || hovered == bar.start ? 1 : 0.35)
        .accessibilityLabel("\(period(bar.start)), \(name(bar.agent))")
        .accessibilityValue("\(TokenUsageText.dollars(bar.cost)), \(TokenUsageText.tokens(bar.tokens)) tokens")
      }
      .chartXScale(domain: report.span)
      .chartXSelection(value: $pointer)
      .chartXAxis {
        AxisMarks(values: .automatic(desiredCount: 6)) { _ in
          AxisValueLabel(format: report.unit == .month ? .dateTime.month(.abbreviated).year(.twoDigits) : .dateTime.month(.abbreviated).day(),
            centered: isWeek)
            .font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
        }
      }
      .chartYAxis {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
          AxisGridLine().foregroundStyle(Theme.border)
          AxisValueLabel {
            if let d = v.as(Double.self) {
              Text(d == 0 ? "$0" : d < 10 ? TokenUsageText.dollars(d) : "$" + Int(d).formatted())
                .font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
            }
          }
        }
      }
      .frame(height: 150)
    }
  }

  /// Few enough bars for each to have its own label.
  private var isWeek: Bool { report.span.upperBound.timeIntervalSince(report.span.lowerBound) < 9 * 86400 }

  private var hoveredStart: Date? {
    guard let date = preview?.pointer ?? pointer else { return nil }
    let start = Calendar.current.dateInterval(of: report.unit, for: date)?.start
    return report.bars.contains { $0.start == start } ? start : nil
  }

  private func legend(_ start: Date?) -> some View {
    let bars = report.bars.filter { $0.start == start }
    return HStack(spacing: 12) {
      ForEach(report.agents, id: \.self) { agent in
        HStack(spacing: 5) {
          RoundedRectangle(cornerRadius: 2).fill(Theme.agentColor(agent)).frame(width: 8, height: 8)
          Text(name(agent)).foregroundStyle(Theme.textDim)
          if start != nil {
            Text(TokenUsageText.dollars(bars.first { $0.agent == agent }?.cost ?? 0)).foregroundStyle(Theme.text)
          }
        }
      }
      Spacer(minLength: 0)
      if let start {
        let tokens = bars.reduce(0) { $0 + $1.tokens }
        Text("\(period(start)) · \(TokenUsageText.dollars(bars.reduce(0) { $0 + $1.cost })) · \(TokenUsageText.tokens(tokens))")
          .foregroundStyle(Theme.text)
      }
    }
    .font(Theme.ui(11)).monospacedDigit().lineLimit(1)
  }

  private func period(_ start: Date) -> String {
    switch report.unit {
    case .month: start.formatted(.dateTime.month(.wide).year())
    case .weekOfYear: "Week of " + start.formatted(.dateTime.month(.abbreviated).day())
    default: start.formatted(.dateTime.month(.abbreviated).day())
    }
  }
}

/// A row of the breakdown: a name, then right-aligned numbers in fixed columns.
private struct TokenUsageColumns<Label: View>: View {
  @ViewBuilder let label: Label
  let values: () -> [(String, Color)]

  init(@ViewBuilder label: () -> Label, values: @escaping () -> [(String, Color)]) {
    self.label = label()
    self.values = values
  }

  var body: some View {
    HStack(spacing: 8) {
      label.frame(maxWidth: .infinity, alignment: .leading)
      ForEach(Array(values().enumerated()), id: \.offset) { _, v in
        Text(v.0).font(Theme.ui(12)).monospacedDigit().foregroundStyle(v.1)
          .lineLimit(1).frame(width: 68, alignment: .trailing)
      }
    }
  }
}

/// Lets a snapshot pick what is shown without touching the user's saved choice.
struct TokenUsagePreview {
  var range: TokenUsageRange
  var grouping: TokenUsageGrouping
  var pointer: Date?
}

private struct TokenUsagePreviewKey: EnvironmentKey {
  static let defaultValue: TokenUsagePreview? = nil
}

extension EnvironmentValues {
  var tokenUsagePreview: TokenUsagePreview? {
    get { self[TokenUsagePreviewKey.self] }
    set { self[TokenUsagePreviewKey.self] = newValue }
  }
}
