import SwiftUI
import WalrusCore

/// Subagent strip, cards and drill-down with demo data.
@MainActor
enum SubagentSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Audit the parser",
      cwd: "/Users/dev/walrus", branch: "main")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    session.items = demoItems()
    session.status = .working

    r.shot("subagents-chat", CGSize(width: 860, height: 760)) {
      VStack(spacing: 0) {
        TranscriptView(session: session, overrideItems: session.items)
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }

    r.shot("subagents-tree", CGSize(width: 288, height: 420)) {
      SubagentTree(session: session) {}.background(Theme.sidebar)
    }

    for (name, id) in [("running", "sa-1"), ("done", "sa-2")] {
      r.shot("subagents-detail-\(name)", CGSize(width: 760, height: 640)) {
        SubagentDetailView(session: session, fixedID: id)
      }
    }
    checkNestedCard(r)
    checkDelivery()
  }

  /// Notices after a delivery must see all the new children and the latest thread
  /// metadata, including edits made after a child first appeared in the same batch.
  private static func checkDelivery() {
    let model = Snapshots.scratchModel("delivery")
    let project = Project(name: "Studio", path: "/tmp/studio")
    let root = ThreadInfo(projectID: project.id, agent: "claude", title: "Root", cwd: project.path)
    let other = ThreadInfo(projectID: project.id, agent: "claude", title: "Late", cwd: project.path)
    var child = ThreadInfo(projectID: project.id, agent: "codex", title: "Child", cwd: project.path)
    child.parentThreadID = root.id
    child.subagentDepth = 1
    var leaf = ThreadInfo(projectID: project.id, agent: "claude", title: "Leaf", cwd: project.path)
    leaf.parentThreadID = child.id
    leaf.subagentDepth = 2
    model.projects = [project]
    model.threads = [root]
    model.withSessionChanges {
      model.sessionForDelivery(root)?.updateThread { $0.title = "Renamed" }
      model.sessionForDelivery(child)?.updateThread { $0.title = "Review" }
      _ = model.sessionForDelivery(leaf)
      _ = model.sessionForDelivery(other)
      Snapshots.check(model.threads == [root], "delivery: no partial sidebar during a batch")
    }
    let ids = [root.id, child.id, leaf.id]
    Snapshots.check(model.threads.map(\.id) == ids && model.threads.map(\.title) == ["Renamed", "Review", "Leaf"]
      && model.childThreads(of: root.id).first?.title == "Review" && model.childThreads(of: child.id) == [leaf]
      && model.existingSession(other.id) == nil, "delivery: updated threads and children published together")
    model.store.flush()
    let saved = model.store.load().threads
    Snapshots.check(saved.map(\.id) == ids && saved.map(\.title) == model.threads.map(\.title),
      "delivery: index saved with each change exactly once")
  }

  /// A Walrus subagent's own Task card, clicked in that subagent's sheet, opens from its transcript.
  private static func checkNestedCard(_ r: Snapshots.Renderer) {
    let model = Snapshots.scratchModel("nested-subagent")
    let project = Project(name: "sample", path: "/Users/dev/sample")
    let root = ThreadInfo(projectID: project.id, agent: "claude", title: "Root", cwd: project.path)
    var child = ThreadInfo(projectID: project.id, agent: "claude", title: "Child", cwd: project.path)
    child.parentThreadID = root.id
    child.subagentDepth = 1
    model.projects = [project]
    model.threads = [root, child]
    let rootSession = model.session(for: root, cachedItems: [])
    let tool = demoItems().first { $0.tool?.id == "sa-2" }!
    _ = model.session(for: child, cachedItems: [tool])

    let nav = SubagentNavigator.shared
    defer { nav.close() }
    nav.open(.session(threadID: child.id), owner: root.id)
    let size = CGSize(width: 760, height: 560)
    let (window, _) = Snapshots.mount(SubagentDetailView(session: rootSession), model, size: size)
    defer { window.close() }
    Snapshots.spin(0.5)
    let hand = CodeMapWindowChecks.Hand(window, size: size)
    for y in stride(from: 90.0, to: 440, by: 20) where nav.path.count == 1 {
      hand.click(CGPoint(x: size.width / 2, y: y))
    }
    Snapshots.check(
      nav.path.last == .native(toolID: "sa-2", ownerThreadID: child.id),
      "subagents: a card in a subagent's sheet opens from that subagent")
    Snapshots.spin(0.3)
    _ = try? window.contentView?.writePNG(to: r.dir.appendingPathComponent("subagents-nested-detail.png"))
    nav.show(.native(toolID: "gone", ownerThreadID: child.id))
    Snapshots.spin(0.3)
    _ = try? window.contentView?.writePNG(to: r.dir.appendingPathComponent("subagents-missing.png"))
  }

  static func demoItems() -> [ChatItem] {
    let now = Date()
    let child1: [ChatItem] = [
      ChatItem(
        id: "c1", kind: .tool,
        tool: ToolInfo(
          id: "ct1", title: "grep -rn \"parseArgs\" Sources", kind: "search", status: "completed",
          content: [.text("Sources/cli/main.swift:12: let opts = parseArgs(CommandLine.arguments)")])),
      ChatItem(
        id: "c2", kind: .tool,
        tool: ToolInfo(
          id: "ct2", title: "Read Sources/cli/Options.swift", kind: "read", status: "completed",
          content: [.text("struct Options {\n  var path: String\n  var force = false\n}")],
          locations: ["/Users/dev/walrus/Sources/cli/Options.swift"])),
      ChatItem(
        id: "c3", kind: .tool,
        tool: ToolInfo(id: "ct3", title: "swift test --filter ParserTests", kind: "execute", status: "in_progress")),
    ]
    let running = SubagentInfo(
      name: "Find every parseArgs call site", agentType: "Explore",
      prompt: "Search the repository for every call to parseArgs and every place that reads CommandLine.arguments directly. Report file:line for each, and note which ones would break if unknown flags started throwing.",
      status: .running, startedAt: now.addingTimeInterval(-47), model: "claude-opus-5-5",
      children: child1)
    let done = SubagentInfo(
      name: "Review error messages", agentType: "general-purpose",
      prompt: "Review the user-facing error messages in Sources/cli for consistency.",
      status: .done, startedAt: now.addingTimeInterval(-95), endedAt: now.addingTimeInterval(-61),
      model: "claude-opus-5-5",
      result: """
        Found **3** inconsistencies:

        - `ParseError.missingValue` says "expected value" but the others say "requires a value"
        - `--force` help text is missing a trailing period
        - Unknown subcommands print usage to stdout instead of stderr
        """,
      reportedToolCount: 4, reportedDurationMs: 34_000,
      children: [
        ChatItem(
          id: "d1", kind: .tool,
          tool: ToolInfo(id: "dt1", title: "Read Sources/cli/Errors.swift", kind: "read", status: "completed")),
        ChatItem(
          id: "d2", kind: .tool,
          tool: ToolInfo(id: "dt2", title: "grep \"usage\" Sources/cli", kind: "search", status: "completed")),
        ChatItem(id: "d3", kind: .assistant, text: "The usage path writes to stdout; checking the tests next."),
        ChatItem(
          id: "d4", kind: .tool,
          tool: ToolInfo(id: "dt4", title: "Read Tests/cli/ErrorTests.swift", kind: "read", status: "completed")),
      ])
    let stopped = SubagentInfo(
      name: "Benchmark the parser", agentType: "general-purpose", status: .stopped,
      startedAt: now.addingTimeInterval(-130), endedAt: now.addingTimeInterval(-112))

    return [
      ChatItem(id: "u1", kind: .user, text: "Audit the CLI parser before we make unknown flags an error."),
      ChatItem(id: "a1", kind: .assistant, text: "I'll fan this out to a few subagents in parallel."),
      ChatItem(id: "t1", kind: .tool, tool: ToolInfo(id: "sa-1", title: running.name, kind: "think", status: "in_progress", subagent: running)),
      ChatItem(id: "t2", kind: .tool, tool: ToolInfo(id: "sa-2", title: done.name, kind: "think", status: "completed", subagent: done)),
      ChatItem(id: "t3", kind: .tool, tool: ToolInfo(id: "sa-3", title: stopped.name, kind: "think", status: "completed", subagent: stopped)),
    ]
  }
}
