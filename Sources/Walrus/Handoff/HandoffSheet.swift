import SwiftUI
import WalrusCore

/// Hands one thread to another agent. A read-only pass writes a brief, then a new thread starts.
/// For code from the editor (`HandoffDraft.subject`) there is nothing to sum up: one step.
/// Cancel calls `dismissHandoff`. The sheet cannot be swiped away while a summary is running.
struct HandoffSheet: View {
  @Environment(AppModel.self) private var model
  let draft: HandoffDraft
  private enum Field { case instruction, brief }
  @FocusState private var focus: Field?

  var body: some View {
    @Bindable var draft = draft
    let agents = model.availableAgents
    VStack(spacing: 0) {
      Form {
        sourceSection
        instructionSection($draft.instruction)
        optionsSection(draft, agents)
        if showsBrief { briefSection($draft.brief) }
      }
      .formStyle(.grouped)

      if let error = errorText {
        Text(error).foregroundStyle(Theme.red).font(.callout).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
          .lineLimit(3).help(error)
      }
      HStack(spacing: 8) {
        if !isLaunching {
          Button("Cancel") { model.dismissHandoff() }
            .keyboardShortcut(.cancelAction)
        }
        Spacer()
        if isBusy { ProgressView().controlSize(.small) }
        if isSetup {
          Button("Skip Summary") { model.skipSummary(draft) }
            .disabled(draft.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Start from what you wrote, without having the chat summed up first")
        }
        Button(primaryTitle, action: primaryAction)
          .buttonStyle(.borderedProminent).tint(Theme.accent)
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(!canPrimary(agents))
      }
      .padding(16)
    }
    .frame(width: 480, height: showsBrief ? 590 : 470)
    .fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled()
    .onAppear {
      model.refreshStatusOffers()
      focus = .instruction
    }
    .onChange(of: showsBrief) { _, show in
      if show { focus = .brief }
    }
  }

  private var sourceSection: some View {
    Section {
      HStack(alignment: .top, spacing: 8) {
        if draft.subject == nil {
          AgentLogo(agent: draft.source.agent, size: 16).padding(.top, 2)
        } else {
          Image(systemName: "curlybraces").foregroundStyle(Theme.accent).padding(.top, 2)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: draft.subject.map { "New task: \($0)" } ?? draft.source.title).font(.headline).lineLimit(2)
          Text(sourceDetail)
            .font(Theme.mono(11))
            .foregroundStyle(Theme.textDim)
            .lineLimit(1)
            .truncationMode(.head)
            .textSelection(.enabled)
            .help(draft.source.cwd)
        }
      }
    }
  }

  private func instructionSection(_ instruction: Binding<String>) -> some View {
    Section(isTask ? "What should it do?" : "What should it do next?") {
      TextField(
        "Instruction", text: instruction,
        prompt: Text(isTask ? "Rename, fix, extend…" : "Optional. Sent after the summary."), axis: .vertical)
        .labelsHidden()
        .lineLimit(2...5)
        .focused($focus, equals: .instruction)
        .disabled(isBusy)
    }
  }

  private func optionsSection(_ draft: HandoffDraft, _ agents: [AgentSpec]) -> some View {
    @Bindable var draft = draft
    return Section {
      Picker("Hand off to", selection: $draft.recipient) {
        agentChoices(agents, keeping: draft.recipient)
      }
      .disabled(isBusy)
      if isTask || (showsBrief && draft.summarizer.isEmpty) {
        // Nothing was summed up.
      } else if showsBrief {
        LabeledContent("Prepared by", value: agentName(draft.summarizer))
      } else {
        Picker("Summarizer", selection: $draft.summarizer) {
          agentChoices(agents, keeping: draft.summarizer)
        }
        .disabled(!isSetup)
        Text(summaryNote(agents))
          .font(.caption)
          .foregroundStyle(summaryIsCaution(agents) ? Theme.amber : Theme.textDim)
          .fixedSize(horizontal: false, vertical: true)
      }
      if draft.canCreateWorktree {
        Toggle("Fresh worktree", isOn: $draft.newWorktree).disabled(isBusy)
      }
      if draft.newWorktree {
        Toggle("Include uncommitted changes", isOn: $draft.includeChanges)
          .toggleStyle(.checkbox)
          .disabled(isBusy)
      }
      if !draft.newWorktree, otherAgentRunning {
        Text(isTask ? "Another agent is running in this folder." : "The source agent is still running in this folder.")
          .font(.caption).foregroundStyle(Theme.amber)
      }
      Text(checkoutNote)
        .font(.caption)
        .foregroundStyle(leavesChanges ? Theme.amber : Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var otherAgentRunning: Bool {
    guard isTask else { return model.existingSession(draft.source.id)?.isBusy == true }
    return model.threads.contains { $0.cwd == draft.source.cwd && model.existingSession($0.id)?.isBusy == true }
  }

  private func briefSection(_ brief: Binding<String>) -> some View {
    Section(isTask ? "About this code" : "Brief") {
      TextEditor(text: brief)
        .font(Theme.ui(12.5))
        .frame(minHeight: 110)
        .focused($focus, equals: .brief)
        .disabled(isBusy)
    }
  }

  /// The checkbox is optional and off unless the user turns it on. Checked, it copies
  /// tracked and untracked files into the new worktree and leaves ignored files behind.
  private var checkoutNote: String {
    guard draft.newWorktree else { return "Continues in this checkout, with its current files." }
    if draft.includeChanges {
      return "Saves tracked edits and non-ignored untracked files in the new branch’s starting commit."
    }
    if leavesChanges {
      let files = draft.uncommitted == 1 ? "1 uncommitted file" : "\(draft.uncommitted) uncommitted files"
      return "Starts a new branch at this checkout’s current commit. \(files) stay\(draft.uncommitted == 1 ? "s" : "") behind."
    }
    return "Starts a new branch at this checkout’s current commit."
  }

  /// The new worktree would not have what is being worked on here.
  private var leavesChanges: Bool { draft.newWorktree && !draft.includeChanges && draft.uncommitted > 0 }

  private var sourceDetail: String {
    var parts = [(draft.source.cwd as NSString).abbreviatingWithTildeInPath]
    if let branch = draft.sourceBranch { parts.append(branch) }
    if draft.source.isWorktree { parts.append("worktree") }
    return parts.joined(separator: " · ")
  }

  private func summaryNote(_ agents: [AgentSpec]) -> String {
    let id = draft.summarizer
    if agents.isEmpty { return "No agents are turned on and installed." }
    if id.isEmpty { return "Pick an agent with a plan or read-only mode." }
    let name = agentName(id)
    if !agents.contains(where: { $0.id == id }) {
      return "\(name) is turned off or isn't installed. Pick another agent."
    }
    if summaryBlocked(id) { return "\(name) may lack a read-only mode. Walrus checks before sending the transcript." }
    if let mode = readOnlyMode(id) { return "Summarizes in \(mode)." }
    return "Summarizes in a plan or read-only mode."
  }

  private func summaryIsCaution(_ agents: [AgentSpec]) -> Bool {
    let id = draft.summarizer
    return agents.isEmpty || (!id.isEmpty && (summaryBlocked(id) || !agents.contains { $0.id == id }))
  }

  /// Advertised modes win. With none yet, only Antigravity is treated as unable to summarize.
  private func summaryBlocked(_ id: String) -> Bool {
    StatusAgentCheck.cannotRun(id, model.knownAgentModes)
  }

  private func readOnlyMode(_ id: String) -> String? {
    guard let modes = model.knownAgentModes(id),
      let modeID = ThreadSession.preferredReadOnlyModeID(in: modes)
    else { return nil }
    let presented = ThreadSession.presentedModes(modes)
    return presented.first { $0.id == modeID }?.name ?? modeID
  }

  @ViewBuilder private func agentChoices(_ agents: [AgentSpec], keeping selected: String) -> some View {
    ForEach(agents) { Text($0.name).tag($0.id) }
    if !agents.contains(where: { $0.id == selected }) {
      Text(selected.isEmpty ? "Choose an agent" : "\(agentName(selected)) (unavailable)").tag(selected)
    }
  }

  private func agentName(_ id: String) -> String { model.agentName(id) }

  private var primaryTitle: String {
    switch draft.phase {
    case .setup: return "Prepare handoff"
    case .summarizing: return "Preparing…"
    case .review: return isTask ? "Start Task" : "Start thread"
    case .launching: return "Starting…"
    }
  }

  private func canPrimary(_ agents: [AgentSpec]) -> Bool {
    switch draft.phase {
    case .setup:
      return agents.contains { $0.id == draft.recipient }
        && agents.contains { $0.id == draft.summarizer }
    case .review:
      return agents.contains { $0.id == draft.recipient } && draft.isReady
    case .summarizing, .launching:
      return false
    }
  }

  private func primaryAction() {
    switch draft.phase {
    case .setup: model.summarizeHandoff(draft)
    case .review: model.launchHandoff(draft)
    case .summarizing, .launching: break
    }
  }

  private var isTask: Bool { draft.subject != nil }
  private var isSetup: Bool { draft.phase == .setup }
  private var isBusy: Bool { draft.phase == .summarizing || draft.phase == .launching }
  private var isLaunching: Bool { draft.phase == .launching }
  private var showsBrief: Bool { draft.phase == .review || draft.phase == .launching }

  private var errorText: String? {
    guard let error = draft.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return nil }
    return error
  }
}
