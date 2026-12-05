import SwiftUI
import WalrusCore

/// The proposed sessions as cards. Approving starts a task right away in its own
/// worktree; after launch each card tracks its live thread.
struct RambleBoard: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let busy: Bool
  @State private var editing: RambleTask?
  @State private var showDismissed = false
  @State private var summaryExpanded = true
  @State private var offers: [AgentOffer] = []

  private var visible: [RambleTask] { ramble.visibleTasks }
  private var proposed: [RambleTask] { visible.filter { $0.status == .proposed } }
  private var dismissed: [RambleTask] { ramble.tasks.filter { $0.status == .dismissed } }

  /// "#n" labels follow board order.
  private func number(_ key: String) -> Int { (ramble.tasks.firstIndex { $0.key == key } ?? -1) + 1 }

  var body: some View {
    VStack(spacing: 0) {
      toolbar
      if busy {
        ProgressView().progressViewStyle(.linear).controlSize(.mini).tint(Theme.purple)
      } else {
        Hairline()
      }
      if visible.isEmpty && dismissed.isEmpty {
        empty
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            if let summary = ramble.summary, !summary.isEmpty { summaryCard(summary) }
            // Eager: a board holds a handful of variable-height cards, the shape that kept
            // lazy stacks re-laying themselves out (see TranscriptLayout).
            AdaptiveGrid(minimum: 310, maximum: 460, spacing: 12, fillsRows: true) {
              ForEach(visible) { task in
                RambleTaskCard(
                  ramble: ramble, task: task, number: number(task.key),
                  plannerBusy: busy, offer: offers.first { $0.id == task.agent },
                  edit: { editing = task })
              }
            }
            if !dismissed.isEmpty { dismissedSection }
          }
          .padding(14)
        }
      }
    }
    .sheet(item: $editing) { task in
      RambleTaskEditor(ramble: ramble, task: task, number: number(task.key))
        .environment(model)
    }
    .task(id: !busy && !proposed.isEmpty) {
      // Resizing cards measures both chip arrangements. Read the catalog once per plan,
      // outside layout, so a slow session host can't stall a window resize.
      guard !busy, !proposed.isEmpty else { return }
      offers = model.availableAgents.map { model.subagentCoordinator.offer(for: $0) }
      if let host = model.sessionHost, let fetched = try? await host.fetchOffers(), !Task.isCancelled {
        offers = fetched
      }
    }
  }

  private var toolbar: some View {
    HStack(spacing: 8) {
      Text("Proposed sessions")
        .font(Theme.ui(12, .semibold))
        .foregroundStyle(Theme.textDim)
        .fixedSize()
      if !visible.isEmpty {
        Text("\(visible.count)")
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .padding(.horizontal, 5).padding(.vertical, 1)
          .background(Theme.raised, in: Capsule())
      }
      Spacer()
      if !proposed.isEmpty {
        ViewThatFits(in: .horizontal) {
          Text("Each runs in its own worktree, in auto mode")
            .font(Theme.ui(10.5))
            .foregroundStyle(Theme.textFaint)
            .fixedSize()
          Color.clear.frame(width: 0, height: 0)
        }
        Button {
          model.approveAll(in: ramble.id)
        } label: {
          Label("Approve All (\(proposed.count))", systemImage: "checkmark.circle")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .fixedSize()
        .disabled(busy)
        .help(busy ? "Wait for the planner's revision; it may change these tasks" : "Start every proposed session now, each in its own worktree")
      }
    }
    .padding(.horizontal, 14).padding(.vertical, 8)
    .frame(height: 40)
  }

  private var empty: some View {
    VStack(spacing: 10) {
      Image(systemName: busy ? "sparkles" : "square.grid.2x2")
        .font(.system(size: 28, weight: .light))
        .foregroundStyle(Theme.textFaint)
      Text(busy ? "Untangling your ramble into sessions…" : "Proposed sessions appear here")
        .font(Theme.ui(13, .medium))
        .foregroundStyle(Theme.textDim)
      Text("Edit any of them, accept the planner's agent, model and effort, or approve them all.")
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textMuted)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 300)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func summaryCard(_ summary: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(Theme.snappy) { summaryExpanded.toggle() }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
            .rotationEffect(.degrees(summaryExpanded ? 90 : 0))
          Text("Planner's read").font(Theme.ui(11, .semibold))
        }
        .foregroundStyle(Theme.textMuted)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if summaryExpanded {
        Text(summary)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textDim)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.purple.opacity(0.18), lineWidth: 1))
  }

  private var dismissedSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(Theme.snappy) { showDismissed.toggle() }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
            .rotationEffect(.degrees(showDismissed ? 90 : 0))
          Text("Dismissed (\(dismissed.count))").font(Theme.ui(11, .semibold))
        }
        .foregroundStyle(Theme.textMuted)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if showDismissed {
        ForEach(dismissed) { t in
          HStack {
            Text(t.title).font(Theme.ui(12)).foregroundStyle(Theme.textMuted).strikethrough()
            Spacer()
            Button("Restore") { model.restoreTask(t.key, in: ramble.id) }
              .buttonStyle(.borderless).controlSize(.small)
              .disabled(busy)  // the planner's pending reply omits dismissed tasks
          }
        }
      }
    }
  }
}

// MARK: - Card

struct RambleTaskCard: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let task: RambleTask
  let number: Int
  /// While the planner revises, proposals can't be edited, dismissed or approved: its reply
  /// would overwrite the change, or revise a task that already started.
  var plannerBusy = false
  let offer: AgentOffer?
  let edit: () -> Void
  @State private var hover = false

  private var thread: ThreadInfo? { model.taskThread(task) }
  private var threadStatus: ThreadStatus? { thread.map { model.status(of: $0) } }
  private var editable: Bool { task.status == .proposed && !plannerBusy }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text("#\(number)")
          .font(Theme.mono(10.5, .semibold))
          .foregroundStyle(Theme.textMuted)
        if let phase = task.phase {
          Text(phase)
            .font(Theme.ui(10, .medium))
            .foregroundStyle(Theme.purple)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(Theme.purple.opacity(0.1), in: Capsule())
            .lineLimit(1)
        }
        if task.userEdited {
          Image(systemName: "pencil")
            .font(.system(size: 9))
            .foregroundStyle(Theme.textFaint)
            .help("Edited by you")
        }
        Spacer(minLength: 4)
        statusPill.fixedSize()
      }
      Text(task.title)
        .font(Theme.ui(13, .semibold))
        .foregroundStyle(Theme.text)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
      Text(Self.preview(task.prompt))
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textDim)
        .lineLimit(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
      optionChips
      if let n = Self.stepCount(task.prompt) {
        Label("\(n) steps in one session", systemImage: "list.number")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .help("Ordered work stays in one session, which can use subagents for independent steps")
      }
      if let err = task.launchError {
        Label(err, systemImage: "exclamationmark.triangle")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.red)
          .lineLimit(3)
      }
      Spacer(minLength: 0)
      footer
    }
    .padding(12)
    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(9)))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.corner(9))
        .stroke(borderColor, lineWidth: 1))
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(count: 2) { primaryOpen() }
    .contextMenu { menu }
  }

  private var borderColor: Color {
    switch task.status {
    case .launching: return Theme.amber.opacity(0.45)
    case .started: return Theme.accent.opacity(0.45)
    default: return hover ? Theme.borderStrong : Theme.border
    }
  }

  /// Markdown headings/emphasis stripped so the preview reads as prose.
  static func preview(_ prompt: String) -> String {
    prompt.split(separator: "\n", omittingEmptySubsequences: true)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .map { line in
        var l = line
        while l.hasPrefix("#") { l.removeFirst() }
        return l.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
          .trimmingCharacters(in: .whitespaces)
      }
      .filter { !["goal", "goal:", "context", "context:"].contains($0.lowercased()) && !$0.isEmpty }
      .joined(separator: " ")
  }

  /// Numbered items under a "Steps" heading in the prompt (nil without one).
  static func stepCount(_ prompt: String) -> Int? {
    var inSteps = false
    var n = 0
    for raw in prompt.split(separator: "\n", omittingEmptySubsequences: true) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "#*: ")).lowercased()
      if line.hasPrefix("#") || line.hasPrefix("**") {
        if inSteps { break }
        inSteps = bare == "steps"
        continue
      }
      if inSteps, let dot = line.firstIndex(of: "."), Int(line[..<dot]) != nil { n += 1 }
    }
    return n > 1 ? n : nil
  }

  // MARK: Status

  private var statusPill: some View {
    let (text, color, symbol) = statusInfo
    return HStack(spacing: 4) {
      if task.status == .launching {
        ProgressView().controlSize(.mini)
      } else {
        Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold))
      }
      Text(text).font(Theme.ui(10.5, .medium))
    }
    .foregroundStyle(color)
    .padding(.horizontal, 7).padding(.vertical, 2.5)
    .background(color.opacity(0.12), in: Capsule())
  }

  private var statusInfo: (String, Color, String) {
    switch task.status {
    case .proposed: return ("Proposed", Theme.textMuted, "circle.dashed")
    case .dismissed: return ("Dismissed", Theme.textFaint, "xmark")
    case .launching: return ("Starting", Theme.amber, "")
    case .started:
      guard thread != nil else { return ("Session deleted", Theme.textFaint, "trash") }
      if canResend { return ("Not sent", Theme.amber, "exclamationmark.circle") }
      switch threadStatus {
      case .working, .starting: return ("Running", Theme.accent, "circle.fill")
      case .needsInput: return ("Needs input", Theme.amber, "exclamationmark.circle.fill")
      case .error: return ("Error", Theme.red, "exclamationmark.triangle.fill")
      default: return ("Idle", Theme.textMuted, "circle")
      }
    }
  }

  // MARK: Options

  private var optionChips: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 5) {
        agentMenu
        modelMenu
        effortMenu
      }
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 5) {
          agentMenu
          effortMenu
        }
        modelMenu
      }
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .disabled(!editable)
    .help(task.rationale ?? "")
  }

  private var agentMenu: some View {
    let name = model.config.agent(task.agent)?.name ?? task.agent
    return Menu {
      ForEach(model.availableAgents) { a in
        Button(a.name) {
          model.updateTask(task.key, in: ramble.id) {
            guard $0.agent != a.id else { return }
            $0.agent = a.id
            $0.model = nil  // models and efforts differ per agent
            $0.effort = nil
            $0.userEdited = true
          }
        }
      }
    } label: {
      chip {
        AgentLogo(agent: task.agent, size: 9)
        Text(name)
      }
    }
    .accessibilityLabel("Agent, \(name)")
    .help(name)
  }

  private var modelMenu: some View {
    let name = task.model ?? "default"
    return Menu {
      Button("Agent default") { setModel(nil) }
      ForEach(offer?.models ?? []) { m in Button(m.name) { setModel(m.id) } }
    } label: {
      chip {
        Image(systemName: "cpu").font(.system(size: 8.5))
        Text(name)
      }
    }
    .accessibilityLabel("Model, \(name)")
    .help(name)
  }

  private var effortMenu: some View {
    let name = task.effort ?? "default"
    return Menu {
      Button("Agent default") { setEffort(nil) }
      ForEach(offer?.efforts(for: task.model) ?? ["low", "medium", "high"], id: \.self) { e in
        Button(e) { setEffort(e) }
      }
    } label: {
      chip {
        Image(systemName: "gauge.with.dots.needle.50percent").font(.system(size: 8.5))
        Text(name)
      }
    }
    .accessibilityLabel("Effort, \(name)")
    .help(name)
  }

  private func chip<C: View>(@ViewBuilder _ content: () -> C) -> some View {
    HStack(spacing: 4, content: content)
      .font(Theme.ui(10.5))
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 6).padding(.vertical, 2.5)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .lineLimit(1)
  }

  private func setModel(_ m: String?) {
    model.updateTask(task.key, in: ramble.id) {
      $0.model = m
      $0.userEdited = true
    }
  }

  private func setEffort(_ e: String?) {
    model.updateTask(task.key, in: ramble.id) {
      $0.effort = e
      $0.userEdited = true
    }
  }

  // MARK: Actions

  @ViewBuilder private var footer: some View {
    HStack(spacing: 6) {
      switch task.status {
      case .proposed:
        Button("Dismiss") { model.dismissTask(task.key, in: ramble.id) }
          .buttonStyle(.borderless)
          .disabled(plannerBusy)
        Spacer()
        Button("Edit", action: edit)
          .disabled(plannerBusy)
        Button("Approve") { model.approveTask(task.key, in: ramble.id) }
          .buttonStyle(.borderedProminent)
          .disabled(plannerBusy)
          .help(plannerBusy ? "Wait for the planner's revision; it may change this task" : "Start this session now, in a new worktree")
      case .launching:
        Spacer()
      case .started:
        if let b = thread?.branch {
          Label(b, systemImage: "arrow.triangle.branch")
            .font(Theme.mono(10))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
        }
        Spacer()
        if canResend {
          Button("Resend") { model.resendTaskPrompt(task.key, in: ramble.id) }
            .help("Its first prompt never went out (the app quit or the agent failed to start)")
        }
        if thread != nil {
          Button("Open") { primaryOpen() }
            .buttonStyle(.borderedProminent)
        }
      case .dismissed:
        Spacer()
        Button("Restore") { model.restoreTask(task.key, in: ramble.id) }
          .disabled(plannerBusy)
      }
    }
    .controlSize(.small)
    .font(Theme.ui(11.5))
  }

  /// Started, but the first prompt hasn't gone out and nothing is running or queued.
  private var canResend: Bool {
    guard task.status == .started, !task.dispatched, let t = thread else { return false }
    let s = model.existingSession(t.id)
    return s?.isBusy != true && s?.queued.isEmpty != false
  }

  private func primaryOpen() {
    if let t = thread {
      model.selection = t.id
    } else if editable {
      edit()
    }
  }

  @ViewBuilder private var menu: some View {
    if editable {
      Button("Edit…", action: edit)
      Button("Dismiss") { model.dismissTask(task.key, in: ramble.id) }
    }
    if editable {
      Button("Approve") { model.approveTask(task.key, in: ramble.id) }
    }
    if let t = thread { Button("Open Session") { model.selection = t.id } }
    Button("Copy Prompt") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(task.prompt, forType: .string)
    }
  }
}

/// Eager equivalent of `LazyVGrid(columns: [GridItem(.adaptive(minimum:maximum:), spacing:)],
/// spacing:)`: as many columns as fit at `minimum`, each at most `maximum` wide, the grid
/// centered, and each cell centered in its row like the lazy grid's.
struct AdaptiveGrid: Layout {
  var minimum: CGFloat
  var maximum: CGFloat
  var spacing: CGFloat
  /// Task cards share a leading edge with the summary and align their action rows.
  /// The theme picker centers its previews at their natural heights.
  var fillsRows = false

  private func columns(_ width: CGFloat, items: Int) -> (count: Int, width: CGFloat) {
    let fits = (width + spacing) / (minimum + spacing)
    // Clamped before converting: an ideal-size query can propose an enormous finite width.
    let capacity = fits.isFinite ? max(1, Int(min(fits, 1_000))) : 1
    let count = fillsRows ? min(capacity, max(1, items)) : capacity
    return (count, min(maximum, max(0, (width - spacing * CGFloat(count - 1)) / CGFloat(count))))
  }

  private func rowHeights(_ subviews: Subviews, count: Int, width: CGFloat) -> [CGFloat] {
    stride(from: 0, to: subviews.count, by: count).map { start in
      subviews[start..<min(start + count, subviews.count)]
        .map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        .max() ?? 0
    }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    // Unspecified or unbounded (an ideal-size query): ask for two columns' worth, the
    // way the lazy grid sizes itself.
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (minimum * 2 + spacing)
    let (count, column) = columns(width, items: subviews.count)
    let rows = rowHeights(subviews, count: count, width: column)
    return CGSize(width: width, height: rows.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let (count, column) = columns(bounds.width, items: subviews.count)
    let used = CGFloat(count) * column + CGFloat(count - 1) * spacing
    let x0 = bounds.minX + (fillsRows ? 0 : max(0, (bounds.width - used) / 2))
    var y = bounds.minY
    for (row, height) in rowHeights(subviews, count: count, width: column).enumerated() {
      for i in 0..<count {
        let index = row * count + i
        guard index < subviews.count else { break }
        subviews[index].place(
          at: CGPoint(x: x0 + CGFloat(i) * (column + spacing) + column / 2, y: y + height / 2),
          anchor: .center, proposal: ProposedViewSize(width: column, height: fillsRows ? height : nil))
      }
      y += height + spacing
    }
  }
}
