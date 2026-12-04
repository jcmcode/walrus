import SwiftUI
import WalrusCore

@MainActor
enum SessionKanbanSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-kanban-\(UUID())")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let store = Store(
      stateURL: temporary.appendingPathComponent("state.json"), threadsDir: temporary.appendingPathComponent("threads"))
    let model = AppModel(store: store)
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
    model.openKanban(project)
    project = model.projects[0]
    let renderer = Snapshots.Renderer(dir: r.dir, model: model)
    renderer.shot("session-kanban-board", CGSize(width: 1000, height: 525)) {
      SessionKanbanView(project: project)
    }
    renderer.shot("session-kanban-window", CGSize(width: 1280, height: 650)) {
      RootView()
    }
    renderer.shot("session-kanban-sidebar", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 450)) {
      SidebarView(allProjectsOverride: true)
    }
    model.openKanban(long)
    model.setCollapsed(project, true)
    model.setCollapsed(long, true)
    renderer.shot("session-kanban-sidebar-long", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 300)) {
      SidebarView(allProjectsOverride: true)
    }
    store.flush()
  }
}
