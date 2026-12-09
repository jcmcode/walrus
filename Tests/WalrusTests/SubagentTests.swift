import Foundation
import WalrusCore

/// Subagents from real captures (Tests/Fixtures/acp/*/{g,h,i}_subagent*.jsonl).
func subagentTests(_ t: T) throws {
  // claude, two parallel background (async) Explore agents.
  do {
    let r = try replayFixture("claude", "g_subagents")
    let top = r.items.compactMap(\.tool)
    // Child tool calls are nested, not in the main flow.
    t.eq(top.count, 2)
    t.expect(top.allSatisfy { $0.subagent != nil })
    let subs = TranscriptReducer.subagents(in: r.items)
    t.eq(subs.map(\.info.name), ["List files in src/", "List files in docs/"])
    t.eq(subs.map(\.info.agentType), ["Explore", "Explore"])
    t.expect(subs.allSatisfy { $0.info.isAsync && $0.info.agentID != nil })
    t.expect(subs.allSatisfy { $0.info.prompt?.hasPrefix("List the files in") == true })
    // Each did one Bash + a handback; the handback is the result, not a visible child.
    for s in subs {
      t.eq(s.info.children.count, 2)
      t.eq(s.info.visibleChildren.map { $0.tool?.kind }, ["execute"])
      t.eq(s.info.toolCount, 1)
      t.eq(s.info.status, .done)
      t.expect(s.info.endedAt != nil)
    }
    t.eq(subs[1].info.result, "The docs/ directory contains one file:\n- b.md")
    t.expect(subs[0].info.result?.contains("src/a.txt") == true)
    // The launching tool itself completed right away ("async_launched").
    t.expect(top.allSatisfy { $0.status == "completed" })
    // Assistant text is still exactly the parent's chunks.
    t.eq(r.items.filter { $0.kind == .assistant }.map(\.text).joined(), r.chunks["agent_message_chunk"] ?? "")
    t.eq(TranscriptReducer.recentSubagents(in: r.items).count, 2)
  }

  // claude, one foreground agent: completes with the parent tool; toolResponse has the report.
  do {
    let r = try replayFixture("claude", "h_subagent_sync")
    let subs = TranscriptReducer.subagents(in: r.items)
    t.eq(subs.count, 1)
    let s = subs[0].info
    t.eq(s.name, "Read hello.py first line")
    t.eq(s.agentType, "general-purpose")
    t.eq(s.isAsync, false)
    t.eq(s.status, .done)
    t.eq(s.agentID, "agent_fixture_004")
    t.eq(s.model, "claude-opus-5-5")
    t.eq(s.reportedToolCount, 1)
    t.eq(s.reportedDurationMs, 3000)
    t.expect(s.result?.hasPrefix("The file exists and has content.") == true)
    t.eq(s.visibleChildren.compactMap(\.tool?.title), ["Read hello.py"])
    t.eq(s.visibleChildren.first?.tool?.status, "completed")
    t.eq(r.items.filter { $0.kind == .tool }.count, 1)
    t.expect(TranscriptReducer.findTool(s.visibleChildren[0].tool!.id, in: r.items) != nil)
  }

  // claude, explicit background agent that finishes within the turn.
  do {
    let r = try replayFixture("claude", "i_subagent_async")
    let s = TranscriptReducer.subagents(in: r.items)
    t.eq(s.count, 1)
    t.eq(s.first?.info.isAsync, true)
    t.eq(s.first?.info.status, .done)
    t.expect(s.first?.info.result?.contains("hi") == true)
  }

  // codex: start/complete activity calls fold into one card per subagent.
  do {
    let r = try replayFixture("codex", "g_subagents")
    let subs = TranscriptReducer.subagents(in: r.items)
    t.eq(subs.map(\.info.name), ["list_src", "list_docs"])
    t.expect(subs.allSatisfy { $0.info.status == .done && $0.info.isAsync && $0.info.agentID != nil })
    t.expect(!r.tools.contains { $0.title.hasPrefix("Complete subagent") })
    t.eq(Set(r.tools.map(\.id)).count, r.tools.count)
  }

  // Interrupted: a foreground subagent stops with the turn; a background one survives
  // the turn but not the agent process.
  do {
    var red = TranscriptReducer()
    let meta: JSON = ["claudeCode": ["toolName": "Agent"]]
    red.apply([
      "sessionUpdate": "tool_call", "toolCallId": "fg", "_meta": meta, "status": "pending",
      "title": "Task", "rawInput": ["description": "fg", "prompt": "p"],
    ])
    red.apply([
      "sessionUpdate": "tool_call", "toolCallId": "bg", "_meta": meta, "status": "pending",
      "title": "Task", "rawInput": ["description": "bg", "run_in_background": true],
    ])
    // a child of a child: nests two levels deep
    red.apply([
      "sessionUpdate": "tool_call", "toolCallId": "inner", "title": "Task",
      "_meta": ["claudeCode": ["toolName": "Agent", "parentToolUseId": "fg"]],
      "rawInput": ["description": "inner"],
    ])
    red.apply([
      "sessionUpdate": "tool_call", "toolCallId": "leaf", "title": "Read x", "kind": "read",
      "_meta": ["claudeCode": ["toolName": "Read", "parentToolUseId": "inner"]],
    ])
    var items = red.items
    t.eq(items.count, 2)
    t.eq(TranscriptReducer.subagents(in: items).map(\.depth), [0, 1, 0])
    t.eq(TranscriptReducer.findTool("leaf", in: items)?.title, "Read x")
    t.expect(TranscriptReducer.stopSubagents(in: &items, includeAsync: false))
    let s = Dictionary(uniqueKeysWithValues: TranscriptReducer.subagents(in: items).map { ($0.id, $0.info.status) })
    t.eq(s["fg"], .stopped)
    t.eq(s["inner"], .stopped)
    t.eq(s["bg"], .running)
    TranscriptReducer.stopSubagents(in: &items, includeAsync: true)
    t.eq(TranscriptReducer.subagents(in: items).filter(\.info.isRunning).count, 0)
    // Persisted transcripts round-trip (and stay decodable without the field).
    let data = try JSONEncoder().encode(items)
    t.eq(try JSONDecoder().decode([ChatItem].self, from: data), items)
    let old = #"{"id":"x","title":"Read","status":"completed","content":[],"locations":[]}"#
    t.eq(try JSONDecoder().decode(ToolInfo.self, from: Data(old.utf8)).subagent, nil)
  }
}
