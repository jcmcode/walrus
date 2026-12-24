import AppKit
import SwiftUI
import WalrusCore

/// What a new session is, where its worktree goes, the editor and updates.
struct GeneralSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection("New sessions") {
        Picker(selection: $model.config.unifiedByDefault) {
          Text("Unified chat").tag(true)
          Text("Agent session").tag(false)
        } label: {
          SettingLabel(
            .newSessionKind,
            model.config.unifiedByDefault
              ? "⌘N opens a chat where you pick the agent and model, and can switch later. ⇧⌘N starts an agent session."
              : "⌘N asks for the agent first. ⇧⌘N opens a unified chat, where you pick and switch agents in the chat.")
        }
        .setting(.newSessionKind)
        SettingToggle(
          .newChatWorktree,
          "On a new branch named from your first message. You can still pick Local in the chat; projects without git always start Local.",
          isOn: $model.config.unifiedWorktreeByDefault)
        Picker(selection: $model.config.configuredDefaultAgent) {
          Text("Automatic").tag(nil as String?)
          ForEach(model.agentChoices(keeping: model.config.configuredDefaultAgent)) { Text($0.name).tag(Optional($0.id)) }
        } label: {
          SettingLabel(.defaultAgent)
        }
        .setting(.defaultAgent)
        SettingToggle(.rememberAgent, isOn: $model.config.rememberLastAgent)
      }

      SettingsSection("Worktrees") {
        Picker(
          selection: Binding(
            get: { model.config.usesWorktreeFolder ? "folder" : "sibling" },
            set: { v in
              if v == "sibling" { model.config.worktreeRoot = "sibling" } else { chooseFolder() }
            })
        ) {
          Text("Next to the repo").tag("sibling")
          Text("In a folder…").tag("folder")
        } label: {
          SettingLabel(.worktreeLocation, model.config.usesWorktreeFolder ? nil : "In <repo>.worktrees, beside the project.")
        }
        .setting(.worktreeLocation)
        if model.config.usesWorktreeFolder {
          LabeledContent {
            HStack {
              Text(model.config.worktreeRoot).font(Theme.mono(12)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(Theme.textMuted)
              Button("Choose…") { chooseFolder() }
            }
          } label: {
            SettingLabel(.worktreeFolder)
          }
          .setting(.worktreeFolder)
        }
        SettingToggle(
          .archiveRemovesWorktree,
          "Only worktrees Walrus made. The chat, its branch and uncommitted changes are kept, and you can recreate the worktree. A subagent’s branch is deleted once its work is merged.",
          isOn: $model.config.archiveRemovesWorktree)
      }

      SettingsSection("Files") {
        EditorSetting()
        SettingToggle(
          .languageServers,
          "Errors, autocomplete and go to definition in Walrus's editor, from language servers installed on this Mac. "
            + "You turn it on once for each project, in the editor's status bar.",
          isOn: $model.usesLanguageServers)
      }

      SettingsSection(SettingID.updates.title) { UpdateSettings().setting(.updates) }
    }
  }

  @MainActor
  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Use Folder"
    if panel.runModal() == .OK, let url = panel.url { model.config.worktreeRoot = url.path }
  }
}

/// The editor "Open in Editor" and ⌘-clicked file links use, with what the text means now.
struct EditorSetting: View {
  @Environment(AppModel.self) private var model
  /// Kept in state: working it out stats app folders and every PATH entry, which `body` (re-run
  /// on each keystroke and redraw) must not do.
  @State private var summary: ExternalEditorTarget.Summary?

  var body: some View {
    @Bindable var model = model
    let setting = model.config.externalEditor
    VStack(alignment: .leading, spacing: 4) {
      SettingCodeField(title: SettingID.editor.title, text: $model.config.externalEditor, prompt: "Default app")
      Text(summary?.text ?? " ").settingsNote(summary?.isInvalid == true ? Theme.red : Theme.textMuted)
    }
    .setting(.editor)
    // Once when the row appears, so it never shows blank (and offscreen snapshots have it).
    .onAppear { if summary == nil { summary = ExternalEditorTarget.summary(setting) } }
    .task(id: setting) {
      // While typing: after a pause, and off the main thread.
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      let fresh = await Task.detached(priority: .userInitiated) { ExternalEditorTarget.summary(setting) }.value
      if !Task.isCancelled { summary = fresh }
    }
  }
}

/// The installed version and how updates arrive.
private struct UpdateSettings: View {
  @State private var updater = AppUpdater.shared

  var body: some View {
    @Bindable var updater = updater
    LabeledContent {
      if updater.isAvailable {
        Button("Check for Updates…") { updater.checkForUpdates() }
          .disabled(!updater.canCheckForUpdates)
      }
    } label: {
      SettingLabel("Walrus \(AppUpdater.currentVersion)", detail)
    }
    if updater.isAvailable {
      Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
      Toggle("Download and install updates automatically", isOn: $updater.automaticallyDownloads)
        .disabled(!updater.automaticallyChecks)
    }
  }

  private var detail: String? {
    guard updater.isAvailable else {
      return "Updates are available in the bundled app (scripts/bundle.sh), not `swift run` builds."
    }
    return updater.lastCheck.map { "Last checked \($0.formatted(.relative(presentation: .named)))" }
  }
}
