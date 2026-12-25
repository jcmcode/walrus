import AppKit
import SwiftUI
import WalrusCore

/// Window chrome snapshots: the full window (top bar, sidebar, workspace, inspector,
/// activity rail, status bar) at a few widths, plus the bars on their own.
@MainActor
enum ChromeSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    FullScreenExitChecks.run()
    let p1 = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let p2 = Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk")
    let t1 = ThreadInfo(
      projectID: p1.id, agent: "claude",
      title: "Redesign the window chrome: unified top bar, git activity rail and status bar",
      cwd: p1.path, branch: "ui/chrome-redesign")
    var t2 = ThreadInfo(
      projectID: p1.id, agent: "codex", title: "Fix ACP reconnect race on wake",
      cwd: p1.path + ".worktrees/fix-acp", branch: "fix/acp-wake", isWorktree: true)
    t2.updated = Date().addingTimeInterval(-420)
    var t3 = ThreadInfo(
      projectID: p2.id, agent: "agy", title: "Add streaming diff benchmarks", cwd: p2.path, branch: "main")
    t3.updated = Date().addingTimeInterval(-3600)

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-chrome-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = Snapshots.scratchModel(in: tmp)
    m.projects = [p1, p2]
    m.threads = [t1, t2, t3]
    m.selection = t1.id
    let s1 = m.session(for: t1, cachedItems: Array(DemoData.items.prefix(5)))
    s1.status = .working
    s1.models = [SessionChoice(id: "opus", name: "Opus 4.5")]
    s1.currentModel = "opus"
    s1.contextUsed = 64_000
    s1.contextSize = 200_000
    m.session(for: t2).status = .needsInput

    var st = GitStatus()
    st.branch = "ui/chrome-redesign"
    st.upstream = "origin/ui/chrome-redesign"
    st.ahead = 2
    st.behind = 1
    st.files = [
      GitFileChange(path: "Sources/Walrus/Views/RootView.swift", area: .staged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Theme/Theme.swift", area: .unstaged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Views/SidebarView.swift", area: .unstaged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Views/Chrome/TopBar.swift", area: .untracked, status: "?"),
      GitFileChange(path: "Sources/Walrus/Views/Chrome/StatusBar.swift", area: .untracked, status: "?"),
    ]
    let git = ChromeGitMonitor()
    git.preview(
      cwd: t1.cwd, summary: GitSyncSummary(st),
      pr: PullRequest(number: 142, title: "Chrome redesign", state: "OPEN", url: "https://example.com", ci: .pending))

    let pr = Snapshots.Renderer(dir: r.dir, model: m)

    pr.shot("chrome-window", CGSize(width: 1280, height: 780), settle: 0.4) {
      window(git)
    }
    pr.shot("chrome-tools", CGSize(width: 310, height: 400), settle: 0.3) {
      ToolsList {}.background(Theme.panel)
    }
    // Subagents of both kinds beside the chat, one of them waiting on the user.
    var child = ThreadInfo(
      projectID: p1.id, agent: "codex", title: "Check the rail at narrow widths", cwd: p1.path, branch: "main")
    child.parentThreadID = t1.id
    child.subagentDepth = 1
    var nested = ThreadInfo(
      projectID: p1.id, agent: "cursor", title: "Measure label widths", cwd: p1.path, branch: "main")
    nested.parentThreadID = child.id
    nested.subagentDepth = 2
    m.threads += [child, nested]
    m.session(for: child, cachedItems: []).status = .needsInput
    m.session(for: nested, cachedItems: []).status = .working
    let before = s1.items
    s1.items = SubagentSnapshots.demoItems()
    pr.shot("chrome-window-subagents", CGSize(width: 1440, height: 820), settle: 0.8) {
      window(git)
    }
    s1.items = before
    m.threads.removeAll { $0.id == child.id || $0.id == nested.id }
    if Theme.isGlass {
      pr.shot("chrome-window-reduced-transparency", CGSize(width: 1280, height: 780), settle: 0.4, preview: .reducedTransparency) {
        window(git)
      }
    }

    m.openChanges()
    pr.shot("chrome-window-inspector", CGSize(width: 1440, height: 820), settle: 0.6) {
      window(git)
    }
    m.showDiff = false

    // Narrow: the search field collapses to an icon and the title truncates, never the badge.
    pr.shot("chrome-window-narrow", CGSize(width: 900, height: 560), settle: 0.4) {
      window(git)
    }

    pr.shot("chrome-topbar", CGSize(width: 1280, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: true, sidebarWidth: Theme.sidebarDefaultWidth)
    }
    pr.shot("chrome-topbar-medium", CGSize(width: 1020, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: true, sidebarWidth: Theme.sidebarDefaultWidth)
    }
    // Full screen, with no traffic lights: the view switch centres over the sidebar.
    pr.shot("chrome-topbar-fullscreen", CGSize(width: 1280, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: true, sidebarWidth: Theme.sidebarDefaultWidth, fullScreen: true)
    }
    pr.shot("chrome-topbar-wide-sidebar", CGSize(width: 1280, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: true, sidebarWidth: Theme.sidebarWidthRange.upperBound)
    }
    // The narrowest sidebar: the view switch above it drops to its symbols.
    pr.shot("chrome-topbar-narrow-sidebar", CGSize(width: 1020, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: true, sidebarWidth: Theme.sidebarWidthRange.lowerBound)
    }
    pr.shot("chrome-topbar-nosidebar", CGSize(width: 1020, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: false, sidebarWidth: Theme.sidebarDefaultWidth)
    }
    pr.shot("chrome-statusbar", CGSize(width: 1280, height: Theme.statusBarHeight)) {
      StatusBar(git: git)
    }
    m.sessionHostUpdatePending = true
    pr.shot("chrome-statusbar-host-update", CGSize(width: 900, height: Theme.statusBarHeight)) {
      StatusBar(git: git)
    }
    m.sessionHostUpdatePending = false
    git.message = ChromeGitMonitor.Message(text: "Pushed", isError: false)
    pr.shot("chrome-statusbar-message", CGSize(width: 1280, height: Theme.statusBarHeight)) {
      StatusBar(git: git)
    }
    git.message = nil

    m.windowWidth = 0  // not the narrow window just drawn, where the column would only peek
    m.newMarkdown()
    precondition(m.showingCode && m.filesShown && !m.showsFiles)
    m.toggleFiles()
    m.hideMarkdownPanel()
    m.showCode()
    precondition(m.showingCode && !m.filesShown)
    m.hideMarkdownPanel()
    m.showFiles()
    m.showCode()
    precondition(m.showingCode && m.filesShown && !m.showsFiles)
    m.hideMarkdownPanel()
    precondition(!m.showingCode && m.showsFiles)
    print("PASS Files moves to the right in Code and back to the left in Agents")

    // The project switcher is hidden. The project name must still appear above the chat.
    let checkout = tmp.appendingPathComponent("walrus")
    for file in ["Sources/Chrome.swift", "Sources/Sidebar.swift", "Tests/Files.swift", "README.md"] {
      let url = checkout.appendingPathComponent(file)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? Data().write(to: url)
    }
    m.threads[0].cwd = checkout.path
    git.preview(cwd: checkout.path, summary: GitSyncSummary(st), pr: nil)
    // A two-digit badge has to fit even inside the inset glass card.
    for i in 1...9 {
      let chat = ThreadInfo(projectID: p2.id, agent: "codex", title: "Review \(i)", cwd: p2.path)
      m.threads.append(chat)
      m.session(for: chat, cachedItems: []).status = .needsInput
    }
    let suite = "walrus-files-\(UUID())"
    if let defaults = UserDefaults(suiteName: suite) {
      defaults.set(Theme.sidebarWidthRange.lowerBound, forKey: "sidebarWidth")
      pr.shot("chrome-files-minimum", CGSize(width: 1280, height: 640), settle: 0.5) {
        window(git).defaultAppStorage(defaults)
      }
      defaults.removePersistentDomain(forName: suite)
    }

    // Empty state (no selection).
    let empty = Snapshots.scratchModel(in: tmp, prefix: "e/")
    empty.toggleFiles()
    precondition(!empty.showsFiles)
    empty.projects = [p1, p2]
    Snapshots.Renderer(dir: r.dir, model: empty).shot(
      "chrome-window-empty", CGSize(width: 1100, height: 640), settle: 0.3
    ) {
      window(ChromeGitMonitor())
    }
  }

  /// The offscreen window has no desktop to sample through the clear parts of the view.
  private static func window(_ git: ChromeGitMonitor) -> some View {
    RootView(git: git)
      .background {
        if Theme.isGlass {
          ThemePreviewDesktop(diffuse: Theme.palette.material != .transparent)
            .ignoresSafeArea()
        }
      }
  }
}
