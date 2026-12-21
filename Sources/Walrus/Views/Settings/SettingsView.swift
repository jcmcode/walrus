import AppKit
import SwiftUI
import WalrusCore

enum SettingsTab: String {
  case general, appearance, island, agents, subagents, browser, ramble, status, terminal

  static let selectionKey = "selectedSettingsTab"
}

/// Settings window (⌘,). Every change is saved to config.json immediately.
struct SettingsView: View {
  @Environment(AppModel.self) private var model
  @AppStorage(SettingsTab.selectionKey) private var selection = SettingsTab.general

  var body: some View {
    TabView(selection: $selection) {
      GeneralSettings()
        .tabItem { Label("General", systemImage: "gearshape") }
        .tag(SettingsTab.general)
      AppearanceSettings()
        .tabItem { Label("Appearance", systemImage: "paintbrush") }
        .tag(SettingsTab.appearance)
      IslandSettings()
        .tabItem { Label("Island", systemImage: "capsule") }
        .tag(SettingsTab.island)
      AgentsSettings()
        .tabItem { Label("Agents", systemImage: "person.2") }
        .tag(SettingsTab.agents)
      SubagentsSettings()
        .tabItem { Label("Subagents", systemImage: "point.3.connected.trianglepath.dotted") }
        .tag(SettingsTab.subagents)
      BrowserSettings()
        .tabItem { Label("Browser", systemImage: "globe") }
        .tag(SettingsTab.browser)
      RambleSettings()
        .tabItem { Label("Ramble", systemImage: "megaphone") }
        .tag(SettingsTab.ramble)
      StatusSettingsTab()
        .tabItem { Label(StatusFeature.name, systemImage: StatusFeature.symbol) }
        .tag(SettingsTab.status)
      TerminalSettings()
        .tabItem { Label("Terminal", systemImage: "terminal") }
        .tag(SettingsTab.terminal)
    }
    .frame(width: 660, height: 600)
    .onChange(of: model.config) { _, _ in model.saveConfig() }
  }
}

/// A point-size slider with its value beside it.
private func fontSizeRow(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
  LabeledContent(title) {
    HStack {
      Slider(value: value, in: range, step: 1).frame(width: 170)
      Text("\(Int(value.wrappedValue)) pt").monospacedDigit().frame(width: 44)
    }
  }
}

private struct GeneralSettings: View {
  @Environment(AppModel.self) private var model

  /// An empty root means "sibling" everywhere worktrees are made (`Git.worktreePath`).
  private var customRoot: Bool { model.config.worktreeRoot != "sibling" && !model.config.worktreeRoot.isEmpty }

  var body: some View {
    @Bindable var model = model
    Form {
      Section {
        Picker(selection: $model.config.unifiedByDefault) {
          Text("Agent session").tag(false)
          Text("Unified chat").tag(true)
        } label: {
          Text("New sessions open as")
          Text(model.config.unifiedByDefault
            ? "⌘N opens a unified chat: one chat where you pick, and can later switch, the agent and model. ⇧⌘N starts an agent session."
            : "⌘N starts an agent session: pick the agent first, as always. ⇧⌘N opens a unified chat, where you pick and switch agents in the chat.")
        }
        Toggle(isOn: $model.config.unifiedWorktreeByDefault) {
          Text("Unified chats start in a new worktree")
          Text("On a new branch named from the first message. You can still pick Local in the chat; projects that aren't git repositories always start Local.")
        }
      } header: {
        Text("New Sessions")
      }

      Picker("Default agent", selection: $model.config.configuredDefaultAgent) {
        Text("Automatic").tag(nil as String?)
        ForEach(model.agentChoices(keeping: model.config.configuredDefaultAgent)) { Text($0.name).tag(Optional($0.id)) }
      }
      Toggle("Remember last used agent for new threads", isOn: $model.config.rememberLastAgent)

      Picker(
        "Worktrees",
        selection: Binding(
          get: { customRoot ? "folder" : "sibling" },
          set: { v in
            if v == "sibling" { model.config.worktreeRoot = "sibling" } else { chooseFolder() }
          })
      ) {
        Text("Next to the repo (<repo>.worktrees/)").tag("sibling")
        Text("In a folder…").tag("folder")
      }
      if customRoot {
        LabeledContent("Folder") {
          HStack {
            Text(model.config.worktreeRoot).lineLimit(1).truncationMode(.middle)
              .foregroundStyle(.secondary)
            Button("Choose…") { chooseFolder() }
          }
        }
      }

      Toggle("Remove a thread’s worktree when it is archived", isOn: $model.config.archiveRemovesWorktree)
        .help("Only worktrees Walrus made. The thread, its transcript and its branch are kept, and uncommitted changes are saved. Choose Recreate Worktree on the thread to continue it.")

      Toggle("Notifications when an agent needs input or finishes", isOn: $model.config.notifications)
      NotificationEventToggles()
      Toggle("Play a sound", isOn: $model.config.notifySound)
        .disabled(!model.config.notifications)
      Toggle("Notify on pull request CI and review changes", isOn: $model.config.notifyGitHub)
      Toggle("Notify when usage nears its limit", isOn: $model.config.notifyUsage)

      Picker("Usage refresh", selection: $model.config.usageRefresh) {
        Text("15 seconds").tag(15.0)
        Text("30 seconds").tag(30.0)
        Text("1 minute").tag(60.0)
        Text("2 minutes").tag(120.0)
        Text("5 minutes").tag(300.0)
        if ![15, 30, 60, 120, 300].contains(model.config.usageRefresh) {
          Text("\(model.config.usageRefreshDisplaySeconds) seconds").tag(model.config.usageRefresh)
        }
      }

      ForEach(UsageMerge.compactWindowAgents.filter { model.config.agent($0) != nil }, id: \.self) { agent in
        Picker("\(model.config.agent(agent)?.name ?? agent.capitalized) in compact usage", selection: compactBinding(agent)) {
          let options = UsageMerge.compactOptions(
            snapshot: model.usageMonitor.snapshots.first { $0.agent == agent },
            saved: model.config.usageCompactWindow[agent])
          ForEach(options, id: \.self) { w in
            Text(w == "auto" ? "Most used" : UsageMerge.windowTitle(w)).tag(w)
          }
        }
      }

      Toggle("Poll GitHub for issues & PRs", isOn: $model.config.githubPolling)
      Picker("GitHub refresh", selection: $model.config.githubPollInterval) {
        Text("1 minute").tag(60.0)
        Text("2 minutes").tag(120.0)
        Text("5 minutes").tag(300.0)
        Text("15 minutes").tag(900.0)
        if ![60, 120, 300, 900].contains(model.config.githubPollInterval) {
          Text("\(Int(model.config.githubPollInterval)) seconds").tag(model.config.githubPollInterval)
        }
      }
      .disabled(!model.config.githubPolling)

      ExternalEditorSettingsSection()
      UpdateSettingsSection()
    }
    .formStyle(.grouped)
  }

  private func compactBinding(_ agent: String) -> Binding<String> {
    Binding(
      get: { model.config.usageCompactWindow[agent] ?? "auto" },
      set: { model.config.usageCompactWindow[agent] = $0 == "auto" ? nil : $0 })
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

struct AppearanceSettings: View {
  @Environment(AppModel.self) private var model

  /// The active theme's own accent first, then the presets (minus any duplicate of it).
  private var swatches: [(name: String, hex: String)] {
    let theme = ThemePalette.resolve(model.config.appearance)
    let own = (name: "\(theme.name) default", hex: theme.accentHex)
    return [own] + Theme.accentPresets.filter { $0.hex.caseInsensitiveCompare(own.hex) != .orderedSame }
  }

  var body: some View {
    @Bindable var model = model
    Form {
      Section(model.config.appearance == ThemePalette.systemID ? "Match System" : Theme.palette.name) {
        if Theme.palette.adjustableSurfaces {
          ThemeSurfaceControls(themeID: model.config.appearance).id(model.config.appearance)
        }
        Picker("Component finish", selection: Binding(
          get: { ComponentFinish(rawValue: model.config.componentFinish)?.rawValue ?? "automatic" },
          set: { model.config.componentFinish = $0 }
        )) {
          Text("Theme default").tag("automatic")
          ForEach(ComponentFinish.allCases, id: \.self) { finish in
            Text(finish.rawValue.capitalized).tag(finish.rawValue)
          }
        }

        LabeledContent("Accent color") {
          HStack(spacing: 8) {
            ForEach(Array(swatches.enumerated()), id: \.element.hex) { i, swatch in
              let active = model.config.accentHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
              Button {
                model.config.accentHex = swatch.hex
              } label: {
                Circle()
                  .fill(Color(hexString: swatch.hex) ?? Theme.accent)
                  .frame(width: 18, height: 18)
                  .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                  .overlay(
                    Circle().strokeBorder(active ? Color.primary.opacity(0.75) : .clear, lineWidth: 1.5)
                      .padding(-3.5)
                  )
                  .padding(3.5)
              }
              .buttonStyle(.plain)
              .help(swatch.name)
              .accessibilityLabel(swatch.name)
              .accessibilityAddTraits(active ? .isSelected : [])
              if i == 0 { Divider().frame(height: 16) }
            }
            TextField("Accent hex", text: $model.config.accentHex, prompt: Text("#7C9CFF"))
              .labelsHidden()
              .font(Theme.mono(11.5))
              .frame(width: 78)
          }
        }

        Toggle("Compact sidebar density", isOn: $model.config.compact)
      }

      Section("Theme") { ThemePicker() }

      AppIconSettingsSections()

      Section("Typography") {
        fontSizeRow("Chat font size", value: $model.config.chatFontSize, in: 10...20)

        TextField(
          "Monospace font",
          text: $model.config.monoFont,
          prompt: Text(ThemeState.shared.ghosttyDetectedFont ?? "SF Mono (System Default)")
        )
        .font(Theme.mono(12))
      }
    }
    .formStyle(.grouped)
  }
}

private struct TerminalSettings: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Form {
      Section {
        Picker("Terminal style", selection: $model.config.terminalUsesGhosttyConfig) {
          Text("Match Walrus theme").tag(false)
          Text("Use my Ghostty config").tag(true)
        }
        .pickerStyle(.radioGroup)
        Text(
          model.config.terminalUsesGhosttyConfig
            ? "Fonts, colors and themes come from ~/.config/ghostty/config.ghostty (or config)."
            : "Colors follow the active theme and accent, and the font follows the monospace font in Appearance. Ghostty.app isn't needed."
        )
        .font(.callout).foregroundStyle(.secondary)
      }

      if !model.config.terminalUsesGhosttyConfig {
        Section("Font") {
          fontSizeRow("Font size", value: $model.config.terminalFontSize, in: 9...22)
        }
        Section("Advanced") {
          Text("Optional overrides in Ghostty config syntax, applied on top of the theme.")
            .font(.callout).foregroundStyle(.secondary)
          HStack(spacing: 10) {
            Button("Open terminal.conf") { Self.openOverrides() }
            Button("Reload Terminal Config") { TerminalCache.shared.reloadConfig() }
          }
        }
      } else {
        Section {
          HStack(spacing: 10) {
            Button("Open Ghostty config") { Self.openGhosttyConfig() }
            Button("Reload Terminal Config") { TerminalCache.shared.reloadConfig() }
          }
        }
      }
    }
    .formStyle(.grouped)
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
