import SwiftUI
import WalrusCore

/// The optional Dynamic Island, which display hosts it, and when it stays up.
struct IslandSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection {
        SettingToggle(
          .island,
          "Appears at the top of your display while agents work or wait for you. Approve requests, reply or stop a turn from any app.",
          isOn: $model.config.island.enabled)
      }
      SettingsSection {
        Picker(selection: $model.config.island.display) {
          Text("Built-in notch (or primary)").tag(IslandDisplayMode.auto)
          Text("Primary display").tag(IslandDisplayMode.primary)
          Text("Active display").tag(IslandDisplayMode.active)
        } label: {
          SettingLabel(.islandDisplay)
        }
        .setting(.islandDisplay)
        SettingToggle(.islandPermissions, isOn: $model.config.island.showPermissionPeek)
        SettingToggle(.islandFinished, isOn: $model.config.island.showCompletions)
        SettingToggle(.islandIdle, isOn: $model.config.island.showWhenIdle)
      }
      .disabled(!model.config.island.enabled)
    }
  }
}
