import SwiftUI
import WalrusCore

/// Settings › Ramble: which agent, model and effort the planner runs on.
/// A cheap, fast model is the default: the planner only reads and writes prompts.
struct RambleSettings: View {
  @Environment(AppModel.self) private var model

  private var offer: AgentOffer? {
    model.cachedAgentOffers.first { $0.id == model.config.planner.agent }
  }

  var body: some View {
    @Bindable var model = model
    Form {
      Section {
        Picker("Planner agent", selection: $model.config.planner.agent) {
          ForEach(model.agentChoices(keeping: model.config.planner.agent)) { Text($0.name).tag($0.id) }
        }
        .onChange(of: model.config.planner.agent) { old, new in
          guard old != new else { return }
          model.config.planner.model = nil
          model.config.planner.effort = nil
        }
        Picker("Model", selection: $model.config.planner.model) {
          Text("Agent default").tag(String?.none)
          ForEach(modelChoices, id: \.self) { Text($0).tag(String?.some($0)) }
        }
        Picker("Effort", selection: $model.config.planner.effort) {
          Text("Agent default").tag(String?.none)
          ForEach(effortChoices, id: \.self) { Text($0).tag(String?.some($0)) }
        }
        Button("Reset to Default (Claude · Sonnet · medium)") {
          model.config.planner = PlannerSettings()
        }
      } header: {
        Text("Planner")
      } footer: {
        Text(
          "The planner reads your ramble, can read (never edit) the project, and proposes agent sessions. "
            + "It runs in Walrus's own folder, so it stays out of the project's agent history. "
            + "Changes apply to new rambles; use “Restart Planner” in a ramble to switch an existing one."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      Section("Sessions") {
        LabeledContent("Workspace", value: "A new worktree per session")
        LabeledContent("When done", value: "The Ramble deletes itself once every session has started")
        LabeledContent("Permissions", value: "The agent's auto mode")
      }
    }
    .formStyle(.grouped)
    .onAppear { model.refreshStatusOffers() }
  }

  private var modelChoices: [String] {
    RambleTaskEditor.modelChoices(offer, current: model.config.planner.model)
  }

  private var effortChoices: [String] {
    let planner = model.config.planner
    return RambleTaskEditor.effortChoices(offer, model: planner.model, current: planner.effort)
  }
}
