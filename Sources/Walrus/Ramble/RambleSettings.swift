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
    SettingsPage {
      SettingsSection(
        "Planner", note: "Changes apply to new rambles. To switch an open one, use Restart Planner in it."
      ) {
        // Cleared here rather than in `onChange`, which would also wipe what Reset just set.
        Picker(
          selection: Binding(
            get: { model.config.planner.agent },
            set: { agent in
              guard agent != model.config.planner.agent else { return }
              model.config.planner = PlannerSettings(agent: agent, model: nil, effort: nil)
            })
        ) {
          ForEach(model.agentChoices(keeping: model.config.planner.agent)) { Text($0.name).tag($0.id) }
        } label: {
          SettingLabel(.planner, "Reads your ramble and the project, never edits it, and proposes agent sessions.")
        }
        .setting(.planner)
        AgentOptionPicker(selection: $model.config.planner.model, choices: modelChoices) {
          SettingLabel(.plannerModel)
        }
        .setting(.plannerModel)
        AgentOptionPicker(selection: $model.config.planner.effort, choices: effortChoices) {
          SettingLabel(.plannerEffort)
        }
        .setting(.plannerEffort)
        LabeledContent {
          Button("Reset") { model.config.planner = PlannerSettings() }
        } label: {
          SettingLabel("Reset the planner", "Back to Claude, Sonnet, medium effort.")
        }
      }
      SettingsSection("The sessions it starts") {
        LabeledContent("Workspace", value: "A new worktree each")
        LabeledContent("Permissions", value: "The agent's auto mode")
        LabeledContent("The ramble itself", value: "Deleted once every session has started")
      }
    }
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
