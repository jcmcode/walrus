import SwiftUI
import WalrusCore

@MainActor
enum SessionKanbanSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-kanban-\(UUID())")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let model = Snapshots.scratchModel(in: temporary)
    var project = Project(name: "agent-sdk", path: "/tmp/agent-sdk")
    project.color = "blue"
    var long = Project(
      name: "Internationalization and accessibility integration toolkit",
      path: "/tmp/internationalization-and-accessibility-toolkit")
    long.color = "green"
    let samples: [(String, String, ThreadStatus, Int)] = [
      ("Review accessibility labels and keyboard navigation", "claude", .idle, 19),
      ("Prototype local session recovery", "codex", .idle, 120),
      ("Stream progress events from the adapter", "codex", .working, 2),
      ("Index project files", "agy", .starting, 1),
      ("Approve migration dry run", "claude", .needsInput, 8),
      ("Investigate connection timeout", "codex", .error, 12),
      ("Update the fixture player", "codex", .idle, 1_200),
      ("Audit workspace restoration", "claude", .working, 4),
    ]
    let threads = samples.enumerated().map { i, sample in
      var thread = ThreadInfo(projectID: project.id, agent: sample.1, title: sample.0, cwd: project.path)
      thread.updated = Date().addingTimeInterval(-60 * Double(sample.3))
      thread.archived = i == 6
      return thread
    }
    let longThreads = (1...12).map {
      ThreadInfo(projectID: long.id, agent: "codex", title: "Review locale \($0)", cwd: long.path)
    }
    model.projects = [project, long]
    model.threads = threads + longThreads
    model.selection = threads[0].id
    for (thread, sample) in zip(threads, samples) where !thread.archived && sample.2 != .idle {
      model.session(for: thread, cachedItems: []).status = sample.2
    }
    model.moveKanbanThread(threads[7].id, in: project, from: .working, to: .done, before: threads[6].id)
    model.openSessions(.project(project.id))
    project = model.projects[0]
    let renderer = Snapshots.Renderer(dir: r.dir, model: model)
    renderer.shot("session-kanban-board", CGSize(width: 1000, height: 525)) {
      SessionsView(scope: .project(project.id), styleOverride: .board)
    }
    renderer.shot("session-kanban-window", CGSize(width: 1280, height: 650)) {
      RootView()
    }
    model.openSessions()
    for (thread, line) in [(2, "swift test --filter AdapterTests"), (3, "Reading Sources/Index")] {
      model.session(for: threads[thread]).items = [
        ChatItem(kind: .user, text: "Go on"),
        ChatItem(id: "x\(thread)", kind: .tool, tool: ToolInfo(id: "x\(thread)", title: line, kind: "execute", status: "in_progress")),
      ]
    }
    model.session(for: threads[4]).permission = PermissionPrompt(
      id: "p", tool: ToolInfo(id: "p", title: "Run", kind: "execute", status: "pending",
        rawInput: #"{"command":"make migrate DRY_RUN=1"}"#), options: [])
    renderer.shot("sessions-all-window", CGSize(width: 1440, height: 820), settle: 0.4) { RootView() }
    renderer.shot("sessions-all-list", CGSize(width: 1100, height: 700), settle: 0.4) {
      SessionsView(scope: .all, styleOverride: .list)
    }
    renderer.shot("sessions-all-narrow", CGSize(width: 640, height: 500)) {
      SessionsView(scope: .all, styleOverride: .board)
    }
    model.sessionScope = nil
    renderer.shot("sessions-project-sidebar", CGSize(width: Theme.sidebarDefaultWidth, height: 500)) { SidebarView() }
    renderer.shot("session-kanban-sidebar", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 450)) {
      SidebarView(allProjectsOverride: true)
    }
    model.openSessions(.project(long.id))
    model.setCollapsed(project, true)
    model.setCollapsed(long, true)
    renderer.shot("session-kanban-sidebar-long", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 300)) {
      SidebarView(allProjectsOverride: true)
    }
    model.store.flush()
  }
}
