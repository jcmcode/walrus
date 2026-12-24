import SwiftUI
import WalrusBrowser
import WalrusCore

/// Settings → Browser: the built-in browser agents drive through the walrus MCP's `browser_*` tools.
struct BrowserSettings: View {
  @Environment(AppModel.self) private var model
  @State private var applyStatus: String?

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection {
        SettingToggle(
          .browser,
          "Each session gets its own page. Click the globe on a thread to watch or take over. Ramble planners never get a browser.",
          isOn: $model.config.browserEnabled)
        LabeledContent {
          Button("Apply to Sessions") {
            let result = model.applySubagentConfigToSessions(includeSubagents: true)
            applyStatus = result.reconnected == 0 && result.deferred == 0
              ? "No idle sessions to reconnect."
              : "Reconnected \(result.reconnected) session\(result.reconnected == 1 ? "" : "s")"
                + (result.deferred > 0 ? "; \(result.deferred) busy or in Terminal UI will update when restarted." : ".")
          }
        } label: {
          SettingLabel(
            "Open sessions", applyStatus ?? "Sessions pick up this change when they start. Reconnect them to change it now.")
        }
        SettingToggle(
          .browserAutoOpen, "When off, pages load out of sight until you open them.", isOn: $model.config.browserAutoOpen)
          .disabled(!model.config.browserEnabled)
      }

      SettingsSection(
        "Safety",
        note: "Pages never see cookies or logins from your own browsers. Their cookies and storage are discarded when they close."
      ) {
        SettingToggle(
          .browserExternal,
          "When off, agents can only open \(BrowserURLPolicy.localNames). Turning it off also leaves any page that's on another site.",
          isOn: $model.config.browserAllowExternal)
          .disabled(!model.config.browserEnabled)
      }

      SettingsSection(
        SettingID.browserTools.title,
        note: "Click the status line in the browser’s pane to see what the agent did."
      ) {
        VStack(alignment: .leading, spacing: 5) {
          ForEach(BrowserTools.all) { Text($0.summary) }
        }
        .setting(.browserTools)
      }

      SettingsSection(SettingID.openBrowsers.title) {
        if model.browsers.pages.isEmpty {
          Text("None").foregroundStyle(Theme.textMuted).setting(.openBrowsers)
        } else {
          ForEach(model.browsers.pages, id: \.id) { page in
            HStack(spacing: 8) {
              AgentLogo(agent: page.thread.agent, size: 13).frame(width: 16)
              VStack(alignment: .leading, spacing: 1) {
                Text(page.thread.title).lineLimit(1)
                Text(page.url?.absoluteString ?? "No page yet")
                  .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
                  .lineLimit(1).truncationMode(.middle)
              }
              Spacer()
              Button("Show") { model.showBrowser(page) }
              Button("Close") { model.closeBrowser(page) }
            }
          }
          .setting(.openBrowsers)
        }
      }
    }
  }
}
