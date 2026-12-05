import Foundation
import Observation
import WalrusCore

/// `ThreadSession.summary` is kept incrementally on every mutation path (streaming flush,
/// append, `items` reset, hosted rows). It must always equal a from-scratch computation,
/// and stay put while streaming tokens don't change anything it shows.
func transcriptSummaryTests(_ t: T) {
  MainActor.assumeIsolated {
    @MainActor func drain(until done: () -> Bool) {
      let deadline = Date().addingTimeInterval(2)
      while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }
    @MainActor func session(_ cached: [ChatItem] = []) -> ThreadSession {
      ThreadSession(
        thread: ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp"), spec: AgentSpec.defaults[0],
        cachedItems: cached)
    }
    @MainActor func matches(_ s: ThreadSession, _ label: String) {
      t.expect(s.summary == TranscriptSummary(items: s.items), "\(label): \(s.summary) vs scratch")
    }
    func chunk(_ text: String) -> JSON {
      ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
    }
    func tool(_ id: String, _ title: String, update: Bool = false) -> JSON {
      [
        "sessionUpdate": .string(update ? "tool_call_update" : "tool_call"), "toolCallId": .string(id),
        "title": .string(title), "status": "in_progress",
      ]
    }

    // Pure helpers.
    t.eq(TranscriptSummary.firstLine("  \n\n  # Title  \nbody", limit: 240), "# Title")
    t.eq(TranscriptSummary.firstLine(" \n\t\n", limit: 240), nil)
    t.eq(TranscriptSummary.firstLine(String(repeating: "x", count: 300), limit: 240)?.count, 240)
    t.eq(TranscriptSummary().islandDetail(phase: .failed), "Session error")
    t.eq(TranscriptSummary().islandDetail(phase: .starting), "Starting session…")

    // Cached transcript.
    let s = session([
      ChatItem(kind: .user, text: "first"),
      ChatItem(kind: .assistant, text: "done"),
      ChatItem(kind: .user, text: "second\nmore"),
    ])
    matches(s, "cached")
    t.eq(s.summary.userTurnCount, 2)
    t.eq(s.summary.toolCount, 0)
    t.eq(s.summary.lastUserPrompt, "second\nmore")
    t.eq(s.summary.replyLine, nil)

    // Streaming chunks: the reply line follows the first non-blank line.
    s.handleUpdate("", chunk("  \nHello"))
    s.handleUpdate("", chunk(" world\nsecond"))
    drain { s.items.last?.text.hasSuffix("second") == true }
    matches(s, "streamed")
    t.eq(s.summary.replyLine, "Hello world")
    t.eq(s.summary.islandDetail(phase: .working), "Hello world")

    // Tokens past the first line change `items` but nothing the summary shows.
    var itemChanges = 0, summaryChanges = 0
    @MainActor func observe(_ read: @escaping () -> Void, _ bump: @escaping () -> Void) {
      withObservationTracking(read) { MainActor.assumeIsolated { bump(); observe(read, bump) } }
    }
    observe({ _ = s.items }, { itemChanges += 1 })
    observe({ _ = s.summary }, { summaryChanges += 1 })
    for _ in 0..<5 { s.handleUpdate("", chunk(" line")) }
    drain { s.items.last?.text.hasSuffix("line line line line line") == true }
    t.expect(itemChanges > 0, "items fired while streaming")
    t.eq(summaryChanges, 0)
    matches(s, "settled")

    // Appended and edited tools.
    s.handleUpdate("", tool("a", "Read a"))
    s.handleUpdate("", tool("b", "Read b"))
    drain { s.summary.toolCount == 2 }
    matches(s, "tools")
    t.eq(s.summary.lastToolTitle, "Read b")
    t.eq(s.summary.islandDetail(phase: .working), "Read b")
    s.handleUpdate("", tool("b", "Edit b", update: true))
    drain { s.summary.lastToolTitle == "Edit b" }
    matches(s, "tool edit")
    t.expect(summaryChanges > 0, "a new tool title publishes")

    // A full reset through the `items` setter.
    s.items = [
      ChatItem(kind: .tool, tool: ToolInfo(id: "x", title: "Run x")),
      ChatItem(kind: .user, text: "again"),
      ChatItem(kind: .thought, text: "hmm"),
      ChatItem(kind: .assistant, text: "\n\nAll set.\nDetails"),
    ]
    matches(s, "reset")
    t.eq(s.summary.toolCount, 1)
    t.eq(s.summary.lastToolTitle, "Run x")
    t.eq(s.summary.replyLine, "All set.")
    t.eq(s.summary.islandDetail(phase: .finished), "All set.")
    s.items = []
    matches(s, "cleared")
    t.eq(s.summary, TranscriptSummary())

    // Hosted rows: a full delivery, then streamed edits and appends.
    let source = session([ChatItem(kind: .user, text: "go")])
    let mirror = session()
    source.handleUpdate("", chunk("Working"))
    drain { source.items.count == 2 }
    mirror.applyHostedRows(from: source, changedRows: nil)
    matches(mirror, "hosted full")
    t.eq(mirror.summary, source.summary)
    let before = source.items.count
    source.handleUpdate("", chunk(" on it"))
    source.handleUpdate("", tool("h", "Grep"))
    drain { source.items.count == before + 1 }
    mirror.applyHostedRows(from: source, changedRows: IndexSet(integersIn: (before - 1)..<source.items.count))
    matches(mirror, "hosted edits")
    t.eq(mirror.summary, source.summary)
    t.eq(mirror.summary.lastToolTitle, "Grep")
    t.eq(mirror.summary.replyLine, "Working on it")

    // Native subagent children nest under the parent, and earlier snapshots keep their value.
    var r = TranscriptReducer()
    let meta: JSON = ["claudeCode": ["toolName": "Agent"]]
    _ = r.apply(.tool, ["toolCallId": "p", "title": "Task", "_meta": meta], now: Date())
    var snapshot = r.items
    for i in 0..<3 {
      if i == 1 { snapshot = r.items }
      _ = r.apply(
        .tool, ["toolCallId": .string("c\(i)"), "title": "Read", "_meta": ["claudeCode": ["parentToolUseId": "p"]]],
        now: Date())
    }
    t.eq(r.items[0].tool?.subagent?.children.count, 3)
    t.eq(snapshot[0].tool?.subagent?.children.count, 1)
    t.eq(TranscriptSummary(items: r.items).toolCount, 1)
  }
}
