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

  // Needs input names the permission.
  func prompt(_ title: String, kind: String?) -> PermissionPrompt {
    PermissionPrompt(id: "7", tool: ToolInfo(id: "t", title: title, kind: kind), options: [])
  }
  t.eq(NotificationText.needsInput(agent: "Codex", permission: prompt("`swift test`", kind: "execute")),
    "Codex wants to run `swift test`")
  t.eq(NotificationText.needsInput(agent: "Codex", permission: prompt("Run swift test", kind: "execute")),
    "Codex wants to run `swift test`")
  t.eq(NotificationText.needsInput(agent: "Claude", permission: prompt("Edit Sources/App.swift", kind: "edit")),
    "Claude needs approval: Edit Sources/App.swift")
  t.eq(NotificationText.needsInput(agent: "Codex", permission: prompt("ls\n-la", kind: "execute"), subagent: true),
    "Codex subagent wants to run `ls -la`")
  t.eq(NotificationText.needsInput(agent: "Claude", permission: nil), "Claude needs your input")
  t.eq(NotificationText.needsInput(agent: "Claude", permission: prompt("  ", kind: "execute")), "Claude needs your input")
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

  // Feed: a thread's varied bodies fold into one unread entry per kind.
  var f = NotificationFeed()
  let th = UUID()
  for i in 0..<20 {
    f.add(AppNotification(kind: .needsInput, title: "t", body: "wants to run `cmd \(i)`", threadID: th))
    f.add(AppNotification(kind: .finished, title: "t", body: "Claude: result \(i)", threadID: th))
  }
  t.eq(f.items.count, 2)
  t.eq(f.items.first?.body, "Claude: result 19")
  f.add(AppNotification(kind: .finished, title: "other", body: "x", threadID: UUID()))
  t.eq(f.items.count, 3)
  f.markRead(thread: th)
  f.add(AppNotification(kind: .finished, title: "t", body: "Claude: after reading", threadID: th))
  t.eq(f.items.count, 4)  // a read entry is history; the new event is its own
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI failing", url: "u"))
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI passing", url: "u"))
  f.add(AppNotification(kind: .ci, title: "#1", body: "CI passing", url: "u"))
  t.eq(f.items.count, 6)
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
  // A button press on a banner that carries no prompt can only open the thread.
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: plain.userInfo), .open(thread))

  let p = BannerPayload.thread(thread, session: sub, prompt: PermissionPrompt(id: "42", tool: tool, options: [once, always, reject]))
  t.expect(p.actionable)
  t.expect(!p.userInfo.values.contains("a2"), "always-allow must never travel in a banner")
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, promptID: "42", optionID: "a1"))
  t.eq(BannerPayload.response(action: BannerPayload.denyAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, promptID: "42", optionID: "r1"))
  t.eq(BannerPayload.response(action: nil, userInfo: p.userInfo), .open(thread))
  t.eq(BannerPayload.response(action: "something.else", userInfo: p.userInfo), .open(thread))

  // Ambiguous or one-sided prompts get no buttons.
  let twoAllows = PermissionPrompt(id: "1", tool: tool, options: [once, PermissionOption(id: "a3", name: "Allow edits", kind: "allow_once"), reject])
  t.expect(!BannerPayload.thread(thread, prompt: twoAllows).actionable)
  t.expect(!BannerPayload.thread(thread, prompt: PermissionPrompt(id: "1", tool: tool, options: [once, always])).actionable)
  t.expect(!BannerPayload.thread(thread, prompt: PermissionPrompt(id: "1", tool: tool, options: [always, reject])).actionable)
  t.eq(BannerPayload.thread(thread, prompt: twoAllows).userInfo.count, 1)

  // A payload with a prompt id but no option id never answers.
  var broken = p.userInfo
  broken["allow"] = nil
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: broken), .open(thread))

  t.eq(BannerPayload.response(action: nil, userInfo: BannerPayload.link("https://example.com/pr/1")),
    .openURL("https://example.com/pr/1"))
  t.eq(BannerPayload.response(action: nil, userInfo: BannerPayload.link("file:///etc/passwd")), .showApp)
  t.eq(BannerPayload.response(action: nil, userInfo: [:]), .showApp)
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
  var loaded = NotificationState.load(from: url)
  t.eq(loaded, state)
  t.expect(loaded.usage.check(snap(94, reset: now.addingTimeInterval(3600)), now: now.addingTimeInterval(60)).isEmpty)
  // The app was closed over the reset: the new window alerts even though it never read low.
  t.eq(loaded.usage.check(snap(96, reset: now.addingTimeInterval(9 * 3600)), now: now.addingTimeInterval(2 * 3600)).count, 1)

  t.expect(loaded.isMuted(a) && loaded.isMuted(b))
  t.expect(loaded.prune(keeping: [a]))
  t.expect(!loaded.prune(keeping: [a]))
  t.expect(loaded.isMuted(a) && !loaded.isMuted(b))
  t.expect(loaded.setMuted(false, thread: a))
  t.expect(!loaded.setMuted(false, thread: a))

  // Damaged or foreign files read as empty instead of failing.
  for text in ["", "[]", "{\"muted\": 3, \"usage\": \"x\"}", "{\"muted\": [\"nope\"], \"usage\": {\"alerted\": []}}"] {
    try Data(text.utf8).write(to: url)
    t.eq(NotificationState.load(from: url), NotificationState())
  }
  try Data("{\"muted\": [\"\(a.uuidString)\"], \"future\": true}".utf8).write(to: url)
  t.expect(NotificationState.load(from: url).isMuted(a))

  // Config: the per-event switches default on and tolerate junk.
  let old = try JSONDecoder().decode(WalrusConfig.self, from: Data("{\"notifications\": false}".utf8))
  t.expect(!old.notifications && old.notifyNeedsInput && old.notifyFinished && old.notifyErrors)
  let set = try JSONDecoder().decode(
    WalrusConfig.self, from: Data("{\"notifyFinished\": false, \"notifyErrors\": \"junk\"}".utf8))
  t.expect(set.notifyNeedsInput && !set.notifyFinished && set.notifyErrors)
  let round = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(set))
  t.expect(!round.notifyFinished)
}
