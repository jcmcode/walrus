import SwiftUI
import WalrusCore

/// Settings › Island: the optional Dynamic Island and when it stays up.
struct IslandSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    let on = model.config.island.enabled
    Form {
      Section {
        Toggle("Show the Dynamic Island", isOn: $model.config.island.enabled)
        Toggle("Show when an agent finishes", isOn: $model.config.island.showCompletions)
          .disabled(!on)
        Toggle("Keep it on screen when idle", isOn: $model.config.island.showWhenIdle)
          .disabled(!on)
      } footer: {
        Text(
          "The island appears on your primary display while agents are working or waiting for input. "
            + "Click it to review a request, send a follow-up, or start a new thread."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }
}
