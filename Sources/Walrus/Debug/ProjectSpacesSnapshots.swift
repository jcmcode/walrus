import SwiftUI
import WalrusBrowser
import WalrusCore

/// Project spaces: two projects with their own workspaces, the sidebar switcher (closed and
/// with its list open), the grouped "all projects" sidebar, the status bar accent and an
/// empty project.
@MainActor
enum ProjectSpacesSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    var walrus = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    walrus.color = "blue"
    var sdk = Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk")
    sdk.color = "green"
    var docs = Project(name: "docs-site", path: "/Users/dev/Projects/docs-site")
    docs.color = "pink"

    let w1 = ThreadInfo(
      projectID: walrus.id, agent: "claude", title: "Project spaces: per-project workspaces",
      cwd: walrus.path, branch: "feat/project-spaces")
    var w2 = ThreadInfo(
      projectID: walrus.id, agent: "codex", title: "Migration tests for state.json",
      cwd: walrus.path + ".worktrees/migration", branch: "test/migration", isWorktree: true)
    w2.updated = Date().addingTimeInterval(-300)
    var w3 = ThreadInfo(projectID: walrus.id, agent: "agy", title: "Sidebar polish", cwd: walrus.path)
    w3.updated = Date().addingTimeInterval(-5400)
    var s1 = ThreadInfo(
      projectID: sdk.id, agent: "claude", title: "Streaming tool-call deltas", cwd: sdk.path, branch: "main")
    s1.updated = Date().addingTimeInterval(-120)
    var s2 = ThreadInfo(projectID: sdk.id, agent: "codex", title: "Release notes 0.9", cwd: sdk.path)
    s2.updated = Date().addingTimeInterval(-900)

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-spaces-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = Snapshots.scratchModel(in: tmp)
    walrus.saveThreadGroup(id: nil, name: "Project spaces", selected: [w1.id, w2.id], threads: [w1, w2, w3])
    m.projects = [walrus, sdk, docs]
    m.threads = [w1, w2, w3, s1, s2]

    // agent-sdk: one pane, its agent waiting on a permission; one finished in the background.
    m.selection = s1.id
    m.session(for: s1).status = .needsInput
    m.session(for: s2).status = .working
    // walrus: two panes side by side.
    m.selection = w1.id
    m.placeThread(w2.id, beside: w1.id, edge: .trailing)
    m.activatePane(w1.id)
    // Refused: another project's thread can't join walrus's workspace.
    let refused = !m.placeThread(s2.id, beside: w1.id, edge: .bottom)
    print("snapshot spaces: cross-project drop refused = \(refused)")
    let ws1 = m.session(for: w1)
    ws1.status = .working
    ws1.items = Array(DemoData.items.prefix(6))
    m.session(for: w2).items = Array(DemoData.items.suffix(4))
    m.postNotification(
      AppNotification(kind: .finished, title: s2.title, body: "Codex finished", threadID: s2.id, agent: "codex"))
    m.refreshActivity()

    let git = ChromeGitMonitor()
    let pr = Snapshots.Renderer(dir: r.dir, model: m)

    pr.shot("spaces-window", CGSize(width: 1280, height: 780), settle: 0.5) {
      RootView(git: git)
    }

    pr.shot("spaces-sidebar", CGSize(width: 270, height: 560)) {
      SidebarView(allProjectsOverride: false)
    }
    pr.shot("spaces-sidebar-all", CGSize(width: 270, height: 560)) {
      SidebarView(allProjectsOverride: true)
    }
    // Exercise the saved collapsed state without changing the real sidebar preference.
    let suite = "walrus-rail-snapshot-\(UUID())"
    if let defaults = UserDefaults(suiteName: suite) {
      defaults.set(false, forKey: "sidebarVisible")
      pr.shot("spaces-session-rail", CGSize(width: 1080, height: 640), settle: 0.5) {
        RootView(git: git).defaultAppStorage(defaults)
      }
      // The second logo is a grouped Codex thread in a worktree.
      pr.shot("spaces-session-rail-hover", CGSize(width: 1080, height: 640), hoverAt: CGPoint(x: 24, y: 100)) {
        RootView(git: git).defaultAppStorage(defaults)
      }
      defaults.removePersistentDomain(forName: suite)
    }
    if let group = walrus.threadGroups?.first {
      pr.shot("spaces-edit-group", CGSize(width: 400, height: 245)) {
        ThreadGroupEditor(request: ThreadGroupEditRequest(projectID: walrus.id, action: .edit(group)))
      }
      pr.shot("spaces-add-threads", CGSize(width: 400, height: 155)) {
        ThreadGroupEditor(request: ThreadGroupEditRequest(projectID: walrus.id, action: .addThreads(group)))
      }
      var configured = walrus
      configured.worktreeSetup = WorktreeSetup(copy: [".env*", "config/local.json", "../shared/.env"], command: "npm install")
      pr.shot("spaces-worktree-setup", CGSize(width: 440, height: 480)) {
        WorktreeSetupSheet(project: configured)
      }
      m.editSidebar(in: walrus.id) { $0.setThreadGroupCollapsed(group.id, true) }
      pr.shot("spaces-sidebar-narrow", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 720)) {
        SidebarView(allProjectsOverride: true)
      }
      m.editSidebar(in: walrus.id) { $0.setThreadGroupCollapsed(group.id, false) }
    }

    // The popover can't be captured offscreen: render the list where it would hang.
    pr.shot("spaces-switcher-open", CGSize(width: 330, height: 360)) {
      ZStack(alignment: .topLeading) {
        VStack(spacing: 0) {
          ProjectSwitcher().frame(width: 270)
          Spacer()
        }
        ProjectSwitcherList()
          .clipShape(RoundedRectangle(cornerRadius: Theme.corner(8)))
          .overlay(RoundedRectangle(cornerRadius: Theme.corner(8)).stroke(Theme.borderStrong, lineWidth: 1))
          .shadow(color: Theme.shadow(0.5), radius: 14, y: 6)
          .offset(x: 14, y: 56)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Theme.sidebar)
    }

    // Pins lift a grouped thread into the block at the top; a filter also finds archived threads.
    var old = ThreadInfo(projectID: walrus.id, agent: "codex", title: "Sidebar drag experiments", cwd: walrus.path)
    old.archived = true
    m.threads.append(old)
    m.setPinned(w3, true)
    m.setPinned(w2, true)
    pr.shot("spaces-sidebar-pinned", CGSize(width: 270, height: 560)) {
      SidebarView(allProjectsOverride: false)
    }
    pr.shot("spaces-sidebar-filter-archived", CGSize(width: 270, height: 560)) {
      SidebarView(allProjectsOverride: false, initialFilter: "sidebar")
    }
    // Each project keeps its own archive at the foot of its list, opened here on two of them.
    var oldSDK = ThreadInfo(projectID: sdk.id, agent: "claude", title: "Retry flaky stream test", cwd: sdk.path)
    oldSDK.archived = true
    oldSDK.model = "sonnet"
    oldSDK.branch = "fix/stream-retry"
    oldSDK.updated = Date().addingTimeInterval(-3 * 86_400)
    m.threads.append(oldSDK)
    pr.shot("spaces-sidebar-project-archives", CGSize(width: 290, height: 720)) {
      SidebarView(allProjectsOverride: true, openArchives: [walrus.id, sdk.id])
    }
    // Every trailing glyph at once at the narrowest width: the row keeps one line of time and its height.
    var crowded = ThreadInfo(
      projectID: walrus.id, agent: "claude", title: "Check the coupon field in the browser", cwd: walrus.path)
    crowded.updated = Date().addingTimeInterval(-900)
    m.threads.append(crowded)
    m.setPinned(crowded, true)
    let finished = AppNotification(
      kind: .finished, title: crowded.title, body: "Claude finished", threadID: crowded.id, agent: "claude")
    m.postNotification(finished)
    m.setMuted(true, thread: crowded.id)
    let autoOpen = m.config.browserAutoOpen
    m.config.browserAutoOpen = false  // the glyph only needs a page, not a docked pane
    m.browsers.open(BrowserPage(thread: crowded))
    pr.shot("spaces-sidebar-crowded-row", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 560)) {
      SidebarView(allProjectsOverride: false)
    }
    m.browsers.retire(thread: crowded.id)
    m.config.browserAutoOpen = autoOpen
    m.setMuted(false, thread: crowded.id)
    m.markNotificationRead(finished.id)
    m.threads.removeAll { $0.id == crowded.id }
    m.editSidebar(in: walrus.id) { $0.unpin([crowded.id]) }
    m.setPinned(w3, false)
    m.setPinned(w2, false)
    m.threads.removeAll { $0.id == old.id }

    pr.shot("spaces-statusbar", CGSize(width: 1280, height: Theme.statusBarHeight)) {
      StatusBar(git: git)
    }

    // Switching restores agent-sdk's own layout; walrus keeps running in the background.
    m.switchProject(sdk.id)
    m.refreshActivity()
    pr.shot("spaces-window-switched", CGSize(width: 1280, height: 780), settle: 0.5) {
      RootView(git: git)
    }

    // An empty project offers New Thread for that project.
    m.switchProject(docs.id)
    m.refreshActivity()
    pr.shot("spaces-empty-project", CGSize(width: 1100, height: 640), settle: 0.4) {
      RootView(git: git)
    }
  }
}
