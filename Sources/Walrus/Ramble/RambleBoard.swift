import SwiftUI
import WalrusCore

/// The proposed sessions as cards. Approving starts a task (or queues it behind its
/// dependencies); after launch each card tracks its live thread.
struct RambleBoard: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let busy: Bool
  @State private var editing: RambleTask?
  @State private var showDismissed = false
  @State private var summaryExpanded = true

  private var visible: [RambleTask] { ramble.visibleTasks }
  private var proposed: [RambleTask] { visible.filter { $0.status == .proposed } }
  private var dismissed: [RambleTask] { ramble.tasks.filter { $0.status == .dismissed } }

  /// "#n" labels follow board order so dependencies read naturally.
  private var numbers: [String: Int] {
    Dictionary(uniqueKeysWithValues: ramble.tasks.enumerated().map { ($1.key, $0 + 1) })
  }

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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270, maximum: 420), spacing: 12)], spacing: 12) {
              ForEach(visible) { task in
                RambleTaskCard(
                  ramble: ramble, task: task, number: numbers[task.key] ?? 0, numbers: numbers,
                  plannerBusy: busy, edit: { editing = task })
              }
            }
            if !dismissed.isEmpty { dismissedSection }
          }
          .padding(14)
        }
      }
    }
    .sheet(item: $editing) { task in
      RambleTaskEditor(ramble: ramble, task: task, numbers: numbers)
        .environment(model)
    }
  }

  private var toolbar: some View {
    HStack(spacing: 8) {
      Text("Proposed sessions")
        .font(Theme.ui(12, .semibold))
        .foregroundStyle(Theme.textDim)
      if !visible.isEmpty {
        Text("\(visible.count)")
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .padding(.horizontal, 5).padding(.vertical, 1)
          .background(Theme.raised, in: Capsule())
      }
      Spacer()
      if !proposed.isEmpty {
        Text("Each runs in its own worktree, in auto mode")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textFaint)
        Button {
          model.approveAll(in: ramble.id)
        } label: {
          Label("Approve All (\(proposed.count))", systemImage: "checkmark.circle")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .help("Start every proposed session; dependent ones wait for their dependencies")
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
  let numbers: [String: Int]
  /// While the planner revises, proposals can't be edited or dismissed: its reply would
  /// overwrite the change. Approving stays possible (approved tasks are locked).
  var plannerBusy = false
  let edit: () -> Void
  @State private var hover = false

  private var thread: ThreadInfo? { model.taskThread(task) }
  private var threadStatus: ThreadStatus? { thread.map { model.status(of: $0) } }
  private var blockers: [RambleTask] { RambleScheduler.blockers(of: task, in: ramble) }
  private var editable: Bool { task.status == .proposed && !plannerBusy }
  private var offer: AgentOffer? { model.rambleAgentOffers.first { $0.id == task.agent } }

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
        statusPill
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
      if !task.dependsOn.isEmpty { dependencyRow }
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
    .frame(maxWidth: .infinity, minHeight: 210, alignment: .topLeading)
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
    case .queued, .launching: return Theme.amber.opacity(0.45)
    case .started: return (task.completed ? Theme.green : Theme.accent).opacity(0.45)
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
    case .queued:
      let waits = blockers.compactMap { numbers[$0.key] }.map { "#\($0)" }
      return (waits.isEmpty ? "Queued" : "Waits for \(waits.joined(separator: ", "))", Theme.amber, "hourglass")
    case .started:
      guard thread != nil else { return ("Session deleted", Theme.textFaint, "trash") }
      if canResend { return ("Not sent", Theme.amber, "exclamationmark.circle") }
      switch threadStatus {
      case .working, .starting: return ("Running", Theme.accent, "circle.fill")
      case .needsInput: return ("Needs input", Theme.amber, "exclamationmark.circle.fill")
      case .error: return ("Error", Theme.red, "exclamationmark.triangle.fill")
      default: return task.completed ? ("Done", Theme.green, "checkmark.circle.fill") : ("Idle", Theme.textMuted, "circle")
      }
    }
  }

  // MARK: Options

  private var optionChips: some View {
    HStack(spacing: 5) {
      Menu {
        ForEach(model.config.agents.filter(\.enabled)) { a in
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
          Text(model.config.agent(task.agent)?.name ?? task.agent)
        }
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .disabled(!editable)

      Menu {
        Button("Agent default") { setModel(nil) }
        ForEach(offer?.models ?? []) { m in Button(m.name) { setModel(m.id) } }
      } label: {
        chip {
          Image(systemName: "cpu").font(.system(size: 8.5))
          Text(task.model ?? "default")
        }
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .disabled(!editable)

      Menu {
        Button("Agent default") { setEffort(nil) }
        ForEach(offer?.efforts(for: task.model) ?? ["low", "medium", "high"], id: \.self) { e in
          Button(e) { setEffort(e) }
        }
      } label: {
        chip {
          Image(systemName: "gauge.with.dots.needle.50percent").font(.system(size: 8.5))
          Text(task.effort ?? "default")
        }
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .disabled(!editable)
      Spacer(minLength: 0)
    }
    .help(task.rationale ?? "")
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

  private var dependencyRow: some View {
    HStack(spacing: 4) {
      Image(systemName: "arrow.turn.down.right").font(.system(size: 9))
      Text("After " + task.dependsOn.compactMap { k in numbers[k].map { "#\($0)" } }.joined(separator: ", "))
      if let branch = thread?.branch ?? (task.status == .started ? task.branch : nil) {
        Text("·")
        Text(branch).font(Theme.mono(10)).lineLimit(1)
      }
    }
    .font(Theme.ui(10.5))
    .foregroundStyle(Theme.textMuted)
    .help(task.dependsOn.compactMap { ramble.task($0)?.title }.joined(separator: "\n"))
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
        Button {
          model.approveTask(task.key, in: ramble.id)
        } label: {
          Text(approveLabel)
        }
        .buttonStyle(.borderedProminent)
        .help(approveHelp)
      case .queued:
        Button("Unqueue") { model.unqueueTask(task.key, in: ramble.id) }
          .buttonStyle(.borderless)
          .disabled(plannerBusy)  // the planner's pending reply omits locked tasks
        Spacer()
        if !blockers.isEmpty {
          Button("Start Now") { model.startTaskNow(task.key, in: ramble.id) }
            .help("Start without waiting; it branches from the project instead of unfinished dependencies")
        }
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
        if !task.completed && RambleScheduler.hasDependents(task, in: ramble) {
          Button("Mark Done") { model.markTaskDone(task.key, in: ramble.id) }
            .help("Let the tasks that depend on this one start now")
        }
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

  /// Approving also approves unapproved dependencies; say so.
  private var approveLabel: String {
    let extra = RambleScheduler.approvalSet(for: task.key, in: ramble).count - 1
    return extra > 0 ? "Approve +\(extra)" : "Approve"
  }

  private var approveHelp: String {
    let others = RambleScheduler.approvalSet(for: task.key, in: ramble).filter { $0 != task.key }
    guard !others.isEmpty else { return "Start this session in a new worktree" }
    let list = others.compactMap { k in numbers[k].map { "#\($0)" } }.joined(separator: ", ")
    return "Also approves \(list), which this depends on. This one starts after they finish."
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
    if task.status == .proposed {
      Button("Approve") { model.approveTask(task.key, in: ramble.id) }
    }
    if let t = thread { Button("Open Session") { model.selection = t.id } }
    Button("Copy Prompt") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(task.prompt, forType: .string)
    }
  }
}
