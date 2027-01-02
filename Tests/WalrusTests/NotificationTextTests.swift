import Foundation
import WalrusCore

func notificationTextTests(_ t: T) throws {
  // Flattening: markers gone, whitespace collapsed, identifiers intact.
  t.eq(NotificationText.plain("## Done\n\n- **Fixed** the `parser`\n- see [the docs](https://example.com/x)"),
    "Done Fixed the parser see the docs")
  t.eq(NotificationText.plain("  a\t b\r\n\n c  "), "a b c")
  t.eq(NotificationText.plain("update snake_case_name and __init__.py, _really_"),
    "update snake_case_name and __init__.py, really")
  t.eq(NotificationText.plain("1. first\n2) second\n> quoted\n- [x] ticked"), "first second quoted ticked")
  t.eq(NotificationText.plain("2 * 3 * 4 = 24"), "2 * 3 * 4 = 24")
  let long = NotificationText.plain(String(repeating: "word ", count: 200), maxLength: 50)
  t.expect(long.count <= 50 && long.hasSuffix("…") && !long.contains(" …"), long)
  t.eq(NotificationText.plain(String(repeating: "x", count: 300), maxLength: 10).count, 10)
  t.eq(NotificationText.plain("\n \n"), "")

  // The finished banner carries the end of the latest turn's reply.
  let items = [
    ChatItem(kind: .user, text: "old question"),
    ChatItem(kind: .assistant, text: "Old answer."),
    ChatItem(kind: .user, text: "fix the tests"),
    ChatItem(kind: .assistant, text: "I'll look at the failing suite first."),
    ChatItem(kind: .tool, tool: ToolInfo(id: "1", title: "swift test", kind: "execute")),
    ChatItem(kind: .assistant, text: "# Summary\n\nChanged the reducer.\n\nAll **212** tests pass now.\n\n```\nok\n```\n"),
  ]
  t.eq(NotificationText.replyEnding(in: items), "All 212 tests pass now.")
  t.eq(NotificationText.finished(agent: "Claude", items: items), "Claude: All 212 tests pass now.")
  // No prose this turn: never an older turn's reply.
  t.eq(NotificationText.finished(agent: "Claude", items: Array(items.prefix(3))), "Claude finished")
  t.eq(NotificationText.finished(agent: "Claude", items: []), "Claude finished")
  t.eq(NotificationText.replyEnding(in: [ChatItem(kind: .assistant, text: "```\nonly code\n```")]), "")
  let huge = [ChatItem(kind: .assistant, text: String(repeating: "filler text. ", count: 50_000) + "\n\nThe end.")]
  t.eq(NotificationText.replyEnding(in: huge), "The end.")
  t.expect(NotificationText.finished(agent: "Claude", items: [
    ChatItem(kind: .assistant, text: String(repeating: "long ", count: 100))
  ]).count <= NotificationText.bodyLimit)

  // Needs input: a command is read from the request's input, never from its title.
  func input(_ fields: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted]), as: UTF8.self)
  }
  func run(
    _ command: String, title: String = "Tool call", key: String = "command", kind: String? = "execute",
    cwd: Any? = "/tmp/repo", extra: [String: Any] = [:]
  ) -> PermissionPrompt {
    var fields: [String: Any] = [key: command]
    if let cwd { fields["cwd"] = cwd }
    for (k, v) in extra { fields[k] = v }
    return PermissionPrompt(
      id: "7", tool: ToolInfo(id: "t", title: title, kind: kind, rawInput: input(fields)),
      options: [])
  }
  func titled(_ title: String, kind: String?, rawInput: String? = nil) -> PermissionPrompt {
    PermissionPrompt(id: "7", tool: ToolInfo(id: "t", title: title, kind: kind, rawInput: rawInput), options: [])
  }
  func summary(
    _ prompt: PermissionPrompt?, subagent: Bool = false,
    threadCWD: String? = "/tmp/repo", sessionCWD: String? = nil
  ) -> NotificationText.PermissionSummary {
    NotificationText.permission(
      agent: "Codex", permission: prompt, subagent: subagent, threadCWD: threadCWD, sessionCWD: sessionCWD)
  }
  let review = " Open the thread to review it."
  t.eq(summary(run("swift test")), .init(body: "Codex wants to run: swift test", complete: true))
  t.eq(summary(run("swift test", cwd: "/tmp/repo/")), .init(body: "Codex wants to run: swift test", complete: true))
  // No stated directory, no buttons: the agent's shell may have `cd`'d since the thread
  // started (Claude's Bash keeps it), so the command could run anywhere.
  t.eq(summary(run("swift test", cwd: NSNull())), .init(body: "Codex wants to run: swift test", complete: false))
  t.eq(summary(run("swift test", cwd: nil)), .init(body: "Codex wants to run: swift test", complete: false))
  // Besides the command and its directory, only a description and a timeout may ride along.
  t.expect(summary(run("swift test", extra: ["description": "Run the tests", "timeout": 120000])).complete)
  for (key, value) in [
    ("dangerouslyDisableSandbox", true as Any), ("run_in_background", true), ("env", ["A": "1"]),
    ("WaitMsBeforeAsync", 5000), ("shell", "zsh"),
  ] {
    let s = summary(run("swift test", extra: [key: value]))
    t.expect(!s.complete && s.body == "Codex wants to run: swift test", "\(key): \(s)")
  }
  // Claude's Bash request shape: a description, no directory. Opens the thread.
  t.expect(!summary(titled("swift test", kind: "execute", rawInput: input([
    "command": "touch NOTES.md", "description": "Create notes",
  ]))).complete)
  // The title is display only: a placeholder, a shortened or a different one changes nothing.
  t.eq(summary(run("rm -rf build", title: "swift test")).body, "Codex wants to run: rm -rf build")
  t.eq(summary(run("ls", title: "ls", key: "CommandLine")), .init(body: "Codex wants to run: ls", complete: true))
  t.eq(NotificationText.command(of: run("swift test").tool!), "swift test")
  // Quoted exactly: no markdown stripping, no whitespace folding.
  t.eq(summary(run("echo `whoami`  >  **out**")).body, "Codex wants to run: echo `whoami`  >  **out**")
  t.eq(summary(run("run tests.sh")).body, "Codex wants to run: run tests.sh")

  // Working directory: a command outside the thread's checkout says where it runs, and
  // two requests for the same command in different checkouts produce distinct banners.
  let inOther = summary(run("rm -rf build", cwd: "/tmp/other"))
  t.eq(inOther, .init(body: "Codex wants to run in /tmp/other: rm -rf build", complete: true))
  let inThird = summary(run("rm -rf build", cwd: "/tmp/third"))
  t.expect(inOther.body != inThird.body)
  t.eq(summary(run("ls", cwd: nil, extra: ["Cwd": "/tmp/other"])),
    .init(body: "Codex wants to run in /tmp/other: ls", complete: true))
  t.eq(summary(run("ls", cwd: nil, extra: ["working_directory": "/tmp/other"])),
    .init(body: "Codex wants to run in /tmp/other: ls", complete: true))
  t.eq(summary(run("ls", cwd: "subdir")),
    .init(body: "Codex wants to run in subdir: ls", complete: true))
  t.eq(summary(run("ls", cwd: "/tmp/repo/../repo")),
    .init(body: "Codex wants to run in /tmp/repo/../repo: ls", complete: true))
  // Without a known thread checkout, a named directory is shown rather than assumed to match.
  t.eq(summary(run("swift test", cwd: "/tmp/repo"), threadCWD: nil),
    .init(body: "Codex wants to run in /tmp/repo: swift test", complete: true))
  // Subagent banners are filed under their owner: keep the subagent label, and surface a
  // subagent worktree when it differs from the owner's checkout.
  t.eq(summary(run("swift test", cwd: nil), subagent: true, threadCWD: "/tmp/repo", sessionCWD: "/tmp/repo"),
    .init(body: "Codex subagent wants to run: swift test", complete: false))
  t.eq(summary(run("swift test", cwd: nil), subagent: true, threadCWD: "/tmp/repo", sessionCWD: "/tmp/wt-sub"),
    .init(body: "Codex subagent wants to run in /tmp/wt-sub: swift test", complete: false))
  t.eq(summary(run("swift test", cwd: "/tmp/other"), subagent: true, threadCWD: "/tmp/repo", sessionCWD: "/tmp/repo"),
    .init(body: "Codex subagent wants to run in /tmp/other: swift test", complete: true))
  t.eq(summary(run("swift test", cwd: "subdir"), subagent: true, threadCWD: "/tmp/repo", sessionCWD: "/tmp/wt-sub"),
    .init(body: "Codex subagent wants to run a command in another directory." + review, complete: false))
  // Length and safety checks apply to the whole displayed text (agent, directory, command).
  let dirPrefix = "Codex wants to run in /tmp/other: "
  let fitsDir = String(repeating: "a", count: NotificationText.bodyLimit - dirPrefix.count)
  t.eq(summary(run(fitsDir, cwd: "/tmp/other")),
    .init(body: dirPrefix + fitsDir, complete: true))
  let overDir = summary(run(fitsDir + "b", cwd: "/tmp/other"))
  t.expect(!overDir.complete && overDir.body.count == NotificationText.bodyLimit && overDir.body.hasSuffix("…"), overDir.body)
  let hugeDir = "/" + String(repeating: "dir/", count: 40) + "leaf"
  let overHugeDir = summary(run("ls", cwd: hugeDir))
  t.expect(!overHugeDir.complete && overHugeDir.body.count == NotificationText.bodyLimit && overHugeDir.body.hasSuffix("…"), overHugeDir.body)
  let longAgent = NotificationText.permission(
    agent: String(repeating: "A", count: NotificationText.bodyLimit), permission: run("ls"), threadCWD: "/tmp/repo")
  t.expect(!longAgent.complete && longAgent.body.count == NotificationText.bodyLimit)
  for badDir in ["", " /tmp/other", "/tmp/other ", "/tmp/a\n/tmp/b", "/tmp/a\u{200B}b", "/tmp/a\tb"] {
    let s = summary(run("ls", cwd: badDir))
    t.eq(s, .init(body: "Codex wants to run a command in another directory." + review, complete: false))
  }
  t.eq(summary(run("ls", cwd: ["/tmp/other"])),
    .init(body: "Codex wants to run a command in another directory." + review, complete: false))
  t.eq(summary(run("ls", cwd: "/tmp/a", extra: ["workdir": "/tmp/b"])),
    .init(body: "Codex wants to run a command in another directory." + review, complete: false))

  // No readable command, no buttons: the title alone never backs Allow Once.
  let placeholder = titled("Tool call", kind: "execute")
  t.eq(summary(placeholder), .init(body: "Codex needs approval: Tool call", complete: false))
  t.expect(!summary(titled("swift test", kind: "execute")).complete)
  t.expect(!summary(titled("swift test", kind: "execute", rawInput: "swift test")).complete)  // not an object
  t.expect(!summary(titled("swift test", kind: "execute", rawInput: input(["command": ["zsh", "-lc", "swift test"]]))).complete)
  t.expect(!summary(titled("swift test", kind: "execute", rawInput: input(["command": "a", "cmd": "b"]))).complete)
  t.expect(!summary(titled("swift test", kind: "execute", rawInput: input(["script": "swift test"]))).complete)
  // Only execute requests: an edit's title names the file, not what is written to it.
  let edit = titled(
    "File NOTES.md", kind: "edit", rawInput: input(["Content": "hi\n", "Overwrite": true, "Path": "/tmp/acp-repo/NOTES.md"]))
  t.eq(summary(edit), .init(body: "Codex needs approval: File NOTES.md", complete: false))
  t.expect(!summary(run("curl example.com", kind: "fetch")).complete)
  t.expect(!summary(run("swift test", kind: nil)).complete)
  t.eq(NotificationText.permission(agent: "Claude", permission: titled("Edit Sources/App.swift", kind: "edit")).body,
    "Claude needs approval: Edit Sources/App.swift")

  // Several lines are never shown as one command, and never get one-click answers.
  let multi = summary(run("set -C\nprintf x > f", title: "set -C"), subagent: true)
  t.eq(multi, .init(body: "Codex subagent wants to run a 2-line command." + review, complete: false))
  t.expect(!multi.body.contains("printf"))
  t.eq(summary(titled("a\r\nb\nc", kind: "edit")).body, "Codex needs approval for a 3-line request." + review)
  // Checked before any trimming: whitespace at the ends is part of what would run
  // ("cat a\\ " names a file ending in a space), so it is never tidied away.
  for edged in ["cat a\\ ", " swift test", "swift test\n", "swift test "] {
    let s = summary(run(edged))
    t.expect(!s.complete && !s.body.contains("wants to run: "), s.body)
  }
  t.eq(summary(run("")), .init(body: "Codex wants to run a command." + review, complete: false))
  // Too long to show whole: visibly cut, and not answerable from the banner.
  let longCommand = "make " + String(repeating: "target ", count: 40) + "&& rm -rf build"
  let cut = summary(run(longCommand))
  t.expect(!cut.complete && cut.body.hasSuffix("…") && cut.body.count <= NotificationText.bodyLimit, cut.body)
  t.expect(cut.body.hasPrefix("Codex wants to run: make target target"), cut.body)
  let fits = String(repeating: "x", count: NotificationText.bodyLimit - "Codex wants to run: ".count)
  t.expect(summary(run(fits)).complete && summary(run(fits)).body.count == NotificationText.bodyLimit)
  t.expect(!summary(run(fits + "y")).complete)
  // Characters a banner draws nothing for: tabs, escapes, zero-width and direction marks.
  for hidden in ["ls\t-la", "echo a\u{1B}[2K", "rm \u{202E}fdp.exe", "git\u{200B} push"] {
    let s = summary(run(hidden))
    t.expect(!s.complete && s.body == "Codex wants to run a command with hidden characters." + review, s.body)
  }
  // Nothing to show.
  t.eq(summary(nil), .init(body: "Codex needs your input", complete: false))
  t.eq(summary(titled("  ", kind: "execute")), .init(body: "Codex needs your input", complete: false))
  t.eq(summary(PermissionPrompt(id: "1", tool: nil, options: [])).complete, false)

  // The real captures: Codex's two-line command and agy's file write get no buttons, nor
  // does agy's `ls`: it states no directory and carries `WaitMsBeforeAsync`. It still shows
  // the command from its input.
  func captured(_ agent: String, _ scenario: String) throws -> [ToolInfo] {
    let url = fixturesDir.appendingPathComponent("acp/\(agent)/\(scenario).jsonl")
    return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
      guard let json = try? JSON.parse(String(line)), json["msg"]?["method"]?.string == "session/request_permission",
        let call = json["msg"]?["params"]?["toolCall"]
      else { return nil }
      return TranscriptReducer.tool(from: call)
    }
  }
  let codex = try captured("codex", "f_perm")
  t.expect(!codex.isEmpty && codex.allSatisfy { !summary(PermissionPrompt(id: "0", tool: $0, options: [])).complete })
  let agy = try captured("agy", "b_tools")
  let agyBodies = agy.map { summary(PermissionPrompt(id: "0", tool: $0, options: [])) }
  t.expect(agyBodies.contains(.init(body: "Codex wants to run: ls", complete: false)), "\(agyBodies)")
  t.expect(agyBodies.contains(.init(body: "Codex needs approval: File NOTES.md", complete: false)), "\(agyBodies)")
  t.eq(agyBodies.filter(\.complete).count, 0)
  // Codex's capture is the shape that qualifies (`command` + `cwd`), once on one line.
  if let first = codex.first, let raw = first.rawInput, let data = raw.data(using: .utf8),
    var fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  {
    fields["command"] = "swift test"
    var oneLine = first
    oneLine.rawInput = input(fields)
    t.eq(summary(PermissionPrompt(id: "0", tool: oneLine, options: []), threadCWD: "/tmp/acp-repo"),
      .init(body: "Codex wants to run: swift test", complete: true))
  } else {
    t.expect(false, "codex capture has an object input")
  }
  t.eq(NotificationText.error(agent: "Grok", message: ""), "Grok hit an error")
  t.eq(NotificationText.error(agent: "Grok", message: "connection\nclosed"), "Grok error: connection closed")

  // Usage: the reset time, with the weekday when it is not today.
  var cal = Calendar(identifier: .gregorian)
  cal.timeZone = TimeZone(identifier: "UTC")!
  let en = Locale(identifier: "en_US_POSIX")
  let now = Date(timeIntervalSince1970: 1_700_000_000)  // Tue 14 Nov 2023 22:13 UTC
  t.eq(NotificationText.usage(label: "5h", resetsAt: nil, now: now), "5h window is nearly used up")
  t.eq(NotificationText.usage(label: "5h", resetsAt: now.addingTimeInterval(-60), now: now), "5h window is nearly used up")
  let today = NotificationText.usage(label: "5h", resetsAt: now.addingTimeInterval(3600), now: now, calendar: cal, locale: en)
  t.expect(today.hasPrefix("5h window is nearly used up. Resets at 11:13"), today)
  let later = NotificationText.usage(label: "7d", resetsAt: now.addingTimeInterval(3 * 86400), now: now, calendar: cal, locale: en)
  t.expect(later.contains("Resets Fri") && later.contains("10:13"), later)

  // Feed: a session's own events, whose bodies vary, fold into one unread entry per kind.
  var f = NotificationFeed()
  let th = UUID()
  for i in 0..<20 {
    f.add(AppNotification(kind: .needsInput, title: "t", body: "wants to run: cmd \(i)", threadID: th, threadEvent: true))
    f.add(AppNotification(kind: .finished, title: "t", body: "Claude: result \(i)", threadID: th, threadEvent: true))
  }
  t.eq(f.items.count, 2)
  t.eq(f.items.first?.body, "Claude: result 19")
  f.add(AppNotification(kind: .finished, title: "other", body: "x", threadID: UUID(), threadEvent: true))
  t.eq(f.items.count, 3)
  f.markRead(thread: th)
  f.add(AppNotification(kind: .finished, title: "t", body: "Claude: after reading", threadID: th, threadEvent: true))
  t.eq(f.items.count, 4)  // a read entry is history; the new event is its own
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI failing", url: "u"))
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI passing", url: "u"))
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI passing", url: "u"))
  t.eq(f.items.count, 6)

  // Other things said about a thread keep their own entries: they are not the session's
  // events, so neither kind of post overwrites the other.
  var g = NotificationFeed()
  g.add(AppNotification(kind: .error, title: "Setup failed", body: "npm install: exit 1", threadID: th))
  g.add(AppNotification(kind: .error, title: "Setup failed", body: "make gen: exit 2", threadID: th))
  t.eq(g.items.count, 2)
  g.add(AppNotification(kind: .error, title: "Setup failed", body: "make gen: exit 2", threadID: th))
  t.eq(g.items.count, 2)  // an exact repeat still refreshes
  g.add(AppNotification(kind: .error, title: "t", body: "Claude error: connection closed", threadID: th, threadEvent: true))
  t.eq(g.items.count, 3)
  t.eq(g.items.map(\.body).sorted(), ["Claude error: connection closed", "make gen: exit 2", "npm install: exit 1"])
  g.add(AppNotification(kind: .finished, title: "t", body: "Merged into main", threadID: th))
  g.add(AppNotification(kind: .finished, title: "t", body: "Claude: All done.", threadID: th, threadEvent: true))
  g.add(AppNotification(kind: .finished, title: "t", body: "Merged into main, again", threadID: th))
  g.add(AppNotification(kind: .finished, title: "t", body: "Claude: Really done.", threadID: th, threadEvent: true))
  t.eq(g.items.filter { $0.kind == .finished }.map(\.body),
    ["Claude: Really done.", "Merged into main, again", "Merged into main"])
  // A subagent's event is filed under its owner with the subagent as its source. Two
  // subagents asking keep an entry each, and seeing one settles only its own.
  var kids = NotificationFeed()
  let childA = UUID(), childB = UUID()
  kids.add(AppNotification(kind: .needsInput, title: "t", body: "own", threadID: th, threadEvent: true))
  kids.add(AppNotification(kind: .needsInput, title: "t", body: "A 1", threadID: th, threadEvent: true, sessionID: childA))
  kids.add(AppNotification(kind: .needsInput, title: "t", body: "B 1", threadID: th, threadEvent: true, sessionID: childB))
  kids.add(AppNotification(kind: .needsInput, title: "t", body: "A 2", threadID: th, threadEvent: true, sessionID: childA))
  t.eq(kids.items.map(\.body), ["A 2", "B 1", "own"])
  for n in kids.items where n.sessionID == childA { kids.markRead(n.id) }
  t.eq(kids.items.filter { !$0.read }.map(\.body), ["B 1", "own"])
  t.eq(kids.unreadThreadIDs, [th])
  kids.markRead(thread: th)
  t.eq(kids.unread, 0)

  // The flag survives a save, and a feed saved before it existed still loads.
  let round = try JSONDecoder().decode(NotificationFeed.self, from: JSONEncoder().encode(g))
  t.eq(round, g)
  let legacy = #"{"items":[{"id":"\#(UUID().uuidString)","kind":"finished","title":"t","body":"b","date":0,"read":false}]}"#
  let old = try JSONDecoder().decode(NotificationFeed.self, from: Data(legacy.utf8))
  t.eq(old.items.count, 1)
  t.expect(old.items.first?.threadEvent == nil && old.items.first?.sessionID == nil)
  t.eq(try JSONDecoder().decode(NotificationFeed.self, from: JSONEncoder().encode(kids)), kids)
}

/// A banner about an agent on another machine names it, and Allow Once still only sits beside a
/// banner that shows everything.
func deviceNotificationTextTests(_ t: T) throws {
  func summary(_ command: String, on device: String?, subagent: Bool = false, cwd: String = "/srv/app")
    -> NotificationText.PermissionSummary {
    let input = try! JSONSerialization.data(withJSONObject: ["command": command, "cwd": cwd])
    return NotificationText.permission(
      agent: "Codex",
      permission: PermissionPrompt(
        id: "1", tool: ToolInfo(id: "t", title: command, kind: "execute", rawInput: String(decoding: input, as: UTF8.self)), options: []),
      subagent: subagent, device: device, threadCWD: "/srv/app", sessionCWD: "/srv/app")
  }
  t.eq(summary("swift test", on: nil), .init(body: "Codex wants to run: swift test", complete: true))
  t.eq(summary("swift test", on: "Build box"), .init(body: "Codex on Build box wants to run: swift test", complete: true))
  t.eq(summary("swift test", on: "Build box", subagent: true).body, "Codex subagent on Build box wants to run: swift test")
  t.eq(summary("ls", on: "Build box", cwd: "/etc").body, "Codex on Build box wants to run in /etc: ls")
  // The name takes room from the command, and one that doesn't fit is not approved from a banner.
  let long = String(repeating: "x", count: NotificationText.bodyLimit - "Codex wants to run: ".count)
  t.expect(summary(long, on: nil).complete)
  let cut = summary(long, on: "Build box")
  t.expect(!cut.complete && cut.body.count == NotificationText.bodyLimit && cut.body.hasPrefix("Codex on Build box wants to run: "), cut.body)
  // The device's name is free text.
  t.eq(NotificationText.named("Codex", on: String(repeating: "n", count: 60)).count, "Codex on ".count + NotificationText.maxDeviceName)
  t.eq(NotificationText.named("Codex", on: "Build\u{202E}\n box"), "Codex on Build box")
  t.eq(NotificationText.named("Codex", on: "\u{200B}"), "Codex on another device")
  t.eq(NotificationText.finished(agent: "Codex", device: "Build box", items: []), "Codex on Build box finished")
  t.eq(NotificationText.error(agent: "Codex", device: "Build box", message: "No space left"), "Codex on Build box error: No space left")
  t.expect(NotificationText.error(agent: "Codex", device: "Build box", message: String(repeating: "long ", count: 80)).count
    <= NotificationText.bodyLimit)
}

func bannerPayloadTests(_ t: T) throws {
  let thread = UUID(), sub = UUID()
  let once = PermissionOption(id: "a1", name: "Allow", kind: "allow_once")
  let always = PermissionOption(id: "a2", name: "Always allow", kind: "allow_always")
  let reject = PermissionOption(id: "r1", name: "Reject", kind: "reject_once")
  let tool = ToolInfo(id: "t", title: "swift test", kind: "execute")

  let plain = BannerPayload.thread(thread)
  t.expect(!plain.actionable)
  t.eq(BannerPayload.response(action: nil, userInfo: plain.userInfo), .open(thread))
  // A button press on a banner that carries no prompt does nothing at all: it is never
  // turned into opening the thread or the app.
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: plain.userInfo), .ignore)

  let asked = PermissionPrompt(id: "42", tool: tool, options: [once, always, reject])
  // No ticket, no buttons: the prompt's own id is not enough to answer with.
  let bodyOnly = BannerPayload.thread(thread, session: sub, prompt: asked)
  t.expect(!bodyOnly.actionable)
  t.eq(BannerPayload.response(action: nil, userInfo: bodyOnly.userInfo), .open(thread, session: sub))
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: bodyOnly.userInfo), .ignore)
  t.expect(!BannerPayload.thread(thread, session: sub, prompt: asked, ticket: "").actionable)
  let p = BannerPayload.thread(thread, session: sub, prompt: asked, ticket: "T1")
  t.expect(p.actionable)
  t.expect(!p.userInfo.values.contains("a2"), "always-allow must never travel in a banner")
  t.expect(!p.userInfo.values.contains("42"), "the reusable prompt id must not travel in a banner")
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, ticket: "T1", optionID: "a1"))
  t.eq(BannerPayload.response(action: BannerPayload.denyAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, ticket: "T1", optionID: "r1"))
  t.eq(BannerPayload.response(action: nil, userInfo: p.userInfo), .open(thread, session: sub))
  t.eq(BannerPayload.response(action: "something.else", userInfo: p.userInfo), .ignore)
  // Without a separate session the thread answers for itself, and says so in the payload.
  let own = BannerPayload.thread(thread, prompt: asked, ticket: "T2")
  t.eq(BannerPayload.response(action: BannerPayload.denyAction, userInfo: own.userInfo),
    .answer(session: thread, thread: thread, ticket: "T2", optionID: "r1"))

  // Ambiguous or one-sided prompts get no buttons.
  let twoAllows = PermissionPrompt(id: "1", tool: tool, options: [once, PermissionOption(id: "a3", name: "Allow edits", kind: "allow_once"), reject])
  t.expect(!BannerPayload.thread(thread, prompt: twoAllows, ticket: "T").actionable)
  t.expect(!BannerPayload.thread(thread, prompt: PermissionPrompt(id: "1", tool: tool, options: [once, always]), ticket: "T").actionable)
  t.expect(!BannerPayload.thread(thread, prompt: PermissionPrompt(id: "1", tool: tool, options: [always, reject]), ticket: "T").actionable)
  t.eq(BannerPayload.thread(thread, prompt: twoAllows, ticket: "T").userInfo.count, 1)

  // Duplicate or empty option ids get no buttons: Deny must never resolve to Allow Once,
  // and Allow Once must never share an id with Allow Always or another option.
  let dupCases: [[PermissionOption]] = [
    [PermissionOption(id: "same", name: "Allow", kind: "allow_once"),
     PermissionOption(id: "same", name: "Reject", kind: "reject_once")],
    [PermissionOption(id: "same", name: "Allow", kind: "allow_once"),
     PermissionOption(id: "same", name: "Always", kind: "allow_always"),
     reject],
    [once,
     PermissionOption(id: "same", name: "Always", kind: "allow_always"),
     PermissionOption(id: "same", name: "Reject", kind: "reject_once")],
    [once,
     PermissionOption(id: "same", name: "Reject", kind: "reject_once"),
     PermissionOption(id: "same", name: "Always reject", kind: "reject_always")],
    [once, reject, PermissionOption(id: once.id, name: "Other", kind: "custom")],
    [PermissionOption(id: "", name: "Allow", kind: "allow_once"), reject],
    [once, PermissionOption(id: "", name: "Reject", kind: "reject_once")],
  ]
  for opts in dupCases {
    let prompt = PermissionPrompt(id: "1", tool: tool, options: opts)
    t.expect(BannerPayload.quickAnswers(for: prompt) == nil)
    t.expect(!BannerPayload.thread(thread, prompt: prompt, ticket: "T").actionable)
    var dupTickets = BannerTickets()
    let tk = dupTickets.issue(session: sub, prompt: prompt)
    t.expect(dupTickets.redeem(session: sub, ticket: tk, optionID: opts[0].id, current: prompt) == nil)
  }

  // Malformed button payloads are refused outright: no answer, no fallback to the owning
  // thread's session, no opening anything.
  for (key, value) in [("allow", nil), ("allow", ""), ("ticket", nil), ("ticket", ""), ("session", nil),
    ("session", "not-a-uuid"), ("thread", nil), ("thread", "nope")] as [(String, String?)]
  {
    var broken = p.userInfo
    broken[key] = value
    t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: broken), .ignore)
  }
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: [:]), .ignore)
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: BannerPayload.link("https://example.com")), .ignore)

  t.eq(BannerPayload.response(action: nil, userInfo: BannerPayload.link("https://example.com/pr/1")),
    .openURL("https://example.com/pr/1"))
  t.eq(BannerPayload.response(action: nil, userInfo: BannerPayload.link("file:///etc/passwd")), .showApp)
  t.eq(BannerPayload.response(action: nil, userInfo: [:]), .showApp)

  // Tickets: a button answers only the exact prompt its banner was posted for.
  var tickets = BannerTickets()
  let first = tickets.issue(session: sub, prompt: asked)
  t.expect(tickets.redeem(session: sub, ticket: first, optionID: "a1", current: asked) == once)
  // Used up: a second press of the same banner answers nothing.
  t.expect(tickets.redeem(session: sub, ticket: first, optionID: "a1", current: asked) == nil)

  // The adapter reconnected and asks something else under the same request id and the
  // same option ids. The old banner must not approve it.
  let stale = tickets.issue(session: sub, prompt: asked)
  let other = PermissionPrompt(
    id: "42", tool: ToolInfo(id: "t2", title: "rm -rf build", kind: "execute"), options: [once, always, reject])
  t.expect(tickets.redeem(session: sub, ticket: stale, optionID: "a1", current: other) == nil)
  // ...and with a fresh banner posted for the new prompt, only the new ticket works.
  let stale2 = tickets.issue(session: sub, prompt: asked)
  let fresh = tickets.issue(session: sub, prompt: other)
  t.expect(stale2 != fresh)
  t.expect(tickets.redeem(session: sub, ticket: stale2, optionID: "a1", current: other) == nil)
  t.expect(tickets.redeem(session: sub, ticket: "guess", optionID: "a1", current: other) == nil)
  t.expect(tickets.redeem(session: thread, ticket: fresh, optionID: "a1", current: other) == nil)  // another session
  // Those stale presses left the live banner alone, and so does the notice being replayed
  // or the banner being raised again for the same prompt: it keeps its ticket.
  t.expect(tickets.isLive(session: sub, prompt: other) && !tickets.isLive(session: sub, prompt: asked))
  tickets.sync(session: sub, current: other)
  t.eq(tickets.issue(session: sub, prompt: other), fresh)
  t.expect(tickets.redeem(session: sub, ticket: fresh, optionID: "r1", current: other) == reject)
  t.expect(!tickets.isLive(session: sub, prompt: other) && tickets.isEmpty)

  // A ticket does not outlive its prompt: answered elsewhere, replaced, or the session gone.
  let a = UUID(), b = UUID(), c = UUID()
  _ = tickets.issue(session: a, prompt: asked)
  _ = tickets.issue(session: b, prompt: asked)
  _ = tickets.issue(session: c, prompt: asked)
  tickets.prune { $0 == a ? asked : $0 == b ? other : nil }
  t.expect(tickets.isLive(session: a, prompt: asked) && !tickets.isLive(session: b, prompt: asked)
    && !tickets.isLive(session: c, prompt: asked))
  tickets.sync(session: a, current: nil)
  t.expect(tickets.isEmpty)

  // Same id, same command, but the option now means "always": the kind is checked live.
  let live = tickets.issue(session: sub, prompt: asked)
  let escalated = PermissionPrompt(
    id: "42", tool: tool, options: [PermissionOption(id: "a1", name: "Always allow", kind: "allow_always"), reject])
  t.expect(tickets.redeem(session: sub, ticket: live, optionID: "a1", current: escalated) == nil)
  // Only the one-time options, even for the right prompt; nothing when no prompt is pending.
  let again = tickets.issue(session: sub, prompt: asked)
  t.expect(tickets.redeem(session: sub, ticket: again, optionID: "a2", current: asked) == nil)
  let gone = tickets.issue(session: sub, prompt: asked)
  t.expect(tickets.redeem(session: sub, ticket: gone, optionID: "a1", current: nil) == nil)
  // A new prompt for the session kills the old ticket even if no banner replaces it.
  let revoked = tickets.issue(session: sub, prompt: asked)
  tickets.sync(session: sub, current: escalated)
  t.expect(tickets.redeem(session: sub, ticket: revoked, optionID: "a1", current: asked) == nil)
  // A ticket is only ever issued for a prompt with quick answers, but check redeem alone too.
  let ambiguous = tickets.issue(session: sub, prompt: twoAllows)
  t.expect(tickets.redeem(session: sub, ticket: ambiguous, optionID: "a1", current: twoAllows) == nil)

  // A banner still being posted when its thread is opened or muted is called back.
  let generations = BannerGenerations()
  let started = generations.current("g")
  t.expect(generations.isCurrent(started, for: "g"))
  generations.invalidate("other")
  t.expect(generations.isCurrent(started, for: "g"))
  generations.invalidate("g")
  t.expect(!generations.isCurrent(started, for: "g"))
  t.expect(generations.isCurrent(generations.current("g"), for: "g"))  // later banners post again
  let group = generations.current("g")
  let parent = generations.invalidate("thread.g")
  let previousPost = generations.invalidate("thread.g.child")
  let latest = generations.invalidate("thread.g.child")
  t.expect(!generations.isCurrent(previousPost, for: "thread.g.child"), "a replacement cancels a pending post")
  t.expect(generations.isCurrent(latest, for: "thread.g.child"))
  t.expect(generations.isCurrent(parent, for: "thread.g") && generations.isCurrent(group, for: "g"),
    "a child doesn't cancel its parent's banner")
  generations.invalidate("g")
  t.expect(!generations.isCurrent(group, for: "g"))

  // A banner's postings from this run or an earlier one (numbered, or the bare identifier
  // older builds used), and never a subagent's banner filed under the same thread.
  let banner = "thread.A"
  t.eq(BannerRequestID.make(banner, sequence: 7), "thread.A#7")
  t.expect(BannerRequestID.belongs("thread.A#7", to: banner))
  t.expect(BannerRequestID.belongs("thread.A#123", to: banner))
  t.expect(BannerRequestID.belongs("thread.A", to: banner))
  t.expect(!BannerRequestID.belongs("thread.A.B#3", to: banner))
  t.expect(!BannerRequestID.belongs("thread.AB#3", to: banner))
  t.expect(BannerRequestID.belongs("thread.A.B#3", to: "thread.A.B"))
}

func notificationStateTests(_ t: T) throws {
  let now = Date(timeIntervalSince1970: 1_700_000_000)
  func snap(_ pct: Double, reset: Date? = nil, label: String = "5h") -> [UsageSnapshot] {
    [UsageSnapshot(agent: "claude", gauges: [UsageGauge(label: label, percent: pct, resetsAt: reset)])]
  }
  var u = UsageAlerts()
  t.expect(u.check(snap(89), now: now).isEmpty)
  let first = u.check(snap(92, reset: now.addingTimeInterval(3600)), now: now)
  t.eq(first.count, 1)
  t.eq(first.first?.resetsAt, now.addingTimeInterval(3600))
  t.expect(u.check(snap(95, reset: now.addingTimeInterval(3600)), now: now).isEmpty)
  t.expect(u.check(snap(80), now: now).isEmpty)  // between the thresholds: not re-armed yet
  t.expect(u.check(snap(91), now: now).isEmpty)
  t.expect(u.check([], now: now).isEmpty)  // a failed probe changes nothing
  t.expect(u.check(snap(91), now: now).isEmpty)
  t.expect(u.check(snap(74), now: now).isEmpty)
  t.eq(u.check(snap(90), now: now).count, 1)  // re-armed below 75%
  t.eq(u.check(snap(99, label: "7d"), now: now).count, 1)  // windows are independent

  // A sample whose reset time has passed is about a window that is over. It must not
  // alert on every tick (the check runs each second against the last probe's result).
  var e = UsageAlerts()
  let resetAt = now.addingTimeInterval(3600)
  t.eq(e.check(snap(93, reset: resetAt), now: now).count, 1)
  let afterReset = now.addingTimeInterval(3601)
  for tick in 0..<5 {
    let before = e
    t.expect(e.check(snap(93, reset: resetAt), now: afterReset.addingTimeInterval(Double(tick))).isEmpty)
    t.eq(e, before)  // nothing to save either
  }
  // Nor is it news on its own: a cached sample from yesterday says nothing about today.
  var cold = UsageAlerts()
  t.expect(cold.check(snap(97, reset: resetAt), now: afterReset).isEmpty)
  t.expect(cold.isEmpty)
  // The first fresh sample of the new window alerts once, and only once.
  let nextReset = resetAt.addingTimeInterval(5 * 3600)
  t.eq(e.check(snap(95, reset: nextReset), now: afterReset).count, 1)
  t.expect(e.check(snap(96, reset: nextReset), now: afterReset.addingTimeInterval(1)).isEmpty)
  // ...or re-arms quietly when the new window starts low.
  var low = UsageAlerts()
  _ = low.check(snap(93, reset: resetAt), now: now)
  t.expect(low.check(snap(4, reset: nextReset), now: afterReset).isEmpty)
  t.eq(low.check(snap(91, reset: nextReset), now: afterReset).count, 1)

  // Alerted before the reset time was known: it is filled in when learned (a change to
  // save, not a second alert), so that window ending re-arms the alert.
  var late = UsageAlerts()
  t.eq(late.check(snap(92), now: now).count, 1)
  let unknown = late
  t.expect(late.check(snap(92), now: now).isEmpty)
  t.eq(late, unknown)
  t.expect(late.check(snap(93, reset: resetAt), now: now).isEmpty)
  t.expect(late != unknown)
  let filled = late
  t.expect(late.check(snap(94, reset: resetAt.addingTimeInterval(60)), now: now).isEmpty)
  t.eq(late, filled)  // a known reset is kept
  t.eq(late.check(snap(95, reset: nextReset), now: afterReset).count, 1)
  // Learned from a sample that has dipped under the alert line (but not re-armed): the
  // reset still has to be noted, or the next window's alert would be swallowed.
  var dipped = unknown
  t.expect(dipped.check(snap(82, reset: resetAt), now: now).isEmpty)
  t.expect(dipped != unknown)
  t.eq(dipped.check(snap(94, reset: nextReset), now: afterReset).count, 1)
  // Without the reset ever being learned it stays latched until it reads low.
  var never = unknown
  t.expect(never.check(snap(95), now: afterReset).isEmpty)

  // Survives a relaunch.
  var state = NotificationState()
  _ = state.usage.check(snap(93, reset: now.addingTimeInterval(3600)), now: now)
  let a = UUID(), b = UUID()
  t.expect(state.setMuted(true, thread: a))
  t.expect(!state.setMuted(true, thread: a))
  t.expect(state.setMuted(true, thread: b))
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("ns-\(UUID()).json")
  defer { try? FileManager.default.removeItem(at: url) }
  state.save(to: url)
  t.expectPrivateFile(url)
  var loaded = NotificationState.load(from: url)
  t.eq(loaded, state)
  t.expect(loaded.usage.check(snap(94, reset: now.addingTimeInterval(3600)), now: now.addingTimeInterval(60)).isEmpty)
  // The app was closed over the reset: the new window alerts even though it never read low.
  t.eq(loaded.usage.check(snap(96, reset: now.addingTimeInterval(9 * 3600)), now: now.addingTimeInterval(2 * 3600)).count, 1)

  t.expect(loaded.isMuted(a) && loaded.isMuted(b))
  t.expect(loaded.setMuted(false, thread: a))
  t.expect(!loaded.setMuted(false, thread: a))

  // Damaged or foreign files read as empty instead of failing.
  for text in ["", "[]", "{\"muted\": 3, \"usage\": \"x\"}", "{\"muted\": [\"nope\"], \"usage\": {\"alerted\": []}}"] {
    try Data(text.utf8).write(to: url)
    t.eq(NotificationState.load(from: url), NotificationState())
  }
  try Data("{\"muted\": [\"\(a.uuidString)\"], \"future\": true}".utf8).write(to: url)
  let legacy = NotificationState.load(from: url)
  t.expect(legacy.isMuted(a) && !legacy.isManuallyUnread(a))

  // Manual unread survives persistence, merges with feed unread, and tolerates garbled JSON.
  var unreadState = NotificationState()
  t.expect(unreadState.setManuallyUnread(true, thread: a))
  t.expect(!unreadState.setManuallyUnread(true, thread: a))
  t.expect(unreadState.setManuallyUnread(true, thread: b))
  t.eq(unreadState.mergedUnread(with: []), Set([a, b]))
  let c = UUID()
  t.eq(unreadState.mergedUnread(with: [c]), Set([a, b, c]))
  unreadState.save(to: url)
  var loadedUnread = NotificationState.load(from: url)
  t.eq(loadedUnread, unreadState)
  t.expect(loadedUnread.isManuallyUnread(a) && loadedUnread.isManuallyUnread(b))
  t.expect(loadedUnread.setManuallyUnread(false, thread: a))
  t.expect(!loadedUnread.setManuallyUnread(false, thread: a))
  t.expect(!loadedUnread.isManuallyUnread(a) && loadedUnread.isManuallyUnread(b))
  t.expect(loadedUnread.clearManualUnread())
  t.expect(!loadedUnread.clearManualUnread())
  t.expect(loadedUnread.manualUnread.isEmpty)
  for text in ["{\"manualUnread\": 3}", "{\"manualUnread\": [\"nope\"]}"] {
    try Data(text.utf8).write(to: url)
    t.eq(NotificationState.load(from: url), NotificationState())
  }
  // Empty manualUnread is omitted when encoding so older files remain unchanged.
  let encodedEmpty = String(decoding: try JSONEncoder().encode(NotificationState()), as: UTF8.self)
  t.expect(!encodedEmpty.contains("manualUnread"))

  // ManualUnreadHold keeps a thread marked while it stays selected, then releases once left.
  var hold = ManualUnreadHold()
  hold.hold(b, currentChat: a)  // marking a different chat doesn't hold it
  t.expect(!hold.shouldSkipClear(for: b))
  hold.hold(a, currentChat: a)  // marking the active chat holds it
  t.expect(hold.shouldSkipClear(for: a))
  hold.sync(currentChat: a)  // palette close / window refocus while still on A
  t.expect(hold.shouldSkipClear(for: a))
  hold.sync(currentChat: b)  // user switched away to B
  t.expect(!hold.shouldSkipClear(for: a))
  hold.sync(currentChat: a)  // opening A again is no longer held
  t.expect(!hold.shouldSkipClear(for: a))
  hold.hold(a, currentChat: a)
  hold.release(a)  // explicit Mark as Read
  t.expect(!hold.shouldSkipClear(for: a))
  hold.hold(a, currentChat: a)
  hold.clear()  // Mark All Notifications Read
  t.expect(!hold.shouldSkipClear(for: a))

  // Config: the per-event switches default on and tolerate junk.
  let old = try JSONDecoder().decode(WalrusConfig.self, from: Data("{\"notifications\": false}".utf8))
  t.expect(!old.notifications && old.notifyNeedsInput && old.notifyFinished && old.notifyErrors)
  let set = try JSONDecoder().decode(
    WalrusConfig.self, from: Data("{\"notifyFinished\": false, \"notifyErrors\": \"junk\"}".utf8))
  t.expect(set.notifyNeedsInput && !set.notifyFinished && set.notifyErrors)
  let round = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(set))
  t.expect(!round.notifyFinished)

  // Two store instances sharing one file (two GUI processes): a usage update in one must
  // not overwrite a mute saved by the other, and each picks up the other's writes.
  let sharedDir = FileManager.default.temporaryDirectory.appendingPathComponent("ns-shared-\(UUID())")
  defer { try? FileManager.default.removeItem(at: sharedDir) }
  let sharedURL = sharedDir.appendingPathComponent("notification-state.json")
  let storeA = NotificationStateStore(url: sharedURL)
  let storeB = NotificationStateStore(url: sharedURL)

  let m1 = UUID(), m2 = UUID()
  let afterA = storeA.modify { $0.setMuted(true, thread: m1) }
  t.expect(afterA?.isMuted(m1) == true)
  // Store B updates usage alerts without ever having loaded m1: must preserve m1 and return it.
  let usageReset = now.addingTimeInterval(3600)
  let afterB = storeB.modify { state -> (changed: Bool, value: [UsageAlerts.Alert]) in
    let before = state.usage
    let alerts = state.usage.check(snap(93, reset: usageReset), now: now)
    return (state.usage != before, alerts)
  }
  t.eq(afterB?.value.count, 1)
  t.expect(afterB?.state.isMuted(m1) == true, "usage update in B keeps A's mute")
  // Store A checks the same usage window: sees B's recorded alert on disk, so no duplicate alert.
  let dupCheck = storeA.modify { state -> (changed: Bool, value: [UsageAlerts.Alert]) in
    let before = state.usage
    let alerts = state.usage.check(snap(94, reset: usageReset), now: now.addingTimeInterval(30))
    return (state.usage != before, alerts)
  }
  t.eq(dupCheck?.value.count, 0)
  // Store A adds another mute while Store B reloads asynchronously off the main thread.
  _ = storeA.modify { $0.setMuted(true, thread: m2) }
  final class LoadBox: @unchecked Sendable {
    var state: NotificationState?
    var offMain = false
  }
  let loadedSem = DispatchSemaphore(value: 0)
  let box = LoadBox()
  storeB.loadAsync { latest in
    box.offMain = !Thread.isMainThread
    box.state = latest
    loadedSem.signal()
  }
  t.expect(loadedSem.wait(timeout: .now() + 5) == .success)
  t.expect(box.offMain, "loadAsync runs off the main thread")
  t.expect(box.state?.isMuted(m1) == true && box.state?.isMuted(m2) == true)

  // Concurrent writes from two store instances on one file lose no updates.
  let idsA = (0..<20).map { _ in UUID() }
  let idsB = (0..<20).map { _ in UUID() }
  let group = DispatchGroup()
  for id in idsA {
    group.enter()
    storeA.modifyAsync({ state in (state.setMuted(true, thread: id), ()) }) { _ in group.leave() }
  }
  for id in idsB {
    group.enter()
    storeB.modifyAsync({ state in (state.setMuted(true, thread: id), ()) }) { _ in group.leave() }
  }
  t.expect(group.wait(timeout: .now() + 10) == .success)
  storeA.flush()
  storeB.flush()
  let merged = storeA.load()
  for id in idsA + idsB { t.expect(merged.isMuted(id), "concurrent mute survived") }
  t.expect(FileManager.default.fileExists(atPath: storeA.lockURL.path), "sibling lock file used")

  // Two processes, each checking its own copy of the samples against the file: every new
  // sample is processed under the lock, and a sample older than the one that last changed
  // a window can neither re-arm it nor raise it again.
  let orderDir = FileManager.default.temporaryDirectory.appendingPathComponent("ns-order-\(UUID())")
  defer { try? FileManager.default.removeItem(at: orderDir) }
  let orderURL = orderDir.appendingPathComponent("notification-state.json")
  let procA = NotificationStateStore(url: orderURL)
  let procB = NotificationStateStore(url: orderURL)
  let windowReset = now.addingTimeInterval(5 * 3600)
  func sample(_ pct: Double, at offset: TimeInterval?) -> [UsageSnapshot] {
    [UsageSnapshot(
      agent: "claude", gauges: [UsageGauge(label: "5h", percent: pct, resetsAt: windowReset)],
      updated: offset.map { now.addingTimeInterval($0) })]
  }
  func process(_ store: NotificationStateStore, _ snaps: [UsageSnapshot], tick: TimeInterval) -> Int? {
    store.modify { state -> (changed: Bool, value: [UsageAlerts.Alert]) in
      let before = state.usage
      let alerts = state.usage.check(snaps, now: now.addingTimeInterval(tick))
      return (state.usage != before, alerts)
    }?.value.count
  }
  t.eq(process(procA, sample(91, at: 10), tick: 11), 1)  // A latches
  t.eq(process(procB, sample(70, at: 20), tick: 21), 0)  // B's newer low sample re-arms on disk
  t.eq(process(procA, sample(92, at: 30), tick: 31), 1)  // a real second crossing alerts
  // B still holds an older sample (a cached 70% from before A's 92%): it must not re-arm.
  t.eq(process(procB, sample(70, at: 25), tick: 32), 0)
  t.eq(process(procA, sample(93, at: 40), tick: 41), 0)  // no duplicate after a stale low sample
  // Nor may an older high sample re-latch after a newer re-arm.
  t.eq(process(procB, sample(60, at: 50), tick: 51), 0)
  t.eq(process(procA, sample(95, at: 45), tick: 52), 0)  // stale high sample raises nothing
  t.eq(process(procA, sample(95, at: 60), tick: 61), 1)
  // A high reading that leaves the alert raised still moves the window's time on, so a
  // low sample taken before it (but after the alert) can't re-arm it.
  t.eq(process(procA, sample(97, at: 80), tick: 81), 0)
  t.eq(process(procB, sample(50, at: 70), tick: 82), 0)
  t.eq(process(procA, sample(98, at: 90), tick: 91), 0)  // still latched: no repeat
  // An undated sample can't be ordered against a dated one, so it changes nothing.
  let dated = procA.load()
  t.eq(process(procB, sample(10, at: nil), tick: 62), 0)
  t.eq(procA.load(), dated)
  // The ordering survives a save and load, and a file from an older build (no times) loads.
  t.eq(NotificationState.load(from: orderURL), dated)
  try Data("{\"usage\": {\"alerted\": {\"claude/5h\": 0}}}".utf8).write(to: orderURL)
  t.eq(process(procB, sample(20, at: 1), tick: 70), 0)  // any dated sample orders from here
  t.eq(process(procA, sample(96, at: 2), tick: 71), 1)
  t.eq(process(procA, sample(97, at: 1.5), tick: 72), 0)

  // Opening a store when state.json is missing or unreadable (empty thread list) keeps saved mutes.
  let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("ns-empty-\(UUID())")
  defer { try? FileManager.default.removeItem(at: emptyDir) }
  try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
  try Data("{not json".utf8).write(to: emptyDir.appendingPathComponent("state.json"))
  let emptyStateStore = Store(
    stateURL: emptyDir.appendingPathComponent("state.json"),
    threadsDir: emptyDir.appendingPathComponent("threads"))
  let emptyNotifURL = emptyDir.appendingPathComponent("notification-state.json")
  let keptMute = UUID()
  let preStore = NotificationStateStore(url: emptyNotifURL)
  t.expect(preStore.modify { $0.setMuted(true, thread: keptMute) }?.isMuted(keptMute) == true)
  let loadedAppState = emptyStateStore.load()
  t.expect(loadedAppState.threads.isEmpty)
  let reopened = NotificationStateStore(url: emptyNotifURL)
  t.expect(reopened.load().isMuted(keptMute), "mutes survive opening with an empty thread list")

  // flush() drains pending async writes so a mute saved right before quit is on disk.
  let flushMute = UUID()
  reopened.modifyAsync({ state in (state.setMuted(true, thread: flushMute), ()) })
  reopened.flush()
  t.expect(NotificationState.load(from: emptyNotifURL).isMuted(flushMute), "flush persists queued mute")

  // Write failure: save(to:) returns false, modify returns nil (never the proposed state),
  // and modifyAsync reports .failed(onDisk:) with the intact state from disk.
  let failDir = FileManager.default.temporaryDirectory.appendingPathComponent("ns-fail-\(UUID())")
  defer {
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failDir.path)
    try? FileManager.default.removeItem(at: failDir)
  }
  let failURL = failDir.appendingPathComponent("notification-state.json")
  let failStore = NotificationStateStore(url: failURL)
  let savedMute = UUID(), failedMute = UUID()
  t.expect(failStore.modify { $0.setMuted(true, thread: savedMute) }?.isMuted(savedMute) == true)

  // Save failure when target path is a directory.
  let dirTarget = failDir.appendingPathComponent("as-dir")
  try FileManager.default.createDirectory(at: dirTarget, withIntermediateDirectories: true)
  t.expect(!failStore.load().save(to: dirTarget))

  // Write failure inside the lock: make parent directory read-only so lock opens, atomic write fails.
  try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: failDir.path)
  if geteuid() != 0 {
    t.expect(!failStore.load().save(to: failURL), "read-only parent blocks atomic write")
    t.expect(failStore.modify { $0.setMuted(true, thread: failedMute) } == nil, "write failure returns nil")
    final class OutcomeBox: @unchecked Sendable {
      var failedOnDisk: NotificationState?
      var saved = false
    }
    let writeSem = DispatchSemaphore(value: 0)
    let writeBox = OutcomeBox()
    failStore.modifyAsync({ state in (state.setMuted(true, thread: failedMute), ()) }) { outcome in
      switch outcome {
      case .saved: writeBox.saved = true
      case .failed(let onDisk): writeBox.failedOnDisk = onDisk
      }
      writeSem.signal()
    }
    t.expect(writeSem.wait(timeout: .now() + 5) == .success)
    t.expect(!writeBox.saved)
    t.expect(writeBox.failedOnDisk?.isMuted(savedMute) == true && writeBox.failedOnDisk?.isMuted(failedMute) == false,
      "write failure reconciles with on-disk state")
  }
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failDir.path)

  // Lock failure: replace the lock file with a directory so open() fails with EISDIR.
  try FileManager.default.removeItem(at: failStore.lockURL)
  try FileManager.default.createDirectory(at: failStore.lockURL, withIntermediateDirectories: true)
  t.expect(failStore.modify { $0.setMuted(true, thread: failedMute) } == nil, "lock failure returns nil")
  final class LockOutcomeBox: @unchecked Sendable {
    var failedOnDisk: NotificationState?
    var saved = false
  }
  let lockSem = DispatchSemaphore(value: 0)
  let lockBox = LockOutcomeBox()
  failStore.modifyAsync({ state in (state.setMuted(true, thread: failedMute), ()) }) { outcome in
    switch outcome {
    case .saved: lockBox.saved = true
    case .failed(let onDisk): lockBox.failedOnDisk = onDisk
    }
    lockSem.signal()
  }
  t.expect(lockSem.wait(timeout: .now() + 5) == .success)
  t.expect(!lockBox.saved)
  t.expect(lockBox.failedOnDisk?.isMuted(savedMute) == true && lockBox.failedOnDisk?.isMuted(failedMute) == false,
    "lock failure reconciles with on-disk state")
}
