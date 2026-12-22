import AppKit
import SwiftUI
import WalrusCore

/// What raises a macOS notification.
struct NotificationSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection("Agents") {
        SettingToggle(.notifyThreads, "You can also mute a single thread from its menu.", isOn: $model.config.notifications)
        NotificationEventToggles().setting(.notifyEvents)
        SettingToggle(.notifySound, isOn: $model.config.notifySound)
          .disabled(!model.config.notifications)
      }
      SettingsSection("Also notify me about") {
        SettingToggle(.notifyGitHub, isOn: $model.config.notifyGitHub)
        SettingToggle(.notifyUsage, isOn: $model.config.notifyUsage)
      }
    }
  }
}

/// What the agents have used, then how often their plan limits are read and which one the
/// compact view shows.
struct UsageSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    let agents = UsageMerge.compactWindowAgents.filter { model.config.agent($0) != nil }
    SettingsPage {
      TokenUsageSections(store: model.tokenUsage)
      SettingsSection("Plan limits") {
        Picker(selection: $model.config.usageRefresh) {
          Text("Every 15 seconds").tag(15.0)
          Text("Every 30 seconds").tag(30.0)
          Text("Every minute").tag(60.0)
          Text("Every 2 minutes").tag(120.0)
          Text("Every 5 minutes").tag(300.0)
          if ![15, 30, 60, 120, 300].contains(model.config.usageRefresh) {
            Text("Every \(model.config.usageRefreshDisplaySeconds) seconds").tag(model.config.usageRefresh)
          }
        } label: {
          SettingLabel(.usageRefresh)
        }
        .setting(.usageRefresh)
      }
      if !agents.isEmpty {
        SettingsSection(
          SettingID.usageCompact.title,
          note: "The collapsed usage panel has room for one limit per agent. Most used picks the one closest to running out."
        ) {
          ForEach(agents, id: \.self) { agent in
            Picker(model.config.agent(agent)?.name ?? agent.capitalized, selection: compactBinding(agent)) {
              let options = UsageMerge.compactOptions(
                snapshot: model.usageMonitor.snapshots.first { $0.agent == agent },
                saved: model.config.usageCompactWindow[agent])
              ForEach(options, id: \.self) { w in
                Text(w == "auto" ? "Most used" : UsageMerge.windowTitle(w)).tag(w)
              }
            }
          }
          .setting(.usageCompact)
        }
      }
    }
  }

  private func compactBinding(_ agent: String) -> Binding<String> {
    Binding(
      get: { model.config.usageCompactWindow[agent] ?? "auto" },
      set: { model.config.usageCompactWindow[agent] = $0 == "auto" ? nil : $0 })
  }
}

struct GitHubSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection(note: "Pull request notifications are in Notifications.") {
        SettingToggle(
          .githubPolling, "Reads each project's open issues and pull requests through the gh command line tool.",
          isOn: $model.config.githubPolling)
        Picker(selection: $model.config.githubPollInterval) {
          Text("1 minute").tag(60.0)
          Text("2 minutes").tag(120.0)
          Text("5 minutes").tag(300.0)
          Text("15 minutes").tag(900.0)
          if ![60, 120, 300, 900].contains(model.config.githubPollInterval) {
            Text("\(Int(model.config.githubPollInterval)) seconds").tag(model.config.githubPollInterval)
          }
        } label: {
          SettingLabel(.githubInterval)
        }
        .setting(.githubInterval)
        .disabled(!model.config.githubPolling)
      }
    }
  }
}

/// The embedded terminals' look, and the Ghostty file behind it.
struct TerminalSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    let ghostty = model.config.terminalUsesGhosttyConfig
    SettingsPage {
      SettingsSection {
        Picker(selection: $model.config.terminalUsesGhosttyConfig) {
          Text("Match Walrus").tag(false)
          Text("Use my Ghostty config").tag(true)
        } label: {
          SettingLabel(
            .terminalStyle,
            ghostty
              ? "Fonts, colors and themes come from ~/.config/ghostty/config.ghostty (or config)."
              : "Colors follow the theme and accent, and the font is the code font in Appearance. Ghostty.app isn't needed.")
        }
        .setting(.terminalStyle)
        if !ghostty {
          SettingSizeSlider(id: .terminalFontSize, value: $model.config.terminalFontSize, range: 9...22)
        }
      }
      SettingsSection {
        LabeledContent {
          HStack(spacing: 8) {
            Button(ghostty ? "Open Ghostty Config" : "Open terminal.conf") {
              if ghostty { Self.openGhosttyConfig() } else { Self.openOverrides() }
            }
            Button("Reload") { TerminalCache.shared.reloadConfig() }
              .help("Reload the terminal config in open terminals")
          }
        } label: {
          SettingLabel(
            .terminalConfig,
            ghostty ? "Reload after you save it." : "Optional overrides in Ghostty syntax, applied on top of the theme.")
        }
        .setting(.terminalConfig)
      }
    }
  }

  @MainActor
  static func openOverrides() {
    let path = TerminalThemeConfig.overridesPath
    let fm = FileManager.default
    if !fm.fileExists(atPath: path) {
      try? fm.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      fm.createFile(
        atPath: path,
        contents: Data(
          """
          # Walrus terminal overrides (Ghostty config syntax), applied after the theme.
          # Save, then use View › Reload Terminal Config. Examples:
          # font-family = "JetBrains Mono"
          # cursor-style = block
          # palette = 4=#5f87ff

          """.utf8))
    }
    openInEditor(URL(fileURLWithPath: path))
  }

  @MainActor
  static func openInEditor(_ url: URL) {
    // An isolated run (snapshots, soaks) opens nothing, not even the fallback editor.
    guard !Snapshots.isIsolatedRun else { return }
    if AppModel.shared.openInConfiguredEditor(url) { return }
    if let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
      NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  @MainActor
  static func openGhosttyConfig() {
    let fm = FileManager.default
    let dir = NSHomeDirectory() + "/.config/ghostty"
    var path = [dir + "/config.ghostty", dir + "/config"].first { fm.fileExists(atPath: $0) }
    if path == nil {
      try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
      path = dir + "/config.ghostty"
      fm.createFile(atPath: path!, contents: Data())
    }
    openInEditor(URL(fileURLWithPath: path!))
  }
}
