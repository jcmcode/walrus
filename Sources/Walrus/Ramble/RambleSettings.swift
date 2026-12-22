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
              var planner = model.config.planner
              planner.agent = agent
              planner.model = nil
              planner.effort = nil
              model.config.planner = planner
            })
        ) {
          ForEach(model.agentChoices(keeping: model.config.planner.agent)) { Text($0.name).tag($0.id) }
        } label: {
          SettingLabel(.planner, "Reads your ramble and the project, never edits it, and proposes agent sessions.")
        }
        .setting(.planner)
        Picker(selection: $model.config.planner.model) {
          Text("Agent default").tag(String?.none)
          ForEach(modelChoices, id: \.self) { Text($0).tag(String?.some($0)) }
        } label: {
          SettingLabel(.plannerModel)
        }
        .setting(.plannerModel)
        Picker(selection: $model.config.planner.effort) {
          Text("Agent default").tag(String?.none)
          ForEach(effortChoices, id: \.self) { Text($0).tag(String?.some($0)) }
        } label: {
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
