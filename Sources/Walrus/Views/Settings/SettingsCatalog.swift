import Foundation
import WalrusCore

/// Raw values are persisted as the last opened tab; keep existing values stable.
enum SettingsTab: String, CaseIterable, Identifiable {
  case general, appearance, appIcon, notifications, island
  case agents, devices, subagents, ramble, status
  case editor, terminal, browser, usage, github
  case docs

  static let selectionKey = "selectedSettingsTab"

  var id: String { rawValue }

  static let groups: [[SettingsTab]] = [
    [.general, .appearance, .appIcon, .notifications, .island],
    [.agents, .devices, .subagents, .ramble, .status],
    [.editor, .terminal, .browser, .github, .usage],
    [.docs],
  ]

  var title: String { label.title }
  var symbol: String { label.symbol }

  private var label: (title: String, symbol: String) {
    switch self {
    case .general: ("General", "gearshape")
    case .appearance: ("Appearance", "paintbrush")
    case .appIcon: ("App icon", "app")
    case .notifications: ("Notifications", "bell")
    case .island: ("Island", "capsule")
    case .agents: ("Agents", "person.2")
    case .devices: ("Devices", "server.rack")
    case .subagents: ("Subagents", "point.3.connected.trianglepath.dotted")
    case .ramble: ("Ramble", "waveform")
    case .status: (StatusFeature.name, StatusFeature.symbol)
    case .editor: ("Editor", "curlybraces")
    case .terminal: ("Terminal", "terminal")
    case .browser: ("Browser", "globe")
    case .usage: ("Usage", "gauge.with.dots.needle.50percent")
    case .github: ("GitHub", "tray.full")
    case .docs: ("Docs", "book")
    }
  }
}

/// Searchable settings. Pages must label rows from here and mark them with `.setting(_:)`;
/// `SettingsSnapshots` fails if a page and this enum disagree.
enum SettingID: String, CaseIterable, Identifiable {
  // General
  case newSessionKind, newChatWorktree, defaultAgent, rememberAgent
  case worktreeLocation, worktreeFolder, archiveRemovesWorktree
  /// External editor app (the built-in editor has its own tab).
  case editor, languageServers, updates
  // Appearance
  case chatFontSize, codeFont, compactSidebar
  case accentColor, surfaceTint, windowMaterial, componentFinish, theme
  // App icon
  case iconColors, iconGlyph
  // Notifications
  case notifyBlocked, notifyThreads, notifyEvents, notifySound, notifyGitHub, notifyUsage
  // Island
  case island, islandDisplay, islandPermissions, islandFinished, islandIdle
  // Agents
  case agentList
  // Devices
  case remoteDevices, deviceList
  // Subagents
  case subagents, subagentBridge, subagentRoles, subagentApprove, subagentDepth, subagentWorktrees, subagentSkill
  // Ramble
  case planner, plannerModel, plannerEffort
  // Status
  case status, statusButton, statusBadge
  case statusSchedule, statusOnlyActive, statusAgent, statusModel, statusEffort, statusThreads, statusTimeLimit
  case statusProjects
  // Editor
  case editorFont, editorFontSize, editorLineHeight
  case editorWraps, editorLineNumbers, editorCurrentLine
  case editorIndent, editorTabWidth, editorTrims, editorFinalNewline
  // Terminal
  case terminalStyle, terminalFontSize, terminalConfig
  // Browser
  case browser, browserAutoOpen, browserExternal, browserTools, openBrowsers
  // Usage
  case tokenUsage, usageRefresh, usageCompact
  // GitHub
  case githubPolling, githubInterval

  var id: String { rawValue }

  var title: String { entry.title }
  var tab: SettingsTab { entry.tab }

  private var entry: (tab: SettingsTab, title: String, keywords: String) {
    switch self {
    case .newSessionKind: (.general, "New sessions open as", "unified chat agent session command n thread")
    case .newChatWorktree: (.general, "Start unified chats in a new worktree", "git branch local isolate")
    case .defaultAgent: (.general, "Default agent", "claude codex automatic new thread")
    case .rememberAgent: (.general, "Start new threads with the last agent used", "remember default")
    case .worktreeLocation: (.general, "Keep worktrees", "folder location path sibling git")
    case .worktreeFolder: (.general, "Worktree folder", "location path choose")
    case .archiveRemovesWorktree: (.general, "Remove a thread’s worktree when it is archived", "delete clean up disk")
    case .editor: (.general, "Open files in", "external editor vs code cursor zed xcode app command")
    case .languageServers:
      (.general, "Code intelligence", "language server lsp autocomplete completion errors diagnostics definition hover")
    case .updates: (.general, "Updates", "version automatic check download install release")

    case .chatFontSize: (.appearance, "Chat text size", "font typography zoom bigger smaller")
    case .codeFont: (.appearance, "Code font", "monospace mono typography family terminal")
    case .compactSidebar: (.appearance, "Compact sidebar", "density rows spacing")
    case .accentColor: (.appearance, "Accent color", "highlight tint hex")
    case .surfaceTint: (.appearance, "Background tint", "surface color")
    case .windowMaterial: (.appearance, "Window background", "material opaque transparent foggy glass blur")
    case .componentFinish: (.appearance, "Surface finish", "component matte enamel prism paper racing inlay classic")
    case .theme: (.appearance, "Theme", "dark light mode match system color scheme "
      + ThemePalette.all.map(\.name).joined(separator: " "))

    case .iconColors: (.appIcon, "Icon colors", "palette gradient glow custom background")
    case .iconGlyph: (.appIcon, "Icon", "dock menu bar logo mascot " + AppIconGlyph.all.map(\.name).joined(separator: " "))

    case .notifyBlocked: (.notifications, "macOS is blocking notifications from Walrus.", "permission allow denied system settings")
    case .notifyThreads: (.notifications, "Notify me about agents", "alerts banner needs input finishes")
    case .notifyEvents: (.notifications, "Which agent events notify", "needs input finishes error alerts")
    case .notifySound: (.notifications, "Play a sound", "audio mute quiet")
    case .notifyGitHub: (.notifications, "Pull request checks and reviews", "github ci alerts")
    case .notifyUsage: (.notifications, "Usage close to its limit", "quota rate alerts")

    case .island: (.island, "Show the island", "dynamic notch overlay")
    case .islandDisplay: (.island, "Display", "monitor screen notch primary active")
    case .islandPermissions: (.island, "Show permission requests", "approve banner peek")
    case .islandFinished: (.island, "Show when an agent finishes", "completion done")
    case .islandIdle: (.island, "Keep it on screen when idle", "always visible")

    case .agentList: (.agents, "Installed and custom agents",
      "enable turn off add custom command environment variables env acp resume tui test reset "
        + AgentSpec.defaults.map(\.name).joined(separator: " "))

    case .remoteDevices: (.devices, "Remote devices",
      "ssh server remote host machine enable turn on off new")
    case .deviceList: (.devices, "Add a device",
      "ssh server remote host machine key identity port fingerprint connect add")

    case .subagents: (.subagents, "Let agents start and message each other", "enable cross-agent mcp bridge")
    case .subagentBridge: (.subagents, "Bridge", "setup flow apply sessions mcp health connection")
    case .subagentRoles: (.subagents, "Which agents take part", "invoke spawn launch allow participating")
    case .subagentApprove: (.subagents, "Approve subagents’ permission requests automatically", "auto-approve safety")
    case .subagentDepth: (.subagents, "Subagents can nest", "maximum depth levels recursion")
    case .subagentWorktrees: (.subagents, "Where subagents work", "worktree policy inherit folder require forbid")
    case .subagentSkill: (.subagents, "Install the walrus-subagents skill globally", "packaged skill")

    case .planner: (.ramble, "Planner agent", "tasks")
    case .plannerModel: (.ramble, "Planner model", "sonnet opus")
    case .plannerEffort: (.ramble, "Planner effort", "reasoning thinking")

    case .status: (.status, "Turn on \(StatusFeature.name)", "enable report outstanding work")
    case .statusButton: (.status, "Show the button in the top bar", "hide")
    case .statusBadge: (.status, "Show how many threads have something open", "badge count")
    case .statusSchedule: (.status, "Run", "schedule interval every minutes hour manually")
    case .statusOnlyActive: (.status, "Only when threads have new activity", "schedule")
    case .statusAgent: (.status, "Agent", "claude codex reset default")
    case .statusModel: (.status, "Model", "sonnet opus")
    case .statusEffort: (.status, "Effort", "reasoning thinking")
    case .statusThreads: (.status, "Threads per run", "maximum limit")
    case .statusTimeLimit: (.status, "Time limit", "timeout minutes")
    case .statusProjects: (.status, "Projects", "separate settings run now clear result per project")

    case .editorFont: (.editor, "Editor font", "code font family monospace typography")
    case .editorFontSize: (.editor, "Editor text size", "code font zoom bigger smaller")
    case .editorLineHeight: (.editor, "Line height", "code spacing leading")
    case .editorWraps: (.editor, "Wrap long lines", "code word wrap soft")
    case .editorLineNumbers: (.editor, "Line numbers", "code gutter")
    case .editorCurrentLine: (.editor, "Highlight the current line", "code caret cursor")
    case .editorIndent: (.editor, "Indent with", "code tabs spaces indentation detect")
    case .editorTabWidth: (.editor, "Tab width", "code tabs spaces indentation size")
    case .editorTrims: (.editor, "Remove spaces at the ends of lines", "code save trim trailing whitespace")
    case .editorFinalNewline: (.editor, "End files with a new line", "code save final newline insert")

    case .terminalStyle: (.terminal, "Colors and font", "ghostty style theme config")
    case .terminalFontSize: (.terminal, "Terminal text size", "font")
    case .terminalConfig: (.terminal, "Config file", "ghostty overrides terminal.conf reload open advanced")

    case .browser: (.browser, "Give agents the Walrus browser", "built-in web tools enable apply sessions")
    case .browserAutoOpen: (.browser, "Show the browser when an agent starts browsing", "pane auto open")
    case .browserExternal: (.browser, "Allow sites beyond this Mac", "external internet local addresses localhost safety")
    case .browserTools: (.browser, "What agents can do in the browser", "tools list click type screenshot console network javascript")
    case .openBrowsers: (.browser, "Open browsers", "pages show close")

    case .tokenUsage: (.usage, "Tokens and cost", "spend spending money price api analytics history statistics model agent project")
    case .usageRefresh: (.usage, "Refresh limits", "interval seconds minutes quota")
    case .usageCompact: (.usage, "Compact view shows", "window 5h weekly session limit most used")

    case .githubPolling: (.github, "Check for issues and pull requests", "github poll gh")
    case .githubInterval: (.github, "Check every", "github refresh poll interval minutes")
    }
  }

  /// False when hidden on its page, so search doesn't offer unmounted rows.
  func isShown(_ c: WalrusConfig) -> Bool {
    switch self {
    case .worktreeFolder: c.usesWorktreeFolder
    case .surfaceTint, .windowMaterial: ThemePalette.resolve(c.appearance).adjustableSurfaces
    // Depends on what macOS says, not on the config, so search never offers it.
    case .notifyBlocked: false
    case .deviceList: c.remoteDevicesEnabled
    case .statusButton, .statusBadge, .statusSchedule, .statusOnlyActive, .statusAgent, .statusModel,
      .statusEffort, .statusThreads, .statusTimeLimit, .statusProjects:
      c.status.enabled
    case .terminalFontSize: !c.terminalUsesGhosttyConfig
    case .usageCompact: UsageMerge.compactWindowAgents.contains { c.agent($0) != nil }
    default: true
    }
  }

  static func search(_ query: String, in config: WalrusConfig) -> [SettingID] {
    let wanted = SettingsSearch.words(query)
    guard !wanted.isEmpty else { return [] }
    var hits: [(id: SettingID, score: Int)] = []
    for id in allCases where id.isShown(config) {
      let (tab, title, keywords) = id.entry
      if let score = SettingsSearch.score(wanted, in: [(title, 6), (tab.title, 3), (keywords, 1)]) {
        hits.append((id, score))
      }
    }
    return SettingsSearch.ranked(hits)
  }
}

enum SettingsSearch {
  /// nil unless every word in `wanted` prefix-matches a word in `sources`.
  static func score(_ wanted: [String], in sources: [(text: String, weight: Int)]) -> Int? {
    let sources = sources.map { (words($0.text), $0.weight) }
    var score = 0
    for word in wanted {
      let best = sources.compactMap { list, weight in
        list.contains(word) ? weight + 1 : list.contains { $0.hasPrefix(word) } ? weight : nil
      }.max()
      guard let best else { return nil }
      score += best
    }
    return score
  }

  /// Best first. Stable: ties keep the window's own order.
  static func ranked<ID>(_ hits: [(id: ID, score: Int)]) -> [ID] {
    hits.enumerated()
      .sorted { ($0.element.score, $1.offset) > ($1.element.score, $0.offset) }
      .map(\.element.id)
  }

  static func words(_ s: String) -> [String] {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      .split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }
}

extension WalrusConfig {
  /// An empty root means "sibling" everywhere worktrees are made (`Git.worktreePath`).
  var usesWorktreeFolder: Bool { worktreeRoot != "sibling" && !worktreeRoot.isEmpty }
}
