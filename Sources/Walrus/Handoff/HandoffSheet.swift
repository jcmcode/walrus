import SwiftUI
import WalrusCore

/// Hands one thread to another agent. A read-only pass writes a brief, then a new thread starts.
/// Cancel calls `dismissHandoff`. The sheet cannot be swiped away while a summary is running.
struct HandoffSheet: View {
  @Environment(AppModel.self) private var model
  let draft: HandoffDraft
  @FocusState private var briefFocused: Bool

  var body: some View {
    @Bindable var draft = draft
    let agents = model.availableAgents
    VStack(spacing: 0) {
      Form {
        sourceSection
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
        Button(primaryTitle, action: primaryAction)
          .buttonStyle(.borderedProminent).tint(Theme.accent)
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(!canPrimary(agents))
      }
      .padding(16)
    }
    .frame(width: 480, height: showsBrief ? 560 : 400)
    .fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled()
    .onAppear { model.refreshStatusOffers() }
    .onChange(of: showsBrief) { _, show in
      if show { briefFocused = true }
    }
  }

  private var sourceSection: some View {
    Section {
      HStack(alignment: .top, spacing: 8) {
        AgentLogo(agent: draft.source.agent, size: 16).padding(.top, 2)
        VStack(alignment: .leading, spacing: 2) {
          Text(draft.source.title).font(.headline).lineLimit(2)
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

  private func optionsSection(_ draft: HandoffDraft, _ agents: [AgentSpec]) -> some View {
    @Bindable var draft = draft
    return Section {
      Picker("Hand off to", selection: $draft.recipient) {
        agentChoices(agents, keeping: draft.recipient)
      }
      .disabled(isBusy)
      if showsBrief {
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
      if !draft.newWorktree, model.existingSession(draft.source.id)?.isBusy == true {
        Text("The source agent is still running in this folder.").font(.caption).foregroundStyle(Theme.amber)
      }
      Text(checkoutNote)
        .font(.caption)
        .foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func briefSection(_ brief: Binding<String>) -> some View {
    Section("Brief") {
      TextEditor(text: brief)
        .font(Theme.ui(12.5))
        .frame(minHeight: 120)
        .focused($briefFocused)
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
    return "Starts a new branch at this checkout’s current commit."
  }

  private var sourceDetail: String {
    var parts = [(draft.source.cwd as NSString).abbreviatingWithTildeInPath]
    if let branch = draft.sourceBranch {
      parts.append(branch)
    }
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

  private func agentName(_ id: String) -> String { model.config.agent(id)?.name ?? id }

  private var primaryTitle: String {
    switch draft.phase {
    case .setup: return "Prepare handoff"
    case .summarizing: return "Preparing…"
    case .review: return "Start thread"
    case .launching: return "Starting…"
    }
  }

  private func canPrimary(_ agents: [AgentSpec]) -> Bool {
    switch draft.phase {
    case .setup:
      return agents.contains { $0.id == draft.recipient }
        && agents.contains { $0.id == draft.summarizer }
    case .review:
      return agents.contains { $0.id == draft.recipient }
        && !draft.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

  private var isSetup: Bool {
    if case .setup = draft.phase { return true }
    return false
  }
  private var isBusy: Bool {
    switch draft.phase {
    case .summarizing, .launching: return true
    case .setup, .review: return false
    }
  }
  private var isLaunching: Bool {
    if case .launching = draft.phase { return true }
    return false
  }
  private var showsBrief: Bool {
    switch draft.phase {
    case .review, .launching: return true
    case .setup, .summarizing: return false
    }
  }

  private var errorText: String? {
    guard let error = draft.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return nil }
    return error
  }
}
