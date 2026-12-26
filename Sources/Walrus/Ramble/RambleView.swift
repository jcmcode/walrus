import SwiftUI
import WalrusCore

/// A Ramble in the detail area: what you rambled and the planner's read on the left, the proposed
/// agent sessions on the right. Shown while `model.openRambleID` is set.
struct RambleView: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  /// Snapshot overrides (the real view reads the planner session).
  var itemsOverride: [ChatItem]?
  var busyOverride: Bool?
  private enum Pane { case conversation, sessions }
  @State private var selectedPane: Pane

  init(ramble: Ramble, itemsOverride: [ChatItem]? = nil, busyOverride: Bool? = nil) {
    self.ramble = ramble
    self.itemsOverride = itemsOverride
    self.busyOverride = busyOverride
    let hasDraft = ramble.draft?.isEmpty == false
    _selectedPane = State(initialValue: ramble.tasks.isEmpty || hasDraft ? .conversation : .sessions)
  }

  private var planner: ThreadSession? { itemsOverride == nil ? model.livePlannerSession(for: ramble) : nil }
  /// The planner's saved transcript is still being read off the main thread.
  private var loadingPlanner: Bool { itemsOverride == nil && ramble.plannerThreadID != nil && planner == nil }
  private var busy: Bool {
    busyOverride ?? (loadingPlanner || model.ramblePreparing.contains(ramble.id) || planner?.isBusy == true || planner?.queued.isEmpty == false)
  }

  var body: some View {
    VStack(spacing: 0) {
      RambleHeader(ramble: ramble, busy: busy, planner: planner)
      Hairline()
      GeometryReader { proxy in
        let compact = proxy.size.width < 640
        let showConversation = !compact || selectedPane == .conversation
        let showBoard = !compact || selectedPane == .sessions
        // Keep scroll positions, disclosures and the draft across a resize or tab switch.
        let panes = compact ? AnyLayout(ZStackLayout()) : AnyLayout(HStackLayout(spacing: 0))
        VStack(spacing: 0) {
          if compact {
            Picker("Ramble view", selection: $selectedPane) {
              Text("Conversation").tag(Pane.conversation)
              Text("Sessions (\(ramble.visibleTasks.count))").tag(Pane.sessions)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)
            .padding(8)
            Hairline()
          }
          panes {
            RambleColumn(ramble: ramble, itemsOverride: itemsOverride, busy: busy, loading: loadingPlanner, planner: planner) {
              selectedPane = .conversation
            }
            .frame(width: compact ? nil : min(460, max(260, proxy.size.width * 0.35)))
            .disabled(!showConversation)
            .shown(showConversation)
            if !compact { Hairline(vertical: true) }
            RambleBoard(ramble: ramble, busy: busy)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .disabled(!showBoard)
              .shown(showBoard)
          }
        }
      }
    }
    .themedSurface(.content)
    // Read off the main thread; `planner` fills in when its session is published.
    .task(id: ramble.plannerThreadID) {
      if itemsOverride == nil { await model.loadPlannerSession(for: ramble) }
    }
    .onKeyPress(.escape) {
      model.closeRamble()
      return .handled
    }
  }
}

// MARK: - Header

private struct RambleHeader: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let busy: Bool
  let planner: ThreadSession?
  @State private var title = ""
  @FocusState private var renaming: Bool
  @State private var confirmDelete = false

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "waveform")
        .font(.system(size: 15))
        .foregroundStyle(Theme.purple)
      VStack(alignment: .leading, spacing: 1) {
        TextField("Ramble", text: $title)
          .textFieldStyle(.plain)
          .font(Theme.ui(13.5, .semibold))
          .onSubmit(commitTitle)
          .focused($renaming)
          .onChange(of: renaming) { _, renaming in if !renaming { commitTitle() } }
          .onChange(of: title) { _, title in model.rambleTitling[ramble.id] = renaming ? title : nil }
          .frame(maxWidth: 360, alignment: .leading)
        if ramble.canRetarget && model.localProjects.count > 1 {
          projectPicker
        } else {
          Text(subtitle)
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textMuted)
        }
      }
      Spacer(minLength: 8)
      plannerChip
      Menu {
        Button("Restart Planner") { model.resetPlanner(ramble.id) }
          .disabled(ramble.plannerThreadID == nil || busy)
        Divider()
        Button("Delete Ramble…", role: .destructive) { confirmDelete = true }
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      Button { model.closeRamble() } label: { Image(systemName: "xmark") }
        .buttonStyle(.borderless)
        .help("Close (Esc)")
    }
    .padding(.horizontal, 14).padding(.vertical, 9)
    .onAppear { title = ramble.title }
    .onChange(of: ramble.title) { _, t in title = t }
    .onDisappear(perform: commitTitle)
    .confirmationDialog("Delete “\(ramble.title)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete", role: .destructive) { model.deleteRamble(ramble.id) }
    } message: {
      Text("Sessions it already started keep running as normal threads.")
    }
  }

  /// Locked (plain subtitle) once planning starts.
  private var projectPicker: some View {
    let name = model.project(ramble.projectID)?.name ?? "Project"
    return Menu {
      ForEach(model.localProjects) { p in
        Button {
          model.retargetRamble(ramble.id, to: p.id)
        } label: {
          if p.id == ramble.projectID { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
        }
      }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "folder").font(.system(size: 10))
        Text(name).lineLimit(1)
        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
      }
      .font(Theme.ui(11))
      .foregroundStyle(Theme.textDim)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .help("Project: \(name). Locked once the planner starts.")
  }

  private var subtitle: String {
    let project = model.project(ramble.projectID)?.name ?? ""
    let n = ramble.visibleTasks.count
    guard n > 0 else { return "\(project) · Ramble" }
    return "\(project) · \(n) task\(n == 1 ? "" : "s") · \(ramble.startedCount) started"
  }

  /// This ramble's planner agent, or the default for a new planner.
  private var plannerChip: some View {
    let agent = planner?.thread.agent ?? model.plannerAgentSpec?.id ?? model.config.planner.agent
    let modelName = planner?.currentModel ?? model.config.planner.model
    return HStack(spacing: 5) {
      if busy {
        ProgressView().controlSize(.mini)
      } else {
        AgentLogo(agent: agent, size: 10)
      }
      Text("Planner")
        .foregroundStyle(Theme.textDim)
      Text([model.agentName(agent), modelName].compactMap { $0 }.joined(separator: " · "))
        .foregroundStyle(Theme.textMuted)
    }
    .lineLimit(1)
    .font(Theme.ui(11))
    .padding(.horizontal, 8).padding(.vertical, 4)
    .background(Theme.raised, in: Capsule())
    .help("Change the planner's agent, model and effort in Settings › Ramble")
  }

  private func commitTitle() {
    model.rambleTitling[ramble.id] = nil
    let t = title.trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty else { title = ramble.title; return }
    model.updateRamble(ramble.id) { $0.title = t }
  }
}

// MARK: - Left column: ramble + planner conversation

private struct RambleColumn: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let itemsOverride: [ChatItem]?
  let busy: Bool
  /// Still loading: show neither the intro nor a partial timeline.
  var loading = false
  let planner: ThreadSession?
  let onComposerFocus: () -> Void
  @State private var text = ""
  @FocusState private var focused: Bool

  private var isFirst: Bool { ramble.plannerThreadID == nil && ramble.entries.isEmpty }
  /// The planner's rows, not its `items`: `rows` changes only when a row is added, and each row
  /// invalidates only its own view as it streams. Reading `items` here (or in `RambleView`)
  /// re-renders the whole ramble and re-parses every message on each ~24 ms streaming flush.
  private var rows: [TranscriptRow] { itemsOverride.map(TranscriptRow.rows(for:)) ?? planner?.rows ?? [] }
  private var canSend: Bool { !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    VStack(spacing: 0) {
      if loading {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if rows.isEmpty && ramble.entries.isEmpty {
        intro
      } else {
        timeline
      }
      if planner?.permission != nil, let planner {
        PlannerPermissionNotice(session: planner)
      }
      if let notice = model.rambleNotices[ramble.id] {
        Label(notice, systemImage: "exclamationmark.triangle")
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.amber)
          .padding(.horizontal, 14).padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      Hairline()
      composer
    }
    .onAppear {
      text = ramble.draft ?? ""
      if isFirst { focused = true }
    }
    .onChange(of: text) { _, text in model.rambleTyping[ramble.id] = text }
    // Saved after a pause, so a crash keeps it too. Quitting saves the rest (`shutdownAll`).
    .task(id: text) {
      do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      model.saveRambleDraft(ramble.id)
    }
    .onDisappear {
      model.saveRambleDraft(ramble.id)
      model.rambleTyping[ramble.id] = nil
      if model.rambleFocused == ramble.id { model.rambleFocused = nil }
    }
    .onChange(of: focused) { _, focused in
      if focused {
        model.rambleFocused = ramble.id
        onComposerFocus()
      } else if model.rambleFocused == ramble.id {
        model.rambleFocused = nil
      }
    }
    // Approving moves on from an empty box. A button click leaves it the keyboard, which would
    // keep a finished ramble open.
    .onChange(of: ramble.tasks.filter(\.isLocked).count) { old, new in
      if new > old && text.isEmpty { focused = false }
    }
  }

  private var intro: some View {
    VStack(alignment: .leading, spacing: 10) {
      Spacer(minLength: 0)
      Text("Just ramble.")
        .font(Theme.ui(17, .semibold))
        .foregroundStyle(Theme.text)
      Text(
        "Ideas, plans, bugs, rules, priorities, half-thoughts. Don't organize it; that's our job. A planner untangles it into focused agent sessions you approve one by one or all at once."
      )
      .font(Theme.ui(12.5))
      .foregroundStyle(Theme.textDim)
      .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: 5) {
        bullet("arrow.triangle.branch", "Every session gets its own worktree")
        bullet("bolt", "Sessions start in the agent's auto mode")
        bullet("square.grid.2x2", "Sessions run in parallel; step-by-step work stays in one session")
        bullet("text.bubble", "Add more thoughts later and the plan is revised")
        bullet("sparkles", "Once every session has started, the Ramble clears itself")
      }
      .padding(.top, 4)
      Spacer(minLength: 0)
    }
    .padding(20)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
  }

  private func bullet(_ symbol: String, _ text: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: symbol).frame(width: 14).foregroundStyle(Theme.purple)
      Text(text)
    }
    .font(Theme.ui(11.5))
    .foregroundStyle(Theme.textMuted)
  }

  /// The planner's plan block is hidden: that's the board.
  private var timeline: some View {
    ScrollViewReader { proxy in
      ScrollView {
        // Eager on purpose: LazyVStack looped forever on variable-height markdown rows (603b094).
        VStack(alignment: .leading, spacing: 12) {
          let list = rows
          if list.isEmpty {
            // Planner reset or not yet started: show what was rambled.
            ForEach(ramble.entries) { e in RambleBubble(text: e.text, date: e.date) }
          } else {
            let agent = planner?.thread.agent ?? model.config.planner.agent
            ForEach(list) { row in RambleItemRow(row: row, agent: agent) }
          }
          if busy {
            RambleActivityLine(last: list.last, count: list.count, isFirst: isFirst)
          }
          Color.clear.frame(height: 1).id("end")
        }
        .padding(14)
      }
      .onChange(of: rows.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
      .onAppear { proxy.scrollTo("end", anchor: .bottom) }
    }
  }

  private var composer: some View {
    VStack(alignment: .leading, spacing: 8) {
      ZStack(alignment: .topLeading) {
        if text.isEmpty {
          Text(
            isFirst
              ? "Start rambling… ideas, plans, rules, anything on your mind"
              : "More thoughts, new rules, or changes to the plan…"
          )
          .font(Theme.ui(13))
          .foregroundStyle(Theme.textFaint)
          .padding(.top, 1).padding(.leading, 5)
          .allowsHitTesting(false)
        }
        TextEditor(text: $text)
          .font(Theme.ui(13))
          .scrollContentBackground(.hidden)
          .focused($focused)
          .onKeyPress(.return, phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            send()
            return .handled
          }
      }
      .frame(minHeight: isFirst && rows.isEmpty ? 180 : 72, maxHeight: isFirst ? 360 : 200)
      HStack(spacing: 8) {
        Spacer()
        if busy {
          Button("Stop") { model.stopPlanner(ramble.id) }
            .controlSize(.small)
        }
        Button(action: send) {
          HStack(spacing: 5) {
            Label(isFirst ? "Organize" : "Update Plan", systemImage: "sparkles")
            Text("⌘↩").font(Theme.mono(9.5, .medium)).opacity(0.75).accessibilityHidden(true)
          }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(!canSend)
      }
    }
    .padding(12)
  }

  private func send() {
    guard canSend else { return }
    if model.submitRamble(ramble.id, text: text) { text = "" }
  }
}

private struct RambleBubble: View {
  let text: String
  let date: Date

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text("You").font(Theme.ui(10.5, .semibold)).foregroundStyle(Theme.textMuted)
        Spacer()
        Text(date, format: .relative(presentation: .named, unitsStyle: .narrow))
          .font(Theme.mono(9.5)).foregroundStyle(Theme.textFaint)
      }
      Text(text)
        .font(Theme.ui(12.5))
        .foregroundStyle(Theme.text)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
  }
}

/// Planner permission requests are answered automatically (reads allowed, anything else refused),
/// so one only lingers for a moment. Offer Stop, never an allow button.
private struct PlannerPermissionNotice: View {
  let session: ThreadSession

  var body: some View {
    HStack(spacing: 8) {
      Label("Planner is asking to \(session.permission?.tool?.title ?? "use a tool")…", systemImage: "hand.raised")
        .font(Theme.ui(11.5, .medium))
        .foregroundStyle(Theme.amber)
        .lineLimit(2)
      Spacer()
      Button("Stop") { session.cancel() }
        .controlSize(.small)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.amber.opacity(0.08))
  }
}

/// Its own view so a streaming reply re-renders (and re-runs `prose` over) only this row.
private struct RambleItemRow: View {
  let row: TranscriptRow
  let agent: String

  var body: some View {
    let item = row.item
    switch item.kind {
    case .user:
      RambleBubble(text: RamblePlanner.rambleText(inMessage: item.text) ?? item.text, date: item.date)
    case .assistant:
      let prose = RamblePlanner.prose(item.text)
      if !prose.isEmpty {
        HStack(alignment: .top, spacing: 8) {
          AgentLogo(agent: agent, size: 11)
            .padding(.top, 3)
          MarkdownView(text: prose, messageID: item.id)
            .font(Theme.ui(12.5))
            .textSelection(.enabled)
        }
      }
    case .error:
      Label(item.text, systemImage: "exclamationmark.triangle")
        .font(Theme.ui(11.5)).foregroundStyle(Theme.red)
    default:
      EmptyView()  // tool calls / thoughts: summarized by the activity line
    }
  }
}

/// Observes only the newest row, which is the one streaming.
private struct RambleActivityLine: View {
  let last: TranscriptRow?
  let count: Int
  let isFirst: Bool

  var body: some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      Text(activity).font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
    }
    .padding(.horizontal, 4)
  }

  private var activity: String {
    if let item = last?.item, item.kind == .tool, let tool = item.tool { return tool.title }
    return isFirst || count <= 2 ? "Untangling your ramble…" : "Revising the plan…"
  }
}
