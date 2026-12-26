import SwiftUI
import WalrusCore

/// A picker for an agent's model or effort, whose first choice leaves it to the agent.
struct AgentOptionPicker<Title: View>: View {
  @Binding var selection: String?
  let choices: [String]
  /// How a choice reads; the selection stays the agent's own value.
  var label: (String) -> String = { $0 }
  @ViewBuilder let title: Title

  var body: some View {
    Picker(selection: $selection) {
      Text("Agent default").tag(String?.none)
      ForEach(choices, id: \.self) { Text(label($0)).tag(String?.some($0)) }
    } label: {
      title
    }
  }
}

extension AgentOptionPicker where Title == Text {
  init(_ title: String, selection: Binding<String?>, choices: [String], label: @escaping (String) -> String = { $0 }) {
    self.init(selection: selection, choices: choices, label: label) { Text(title) }
  }
}

/// Saving marks the task user-edited, so the planner keeps the changes when it revises.
struct RambleTaskEditor: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let ramble: Ramble
  let number: Int
  @State private var draft: RambleTask

  init(ramble: Ramble, task: RambleTask, number: Int) {
    self.ramble = ramble
    self.number = number
    _draft = State(initialValue: task)
  }

  private var offer: AgentOffer? { model.cachedAgentOffers.first { $0.id == draft.agent } }
  private var canSave: Bool {
    !draft.title.trimmingCharacters(in: .whitespaces).isEmpty
      && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Edit Task #\(number)").font(.headline)
        Spacer()
        if let r = draft.rationale {
          Label(r, systemImage: "lightbulb")
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
            .frame(maxWidth: 360, alignment: .trailing)
        }
      }
      .padding(16)
      Divider()
      HStack(alignment: .top, spacing: 16) {
        VStack(alignment: .leading, spacing: 6) {
          TextField("Title", text: $draft.title)
            .textFieldStyle(.roundedBorder)
            .font(Theme.ui(13, .semibold))
          Text("First prompt")
            .font(Theme.ui(11, .medium))
            .foregroundStyle(Theme.textMuted)
            .padding(.top, 4)
          TextEditor(text: $draft.prompt)
            .font(Theme.mono(12))
            .scrollContentBackground(.hidden)
            .padding(6)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .frame(minWidth: 440)
        Form {
          Picker("Agent", selection: $draft.agent) {
            ForEach(model.agentChoices(keeping: draft.agent)) { Text($0.name).tag($0.id) }
          }
          .onChange(of: draft.agent) {
            draft.model = nil
            draft.effort = nil
          }
          AgentOptionPicker("Model", selection: $draft.model, choices: Self.modelChoices(offer, current: draft.model))
          AgentOptionPicker(
            "Effort", selection: $draft.effort,
            choices: Self.effortChoices(offer, model: draft.model, current: draft.effort), label: \.capitalized)
          TextField(
            "Branch", text: Binding(get: { draft.branch ?? "" }, set: { draft.branch = $0.isEmpty ? nil : $0 }),
            prompt: Text("ramble/\(RambleScheduler.slug(draft.title))-…"))
          TextField(
            "Phase", text: Binding(get: { draft.phase ?? "" }, set: { draft.phase = $0.isEmpty ? nil : $0 }),
            prompt: Text("optional"))
        }
        .formStyle(.grouped)
        .frame(width: 300)
      }
      .padding(16)
      Divider()
      HStack {
        Text("Runs in a new worktree, in the agent's auto mode.")
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textMuted)
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        // Return in a field saves; approving starts an agent, so it takes ⌘↩.
        Button("Save & Approve") { save(approve: true) }
          .keyboardShortcut(.return, modifiers: .command)
          .help("Save and start this session (⌘↩)")
          .disabled(!canSave)
        Button("Save") { save(approve: false) }
          .keyboardShortcut(.defaultAction)
          .disabled(!canSave)
      }
      .padding(16)
    }
    .frame(width: 820, height: 600)
    .onAppear { model.refreshStatusOffers() }
  }

  /// Offered models plus the current one, which the agent may not have advertised yet.
  static func modelChoices(_ offer: AgentOffer?, current: String?) -> [String] {
    var list = offer?.models.map(\.id) ?? []
    if let current, !list.contains(current) { list.insert(current, at: 0) }
    return list
  }

  static func effortChoices(_ offer: AgentOffer?, model: String?, current: String?) -> [String] {
    var list = offer?.efforts(for: model) ?? []
    if list.isEmpty { list = ["low", "medium", "high"] }
    if let current, !list.contains(current) { list.insert(current, at: 0) }
    return list
  }

  private func save(approve: Bool) {
    var t = draft
    t.title = t.title.trimmingCharacters(in: .whitespaces)
    t.userEdited = true
    // Only a live planner can be revising: don't load (and keep) a session just to ask.
    if let p = model.ramble(ramble.id)?.plannerThreadID.flatMap(model.existingSession), p.isBusy {
      model.rambleNotices[ramble.id] = "The planner is revising; edit again once it's done so your change isn't overwritten."
      dismiss()
      return
    }
    model.updateRamble(ramble.id) { d in
      guard let i = d.tasks.firstIndex(where: { $0.key == t.key }), d.tasks[i].status == .proposed else { return }
      d.tasks[i] = t
    }
    if approve { model.approveTask(t.key, in: ramble.id) }
    dismiss()
  }
}
