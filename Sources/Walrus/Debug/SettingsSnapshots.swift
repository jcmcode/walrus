import AppKit
import SwiftUI
import WalrusCore

/// The Settings window, one shot per page plus search, and checks that the search list matches
/// what the pages show, that every page can be opened by its saved name, and that a result
/// scrolls its row into view.
@MainActor
enum SettingsSnapshots: SnapshotArea {
  /// Rows that `.setting(_:)` has put on screen since this was last emptied.
  static var mounted: Set<SettingID> = []

  static func render(_ r: Snapshots.Renderer) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let m = Snapshots.scratchModel(in: dir)
    // Synthetic, so the shots don't depend on (or show) the user's own settings.
    var config = WalrusConfig()
    config.appearance = r.model.config.appearance
    config.accentHex = ThemePalette.resolve(config.appearance).accentHex
    config.globalSubagentSkillEnabled = true
    config.island.enabled = true
    config.agents[3].enabled = false
    m.config = config
    m.previewInstalledAgents(["claude", "codex", "cursor"])
    var site = Project(name: "website", path: "/Users/dev/Projects/website")
    site.status = ProjectStatus(lastRun: Date().addingTimeInterval(-3600), lastError: "Timed out after 8 minutes.")
    m.projects = [Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk"), site]
    let theme = config.appearance
    let s = Snapshots.Renderer(dir: r.dir, model: m)

    func shot(_ name: String, _ tab: SettingsTab, height: CGFloat = SettingsView.size.height, query: String? = nil) {
      s.shot("settings-\(name)-\(theme)", CGSize(width: SettingsView.size.width, height: height), settle: 0.4) {
        SettingsView(previewTab: tab, previewQuery: query)
      }
    }

    for tab in SettingsTab.allCases { shot(tab.rawValue, tab) }
    shot("appearance-full", .appearance, height: 960)
    shot("editor-full", .editor, height: 860)
    shot("subagents-full", .subagents, height: 900)
    shot("status-full", .status, height: 1100)
    tokenUsage(s, m, theme)
    shot("search", .notifications, query: "font")
    shot("search-docs", .docs, query: "worktree")
    shot("search-mcp", .docs, query: "MCP")
    shot("search-empty", .general, query: "zzz")
    s.shot("settings-agents-open-\(theme)", CGSize(width: 624, height: 720), settle: 0.4) {
      AgentsSettings(expanded: "claude")
    }
    s.shot("settings-docs-open-\(theme)", CGSize(width: 624, height: 8100), settle: 0.4) {
      DocsSettings(expanded: Set(DocTopic.all.map(\.id)))
    }
    let found = SettingsNavigator()
    found.highlighted = .accentColor
    s.shot("settings-found-\(theme)", CGSize(width: 624, height: 420), settle: 0.4) {
      AppearanceSettings().environment(found)
    }
    var custom = AppIconSettings()
    custom.glyph = "headphones"
    custom.palette = AppIconSettings.customPalette
    custom.background = "#6E56CF"
    custom.backgroundEnd = "#2A1F5C"
    custom.ink = "#7CFFB2"
    custom.glow = 0.5
    m.config.appIcon = custom
    shot("appIcon-custom", .appIcon, height: 1700)
    m.config.appIcon = AppIconSettings()

    checkCatalog(m)
    checkSearch(m)
    checkDocs()
    checkWindow(m)
    // Leaves the run's own theme in place for later areas.
    Theme.apply(r.model.config)
  }

  /// Settings > Usage with synthetic history, and while it is first being read.
  private static func tokenUsage(_ s: Snapshots.Renderer, _ m: AppModel, _ theme: String) {
    func shot(_ name: String, _ preview: TokenUsagePreview, height: CGFloat = 900) {
      s.shot("settings-usage-\(name)-\(theme)", CGSize(width: SettingsView.size.width, height: height), settle: 0.6) {
        SettingsView(previewTab: .usage).environment(\.tokenUsagePreview, preview)
      }
    }
    let today = Calendar.current.startOfDay(for: Date())
    let models: [(agent: String, model: String, project: String, size: Int)] = [
      ("claude", "claude-opus-5-6", "website", 9), ("claude", "claude-haiku-5-5", "website", 30),
      ("claude", "claude-sonnet-5-6", "agent-sdk", 7), ("codex", "gpt-6.3-astra", "agent-sdk", 4),
      ("codex", "codex-auto-review", "agent-sdk", 3), ("agy", "gemini-4-neon", "a-project-with-quite-a-long-name-for-one-row", 3),
    ]
    var rows: [TokenUsageRow] = []
    for back in 0..<240 where back % 7 != 5 {
      let day = Calendar.current.date(byAdding: .day, value: -back, to: today) ?? today
      for (i, e) in models.enumerated() {
        let n = e.size * (3 + (back * (i + 3) * 7) % 11) * 1000
        rows.append(TokenUsageRow(
          day: day, agent: e.agent, model: e.model, project: e.project,
          tokens: TokenCounts(input: n * 12, cached: n * 900, cacheWrite: n * 20, output: n * 9)))
      }
    }
    m.tokenUsage.seed([], loaded: false)
    shot("first", .init(range: .month, grouping: .model), height: 640)
    m.tokenUsage.seed(rows, needZstd: 12)
    shot("month", .init(range: .month, grouping: .model))
    shot("week", .init(range: .week, grouping: .agent, pointer: today))
    shot("all", .init(range: .all, grouping: .project))
    m.tokenUsage.seed([])
    shot("none", .init(range: .month, grouping: .model), height: 640)
  }

  private static func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL") settings: \(what)")
    if !ok { Snapshots.record("settings: \(what)") }
  }

  /// Search must offer exactly the rows a page has, whatever the settings hide or reveal.
  private static func checkCatalog(_ m: AppModel) {
    let saved = m.config
    defer { m.config = saved }
    let grouped = SettingsTab.groups.flatMap { $0 }
    check(grouped.count == SettingsTab.allCases.count && Set(grouped) == Set(SettingsTab.allCases),
          "the sidebar lists every page once")
    // What earlier versions saved, and what other views set to open a page.
    let known = ["general", "appearance", "island", "agents", "subagents", "browser", "ramble", "status", "terminal"]
    check(known.allSatisfy { SettingsTab(rawValue: $0) != nil }, "every page saved by an earlier version still opens")
    var plain = saved
    plain.appearance = ThemePalette.walrus.id
    var other = plain
    other.appearance = ThemePalette.all.first { !$0.adjustableSurfaces }?.id ?? plain.appearance
    other.worktreeRoot = "/tmp/worktrees"
    other.terminalUsesGhosttyConfig = true
    other.status.enabled = false
    other.remoteDevicesEnabled = true
    other.agents.removeAll { UsageMerge.compactWindowAgents.contains($0.id) }
    for (name, config) in [("defaults", plain), ("the other branch of each condition", other)] {
      m.config = config
      var wrong: [String] = []
      for tab in SettingsTab.allCases {
        mounted = []
        let window = host(SettingsView(previewTab: tab), m, height: 1800)
        Snapshots.spin(0.15)
        window.contentView = nil
        window.close()
        let listed = Set(SettingID.allCases.filter { $0.tab == tab && $0.isShown(config) })
        for id in mounted.symmetricDifference(listed) { wrong.append("\(tab.rawValue).\(id.rawValue)") }
      }
      check(wrong.isEmpty, "search matches the pages with \(name)" + (wrong.isEmpty ? "" : ": \(wrong.sorted())"))
    }
  }

  private static func checkSearch(_ m: AppModel) {
    let cases: [(String, SettingID)] = [
      ("sound", .notifySound), ("font", .codeFont), ("cyber", .theme), ("ghostty", .terminalStyle),
      ("worktree", .worktreeLocation), ("claude", .agentList), ("vs code", .editor), ("localhost", .browserExternal),
      ("notch", .islandDisplay), ("dark mode", .theme), ("update", .updates), ("cost", .tokenUsage), ("STATUS", .status),
      ("trailing whitespace", .editorTrims), ("editor font", .editorFont), ("wrap", .editorWraps),
    ]
    for (query, id) in cases {
      let found = SettingID.search(query, in: m.config)
      check(found.contains(id), "“\(query)” finds \(id.rawValue)")
    }
    check(SettingID.search("zzz", in: m.config).isEmpty && SettingID.search("  ", in: m.config).isEmpty, "no false matches")
  }

  private static func checkDocs() {
    let entries = DocTopic.all.flatMap(\.entries)
    let ids = DocTopic.all.map(\.id) + entries.map(\.id)
    check(Set(ids).count == ids.count, "every docs title is unique")
    let unreadable = entries.filter { (try? AttributedString(markdown: $0.text)) == nil || $0.text.contains("\n") }
    check(unreadable.isEmpty, "docs text is one paragraph of valid Markdown")
    for query in ["worktree", "hand off", "shortcut", "quit", "pull request", "subagents"] {
      check(!DocTopic.search(query).isEmpty, "“\(query)” finds docs")
    }
    for (query, title) in [
      ("MCP", "What is an MCP server?"), ("paste json", "Add an MCP server"),
      ("skill", "What is a skill?"), ("skill zip", "Add a skill"),
      ("search messages", "Search messages across chats"), ("console requests", "See console errors and network requests"),
      ("element", "Pick an element or take a screenshot"), ("page size", "Change page size or open in your default browser"),
      ("recent actions", "See recent actions"), ("local servers", "Open the browser"),
    ] {
      check(DocTopic.search(query).first?.title == title, "“\(query)” finds “\(title)” first")
    }
    check(DocTopic.search("zzz").isEmpty && DocTopic.search(" ").isEmpty, "no false docs matches")
  }

  /// In a real titled window: the content fills it under the title bar, and opening a page by
  /// its saved name or from a search result lands there.
  private static func checkWindow(_ m: AppModel) {
    let window = host(SettingsView(previewTab: .appearance), m, height: SettingsView.size.height)
    defer {
      window.contentView = nil
      window.close()
    }
    Snapshots.spin(0.3)
    let scroll = window.contentView?.descendants(of: NSScrollView.self).max { $0.frame.height < $1.frame.height }
    check(window.titleVisibility == .hidden && window.styleMask.contains(.fullSizeContentView), "one frame, no title bar")
    if let scroll {
      let top = window.frame.height - scroll.convert(scroll.bounds, to: nil).maxY
      check(abs(top - Theme.topBarHeight) < 1, "the page starts under the 40 pt top bar (\(top))")
    } else {
      check(false, "the page scrolls")
    }

    let find = Snapshots.keyDown("f", code: 3, .command, in: window)
    check(find.map(window.performKeyEquivalent) == true, "⌘F stays in the Settings window")
    check(Snapshots.wait(upTo: 1, step: 0.05) { window.firstResponder is NSTextView }, "⌘F puts the cursor in the search field")

    let navigator = SettingsNavigator()
    let page = NSHostingView(rootView: AppearanceSettings().environment(navigator).environment(m))
    let small = Snapshots.hiddenWindow(page, size: CGSize(width: 620, height: 260))
    defer {
      small.contentView = nil
      small.close()
    }
    Snapshots.spin(0.3)
    func offset() -> CGFloat { page.firstDescendant(of: NSScrollView.self)?.contentView.bounds.origin.y ?? 0 }
    let before = offset()
    navigator.target = .theme
    let moved = Snapshots.wait(upTo: 3, step: 0.05) { offset() > before + 50 }
    check(moved && navigator.highlighted == .theme, "a result scrolls to its row and marks it")

    let docs = NSHostingView(rootView: DocsSettings().environment(navigator).environment(m))
    small.contentView = docs
    Snapshots.spin(0.3)
    navigator.doc = DocTopic.all.last?.entries.last
    let shown = Snapshots.wait(upTo: 3, step: 0.05) {
      (docs.firstDescendant(of: NSScrollView.self)?.contentView.bounds.origin.y ?? 0) > 200
    }
    check(shown, "a docs result opens its topic and scrolls to the entry")
  }

  private static func host<V: View>(_ view: V, _ m: AppModel, height: CGFloat) -> NSWindow {
    let window = Snapshots.hiddenWindow(
      NSHostingView(rootView: view.environment(m)), size: CGSize(width: SettingsView.size.width, height: height))
    window.styleMask = [.titled, .closable, .miniaturizable]
    return window
  }
}
