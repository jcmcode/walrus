import Foundation
import WalrusCore

func transcriptNavigationTests(_ t: T) throws {
  // Rows: prompt, reply, tool, prompt, reply, prompt, reply.
  let rows = [true, false, false, true, false, true, false]
  func jump(_ d: TranscriptNavigation.Direction, _ top: Int?, aligned: Bool = false) -> Int? {
    TranscriptNavigation.prompt(d, isPrompt: rows, top: top, aligned: aligned)
  }
  // Reading a reply: back to the prompt that started it, on to the next one.
  t.eq(jump(.previous, 4), 3)
  t.eq(jump(.next, 4), 5)
  // Partway down a long prompt, "previous" is that prompt's start...
  t.eq(jump(.previous, 3), 3)
  // ...and once it is at the top (as it is right after a jump) the one before it.
  t.eq(jump(.previous, 3, aligned: true), 0)
  t.eq(jump(.next, 3, aligned: true), 5)
  t.eq(jump(.next, 3), 5)
  // Either end.
  t.eq(jump(.previous, 0, aligned: true), nil)
  t.eq(jump(.next, 5, aligned: true), nil)
  t.eq(jump(.next, 6), nil)
  // An unknown position reads as the end of the transcript.
  t.eq(jump(.previous, nil), 5)
  t.eq(jump(.next, nil), nil)
  // Out-of-range positions (the transcript shrank) are clamped, not trapped on.
  t.eq(jump(.previous, 99), 5)
  t.eq(jump(.next, -4), 3)
  t.eq(TranscriptNavigation.prompt(.previous, isPrompt: [], top: 0, aligned: false), nil)
  t.eq(TranscriptNavigation.prompt(.next, isPrompt: [false, false], top: 0, aligned: false), nil)
  t.eq(TranscriptNavigation.prompt(.previous, isPrompt: [false, false], top: 1, aligned: false), nil)

  // Pages are keyed by their first row, like `TranscriptLayout.pages`.
  let size = TranscriptLayout.pageSize
  for count in [1, size, size + 1, size * 3 + 5] {
    let pages = TranscriptLayout.pages(rowCount: count)
    for index in 0..<count {
      let place = TranscriptNavigation.location(of: index, rowCount: count)
      let page = pages.first { $0.contains(index) }
      t.eq(place.page, page?.lowerBound ?? -1)
      t.expect(place.fraction >= 0 && place.fraction < 1)
    }
  }
  t.eq(TranscriptNavigation.location(of: size + size / 2, rowCount: size * 2).fraction, 0.5)
  // The last page is short: the estimate is a fraction of the rows it really has.
  t.eq(TranscriptNavigation.location(of: size + 1, rowCount: size + 2).fraction, 0.5)
}

func transcriptSearchTests(_ t: T) throws {
  let items = [
    ChatItem(id: "u1", kind: .user, text: "Add a --Verbose flag"),
    ChatItem(id: "th", kind: .thought, text: "verbose verbose verbose"),
    ChatItem(
      id: "t1", kind: .tool,
      tool: ToolInfo(id: "t1", title: "Read Options.swift", status: "completed", content: [.text("let verbose = false\nVERBOSE")])),
    ChatItem(
      id: "t2", kind: .tool,
      tool: ToolInfo(
        id: "t2", title: "Edit verbose.swift", status: "completed",
        content: [.diff(path: "verbose.swift", oldText: "verbose old", newText: "new")], rawInput: "verbose")),
    ChatItem(id: "a1", kind: .assistant, text: String(repeating: "x", count: 300) + "Verbose is in." + String(repeating: "y", count: 86)),
    ChatItem(id: "p1", kind: .plan, plan: [PlanEntry(content: "Wire verbose", status: "pending")]),
    ChatItem(id: "e1", kind: .error, text: "nothing here"),
  ]
  let found = TranscriptSearch.matches(items: items, query: "verbose")
  // Thoughts aren't searched; case and accents don't matter.
  t.eq(found.map(\.id), ["u1", "t1", "t2", "a1", "p1"])
  t.eq(found.map(\.index), [0, 2, 3, 4, 5])
  // Only in the output: the collapsed row has to open. In the title: it is already visible.
  t.eq(found.map(\.inDetail), [false, true, false, false, false])
  // Title, path and deleted line count. Raw input stays out.
  t.eq(found.map(\.count), [1, 2, 3, 1, 1])
  func detail(_ content: [ToolContent], raw: String?, query: String) -> Int {
    let row = ChatItem(kind: .tool, tool: ToolInfo(id: "test", title: "Run", content: content, rawOutput: raw))
    return TranscriptSearch.matches(items: [row], query: query).first?.count ?? 0
  }
  let diff: [ToolContent] = [.diff(path: "a", oldText: "same\nsame\nold key\ntail", newText: "same\nnew key\ntail\nmore")]
  t.eq(detail(diff, raw: nil, query: "same"), 2)
  t.eq(detail(diff, raw: nil, query: "key"), 2)
  t.eq(detail(diff, raw: nil, query: "tail"), 1)
  t.eq(detail(diff, raw: "success", query: "success"), 0)
  t.eq(detail([.text("result")], raw: "result", query: "result"), 1)
  t.eq(detail([.text("  ")], raw: "result", query: "result"), 1)
  t.eq(detail([], raw: "exit code 0\n", query: "exit"), 0)
  t.eq(detail([], raw: "exit code 1", query: "exit"), 1)
  let commands = try replayFixture("codex", "b_tools").items.filter { $0.kind == .tool }
  let output = TranscriptSearch.matches(items: commands, query: "def hello():")
  t.eq(output.map(\.inDetail), [true])
  t.eq(output.map(\.count), [1])
  t.eq(found[3].fraction, 0.75)
  t.eq(found[0].fraction, 8.0 / 20.0)
  t.eq(TranscriptSearch.matches(items: [ChatItem(id: "d", kind: .user, text: "Vérbose")], query: "verbose").count, 1)

  t.eq(TranscriptSearch.matches(items: items, query: "").count, 0)
  t.eq(TranscriptSearch.matches(items: items, query: "\n").count, 0)
  t.eq(TranscriptSearch.matches(items: items, query: "absent").count, 0)
  // Spaces are part of the query.
  t.eq(TranscriptSearch.matches(items: items, query: "a --verbose").map(\.id), ["u1"])
  t.eq(TranscriptSearch.matches(items: items, query: "is in. ").count, 0)
  // Overlapping occurrences are counted without getting stuck.
  t.eq(TranscriptSearch.matches(items: [ChatItem(id: "o", kind: .user, text: "aaaa")], query: "aa").first?.count, 2)
  // A superseded search stops between rows.
  var polls = 0
  let partial = TranscriptSearch.matches(items: items, query: "verbose") {
    polls += 1
    return polls > 3
  }
  t.eq(partial.map(\.id), ["u1", "t1"])
  // A subagent launch is a card with its own transcript: only its title is searched.
  if var card = try replayFixture("claude", "g_subagents").items.first(where: { $0.tool?.subagent != nil }) {
    card.tool?.title = "Agent launch"
    card.tool?.content = [.text("zzq output")]
    t.eq(TranscriptSearch.matches(items: [card], query: "zzq").count, 0)
    t.eq(TranscriptSearch.matches(items: [card], query: "agent launch").map(\.inDetail), [false])
  } else {
    t.fail("the subagent capture has no subagent launch")
  }

  // Opening on a query shows the first match at or below the reader, else the last.
  t.eq(TranscriptSearch.initial(in: found, from: 3), 2)
  t.eq(TranscriptSearch.initial(in: found, from: 1), 1)
  t.eq(TranscriptSearch.initial(in: found, from: 6), 4)
  t.eq(TranscriptSearch.initial(in: found, from: nil), 4)
  t.eq(TranscriptSearch.initial(in: [], from: 0), nil)
  // Stepping wraps.
  t.eq(TranscriptSearch.step(from: 4, by: 1, count: 5), 0)
  t.eq(TranscriptSearch.step(from: 0, by: -1, count: 5), 4)
  t.eq(TranscriptSearch.step(from: 2, by: 1, count: 5), 3)
  t.eq(TranscriptSearch.step(from: nil, by: 1, count: 5), 0)
  t.eq(TranscriptSearch.step(from: nil, by: -1, count: 5), 4)
  t.eq(TranscriptSearch.step(from: 0, by: 1, count: 0), nil)

  // Real captures: every prompt is found by its own text, and every tool by its title.
  for agent in ["claude", "codex", "agy"] {
    let items = try replayFixture(agent, "b_tools").items
    for item in items {
      let query = item.kind == .tool ? item.tool?.title ?? "" : item.kind == .user ? item.text : ""
      guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !query.contains("\n") else { continue }
      t.expect(
        TranscriptSearch.matches(items: items, query: query.uppercased()).contains { $0.id == item.id },
        "\(agent): \(query.prefix(40))")
    }
  }
}

func transcriptMarkdownTests(_ t: T) throws {
  let utc = TimeZone(identifier: "UTC")!
  let date = Date(timeIntervalSince1970: 1_750_000_000)  // 2025-06-15
  let items = [
    ChatItem(
      id: "u1", kind: .user, text: "  Add a flag\nand tests  ",
      attachments: [Attachment(kind: .file, path: "/tmp/demo/notes.md", name: "notes.md")]),
    ChatItem(id: "th", kind: .thought, text: "SECRET THOUGHT"),
    ChatItem(id: "t1", kind: .tool, tool: ToolInfo(id: "t1", title: "Read Options.swift", status: "completed", content: [.text("FILE BODY")])),
    ChatItem(id: "t2", kind: .tool, tool: ToolInfo(id: "t2", title: "echo `date`\nsecond line", status: "failed", rawInput: "RAW")),
    ChatItem(id: "a1", kind: .assistant, text: "Done.\n\n```swift\nlet x = 1\n```"),
    ChatItem(id: "t3", kind: .tool, tool: ToolInfo(id: "t3", title: "", kind: "execute", status: "in_progress")),
    ChatItem(id: "a2", kind: .assistant, text: ""),
    ChatItem(id: "p1", kind: .plan, plan: [PlanEntry(content: "One", status: "completed"), PlanEntry(content: "Two", status: "pending")]),
    ChatItem(id: "e1", kind: .error, text: "Agent exited\n(code 1)"),
    ChatItem(id: "i1", kind: .info, text: "Switched mode"),
    ChatItem(id: "u2", kind: .user, text: "Thanks"),
  ]
  let text = TranscriptMarkdown.render(items: items, title: "Add\nflag", agent: "Claude", date: date, timeZone: utc)
  t.eq(
    text,
    """
    # Add flag

    Claude · 2025-06-15

    ## User

    Add a flag
    and tests

    Attached: `notes.md`

    ## Claude

    - `Read Options.swift`
    - `` echo `date` second line `` (failed)

    Done.

    ```swift
    let x = 1
    ```

    - `execute` (not finished)

    - [x] One
    - [ ] Two

    > **Error:** Agent exited
    > (code 1)

    *Switched mode*

    ## User

    Thanks

    """)
  t.expect(!text.contains("SECRET") && !text.contains("FILE BODY") && !text.contains("RAW"))
  t.eq(
    TranscriptMarkdown.render(items: [], title: " ", agent: "Codex", date: date, timeZone: utc),
    "# Untitled thread\n\nCodex · 2025-06-15\n")

  t.eq(TranscriptMarkdown.fileName(title: "Fix a/b: parser\nagain"), "Fix a-b- parser again.md")
  t.eq(TranscriptMarkdown.fileName(title: " ... "), "Transcript.md")
  t.eq(TranscriptMarkdown.fileName(title: String(repeating: "x", count: 200)).count, 83)

  // Real captures: every prompt and reply is there in full, every tool call is exactly
  // one line, and neither thoughts nor tool output leak in.
  for agent in ["claude", "codex", "agy"] {
    for scenario in ["a_basic", "b_tools"] {
      let items = try replayFixture(agent, scenario).items
      let text = TranscriptMarkdown.render(items: items, title: scenario, agent: agent, date: date, timeZone: utc)
      let lines = text.components(separatedBy: "\n")
      t.expect(text.hasPrefix("# \(scenario)\n\n\(agent) · 2025-06-15\n\n## User\n\n"), "\(agent)/\(scenario) header")
      for item in items where item.kind == .user || item.kind == .assistant {
        let body = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        t.expect(text.contains(body), "\(agent)/\(scenario) is missing \(item.kind) \(item.id)")
      }
      let tools = items.filter { $0.kind == .tool && $0.tool != nil }
      t.eq(lines.filter { $0.hasPrefix("- `") }.count, tools.count)
      t.eq(lines.filter { $0 == "## User" }.count >= 1, true)
      if scenario == "b_tools" { t.expect(!tools.isEmpty, "\(agent)/b_tools has tool calls") }
      for item in items where item.kind == .thought && item.text.count > 24 {
        t.expect(!text.contains(item.text), "\(agent)/\(scenario) leaked a thought")
      }
    }
  }
}
