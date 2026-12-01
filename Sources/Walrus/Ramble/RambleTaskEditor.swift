import SwiftUI
import WalrusCore

/// Edit a proposed task before approving it. Saving marks it user-edited so the planner
/// keeps the changes when it revises the plan.
struct RambleTaskEditor: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let ramble: Ramble
  let numbers: [String: Int]
  @State private var draft: RambleTask

  init(ramble: Ramble, task: RambleTask, numbers: [String: Int]) {
    self.ramble = ramble
    self.numbers = numbers
    _draft = State(initialValue: task)
  }

  private var offer: AgentOffer? { model.rambleAgentOffers.first { $0.id == draft.agent } }
  /// Tasks this one may depend on (not itself, not dismissed).
  private var candidates: [RambleTask] {
    ramble.tasks.filter { $0.key != draft.key && $0.status != .dismissed }
  }
  private var canSave: Bool {
    !draft.title.trimmingCharacters(in: .whitespaces).isEmpty
      && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Edit Task #\(numbers[draft.key] ?? 0)").font(.headline)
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
            ForEach(model.config.agents.filter(\.enabled)) { Text($0.name).tag($0.id) }
          }
          .onChange(of: draft.agent) { old, new in
            if old != new {
              draft.model = nil
              draft.effort = nil
            }
          }
          Picker("Model", selection: $draft.model) {
            Text("Agent default").tag(String?.none)
            ForEach(modelChoices, id: \.self) { Text($0).tag(String?.some($0)) }
          }
          Picker("Effort", selection: $draft.effort) {
            Text("Agent default").tag(String?.none)
            ForEach(effortChoices, id: \.self) { Text($0).tag(String?.some($0)) }
          }
          TextField(
            "Branch", text: Binding(get: { draft.branch ?? "" }, set: { draft.branch = $0.isEmpty ? nil : $0 }),
            prompt: Text("ramble/\(RambleScheduler.slug(draft.title))-…"))
          TextField(
            "Phase", text: Binding(get: { draft.phase ?? "" }, set: { draft.phase = $0.isEmpty ? nil : $0 }),
            prompt: Text("optional"))
          if !candidates.isEmpty {
            Section("Starts after") {
              ForEach(candidates) { c in
                Toggle(isOn: dependencyBinding(c.key)) {
                  Text("#\(numbers[c.key] ?? 0) \(c.title)").lineLimit(1)
                }
              }
            }
          }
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
        Button("Save") { save(approve: false) }
          .disabled(!canSave)
        Button("Save & Approve") { save(approve: true) }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(!canSave)
      }
      .padding(16)
    }
    .frame(width: 820, height: 600)
  }

  /// Offered models plus whatever is set now (it may be a name the agent hasn't advertised yet).
  private var modelChoices: [String] {
    var list = offer?.models.map(\.id) ?? []
    if let m = draft.model, !list.contains(m) { list.insert(m, at: 0) }
    return list
  }

  private var effortChoices: [String] {
    var list = offer?.efforts(for: draft.model) ?? []
    if list.isEmpty { list = ["low", "medium", "high"] }
    if let e = draft.effort, !list.contains(e) { list.insert(e, at: 0) }
    return list
  }

  private func dependencyBinding(_ key: String) -> Binding<Bool> {
    Binding(
      get: { draft.dependsOn.contains(key) },
      set: { on in
        if on {
          if !draft.dependsOn.contains(key) { draft.dependsOn.append(key) }
        } else {
          draft.dependsOn.removeAll { $0 == key }
        }
      })
  }

  private func save(approve: Bool) {
    var t = draft
    t.title = t.title.trimmingCharacters(in: .whitespaces)
    t.userEdited = true
    if let p = model.ramble(ramble.id).flatMap(model.plannerSession(for:)), p.isBusy {
      model.rambleNotices[ramble.id] = "The planner is revising; edit again once it's done so your change isn't overwritten."
      dismiss()
      return
    }
    model.updateRamble(ramble.id) { d in
      guard let i = d.tasks.firstIndex(where: { $0.key == t.key }), d.tasks[i].status == .proposed else { return }
      d.tasks[i] = t
      RamblePlanner.sanitizeDependencies(&d.tasks)
    }
    if approve { model.approveTask(t.key, in: ramble.id) }
    dismiss()
  }
}
