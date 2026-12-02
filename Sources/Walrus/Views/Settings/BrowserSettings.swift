import SwiftUI
import WalrusBrowser
import WalrusCore

/// Settings → Browser: the built-in browser agents drive through the walrus MCP's `browser_*` tools.
struct BrowserSettings: View {
  @Environment(AppModel.self) private var model
  @State private var applyStatus: String?

  var body: some View {
    @Bindable var model = model
    Form {
      Section {
        Toggle("Give agents the built-in Walrus browser", isOn: $model.config.browserEnabled)
        HStack {
          Text("Sessions list the browser tools when they start. Reconnect open sessions to add or remove them now.")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Apply to Sessions") {
            let result = model.applySubagentConfigToSessions(includeSubagents: true)
            applyStatus = result.reconnected == 0 && result.deferred == 0
              ? "No idle sessions to reconnect."
              : "Reconnected \(result.reconnected) session\(result.reconnected == 1 ? "" : "s")"
                + (result.deferred > 0 ? "; \(result.deferred) busy or in Terminal UI will update when restarted." : ".")
          }
        }
        if let applyStatus {
          Text(applyStatus).font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Open the browser pane when an agent starts browsing", isOn: $model.config.browserAutoOpen)
          .disabled(!model.config.browserEnabled)
      } header: {
        Text("Browser")
      } footer: {
        Text("Each agent session, including a subagent, can open its own page. Click the globe on the thread to watch or take over. Hiding the pane lets the agent keep browsing. Ramble planners never get a browser.")
          .font(.caption).foregroundStyle(.secondary)
      }

      Section {
        Toggle("Allow sites other than local addresses", isOn: $model.config.browserAllowExternal)
          .disabled(!model.config.browserEnabled)
      } header: {
        Text("Safety")
      } footer: {
        Text("Off by default: agents can only open \(BrowserURLPolicy.localNames), and pages and their frames can't navigate elsewhere. Turning it off also leaves any page that's on another site. Every page uses a fresh private profile, so it never sees cookies or logins from your own browsers, and its cookies and storage are discarded when it closes.")
          .font(.caption).foregroundStyle(.secondary)
      }

      Section("Open Browsers") {
        if model.browsers.pages.isEmpty {
          Text("None").foregroundStyle(.secondary)
        } else {
          ForEach(model.browsers.pages, id: \.id) { page in
            HStack(spacing: 8) {
              AgentLogo(agent: page.thread.agent, size: 13).frame(width: 16)
              VStack(alignment: .leading, spacing: 1) {
                Text(page.thread.title).lineLimit(1)
                Text(page.url?.absoluteString ?? "No page yet")
                  .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                  .lineLimit(1).truncationMode(.middle)
              }
              Spacer()
              Button("Show") { model.showBrowser(page) }
              Button("Close") { model.closeBrowser(page) }
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}
