import SwiftUI
import WalrusCore

/// The sidebar's Threads tab: every project's open threads, newest first.
@MainActor
enum ThreadListSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-threads-\(UUID())")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let model = Snapshots.scratchModel(in: temporary)
    var sdk = Project(name: "agent-sdk", path: "/tmp/agent-sdk")
    sdk.color = "blue"
    var long = Project(
      name: "Internationalization and accessibility integration toolkit",
      path: "/tmp/internationalization-and-accessibility-toolkit")
    long.color = "green"
    let samples: [(String, String, ThreadStatus, Int, Project)] = [
      ("Review accessibility labels and keyboard navigation", "claude", .idle, 19, sdk),
      ("Prototype local session recovery", "codex", .idle, 120, long),
      ("Stream progress events from the adapter", "codex", .working, 2, long),
      ("Index project files", "agy", .starting, 1, sdk),
      ("Approve migration dry run", "claude", .needsInput, 8, long),
      ("Investigate connection timeout", "codex", .error, 1_300, sdk),
      ("Update the fixture player", "codex", .idle, 5, sdk),
    ]
    let threads = samples.enumerated().map { i, sample in
      var thread = ThreadInfo(projectID: sample.4.id, agent: sample.1, title: sample.0, cwd: sample.4.path)
      thread.updated = Date().addingTimeInterval(-60 * Double(sample.3))
      thread.branch = i.isMultiple(of: 2) ? "feat/sample-\(i)" : nil
      thread.archived = i == 6
      return thread
    }
    model.projects = [sdk, long]
    model.threads = threads
    model.selection = threads[0].id
    for (thread, sample) in zip(threads, samples) where !thread.archived && sample.2 != .idle {
      model.session(for: thread, cachedItems: []).status = sample.2
    }

    func check(_ name: String, _ ok: Bool) {
      print("\(ok ? "PASS" : "FAIL") threadlist \(name)")
      if !ok { Snapshots.record("threadlist \(name)") }
    }
    let renderer = Snapshots.Renderer(dir: r.dir, model: model)
    let size = CGSize(width: Theme.sidebarDefaultWidth, height: 560)
    renderer.shot("threadlist-project", size) { SidebarView() }
    model.toggleThreadList()
    check("⇧⌘K shows the list over an untouched workspace", model.showsThreadList && model.showingWorkspace)
    check("⌃Tab follows the list", model.navigationThreads.map(\.id) == [3, 2, 4, 0, 1, 5].map { threads[$0].id })
    renderer.shot("threadlist-sidebar", size) { SidebarView() }
    renderer.shot("threadlist-narrow", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 560)) { SidebarView() }
    renderer.shot("threadlist-filter", size) { SidebarView(initialFilter: "toolkit codex") }
    renderer.shot("threadlist-window", CGSize(width: 1280, height: 720), settle: 0.4) { RootView() }
    renderer.shot("threadlist-window-narrow", CGSize(width: 900, height: 560), settle: 0.4) { RootView() }
    model.selection = threads[1].id
    check("picking a thread opens its project and keeps the list", model.activeProjectID == long.id && model.showsThreadList)
    renderer.shot("threadlist-window-long-project", CGSize(width: 1280, height: 560), settle: 0.4) { RootView() }
    model.toggleThreadList()
    check("⇧⌘K goes back to the project", !model.showsThreadList)
    model.showFiles()
    check("Files is a tool of Code", model.showingCode && model.filesShown && !model.threadsTabSelected)
    model.toggleThreadList()
    check("⇧⌘K from Files opens Threads", model.threadsTabSelected && !model.filesShown)
    model.showFiles()
    model.sidebarVisible = false
    model.newMarkdown()  // Code view in a window with no room for the column
    model.showFiles()
    model.peek = nil
    model.windowWidth = 900
    check("The column put away keeps its tool", model.sideTool == .files && !model.threadsTabSelected && !model.columnShown)
    model.toggleThreadList()
    check("⇧⌘K reveals Threads over the strip even when already selected", model.threadsTabSelected && model.peek == .column)
    model.store.flush()
  }
}
