import SwiftUI
import WalrusCore

/// Settings › Island: the optional Dynamic Island, which display hosts it, and when it stays up.
struct IslandSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    let on = model.config.island.enabled
    Form {
      Section {
        Toggle("Show the Dynamic Island", isOn: $model.config.island.enabled)
        Picker("Display", selection: $model.config.island.display) {
          Text("Built-in notch (or primary)").tag(IslandDisplayMode.auto)
          Text("Primary display").tag(IslandDisplayMode.primary)
          Text("Active display").tag(IslandDisplayMode.active)
        }
        .disabled(!on)
        Toggle("Show permission banner", isOn: $model.config.island.showPermissionPeek)
          .disabled(!on)
        Toggle("Show when an agent finishes", isOn: $model.config.island.showCompletions)
          .disabled(!on)
        Toggle("Keep it on screen when idle", isOn: $model.config.island.showWhenIdle)
          .disabled(!on)
      } footer: {
        Text(
          "The island anchors to your display while agents are working or waiting for approval. "
            + "Approve requests inline, send a quick follow-up, or stop a turn without leaving your current app."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }
}
