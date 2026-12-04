import AppKit
import SwiftUI
import WalrusCore

/// Window chrome snapshots: the full window (top bar, sidebar, workspace, inspector,
/// activity rail, status bar) at a few widths, plus the bars on their own.
@MainActor
enum ChromeSnapshots {
  static func render(_ r: Snapshots.Renderer) {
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
    let m = AppModel(
      store: Store(
        stateURL: tmp.appendingPathComponent("state.json"), threadsDir: tmp.appendingPathComponent("threads")))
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
    if Theme.isGlass {
      pr.shot("chrome-window-reduced-transparency", CGSize(width: 1280, height: 780), settle: 0.4, preview: .reducedTransparency) {
        window(git)
      }
    }

    m.openInspector(.diff)
    pr.shot("chrome-window-inspector", CGSize(width: 1440, height: 820), settle: 0.6) {
      window(git)
    }
    m.showDiff = false

    // Narrow: the search field collapses to an icon and the title truncates, never the badge.
    pr.shot("chrome-window-narrow", CGSize(width: 900, height: 560), settle: 0.4) {
      window(git)
    }

    pr.shot("chrome-topbar", CGSize(width: 1280, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: .constant(true), sidebarWidth: Theme.sidebarDefaultWidth)
    }
    pr.shot("chrome-topbar-medium", CGSize(width: 1020, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: .constant(true), sidebarWidth: Theme.sidebarDefaultWidth)
    }
    pr.shot("chrome-topbar-nosidebar", CGSize(width: 1020, height: Theme.topBarHeight)) {
      TopBar(git: git, sidebarVisible: .constant(false), sidebarWidth: Theme.sidebarDefaultWidth)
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

    // Empty state (no selection).
    let empty = AppModel(
      store: Store(
        stateURL: tmp.appendingPathComponent("e/state.json"), threadsDir: tmp.appendingPathComponent("e/threads")))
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
