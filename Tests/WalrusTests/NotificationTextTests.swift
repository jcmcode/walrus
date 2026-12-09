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
  // The request is quoted exactly as sent: no markdown stripping, no whitespace folding.
  func summary(_ title: String, kind: String? = "execute", subagent: Bool = false) -> NotificationText.PermissionSummary {
    NotificationText.permission(agent: "Codex", permission: prompt(title, kind: kind), subagent: subagent)
  }
  t.eq(summary("swift test"), .init(body: "Codex wants to run: swift test", complete: true))
  t.eq(summary("`swift test`").body, "Codex wants to run: `swift test`")
  t.eq(summary("echo `whoami`  >  **out**").body, "Codex wants to run: echo `whoami`  >  **out**")
  t.eq(summary("Run swift test"), .init(body: "Codex needs approval: Run swift test", complete: true))
  // A real command that happens to start with "run" keeps its first word.
  t.eq(summary("run tests.sh").body, "Codex wants to run: run tests.sh")
  t.eq(summary("  swift test\n"), .init(body: "Codex wants to run: swift test", complete: true))
  t.eq(summary("Edit Sources/App.swift", kind: "edit"),
    .init(body: "Codex needs approval: Edit Sources/App.swift", complete: true))
  t.eq(NotificationText.needsInput(agent: "Claude", permission: prompt("Edit Sources/App.swift", kind: "edit")),
    "Claude needs approval: Edit Sources/App.swift")
  // Several lines are never shown as one command, and never get one-click answers.
  let multi = summary("set -C\nprintf x > f", subagent: true)
  t.eq(multi, .init(body: "Codex subagent wants to run a 2-line command. Open the thread to review it.", complete: false))
  t.expect(!multi.body.contains("printf"))
  t.eq(summary("a\r\nb\nc", kind: "edit").body, "Codex needs approval for a 3-line request. Open the thread to review it.")
  // Too long to show whole: visibly cut, and not answerable from the banner.
  let longCommand = "make " + String(repeating: "target ", count: 40) + "&& rm -rf build"
  let cut = summary(longCommand)
  t.expect(!cut.complete && cut.body.hasSuffix("…") && cut.body.count <= NotificationText.bodyLimit, cut.body)
  t.expect(cut.body.hasPrefix("Codex wants to run: make target target"), cut.body)
  let fits = String(repeating: "x", count: NotificationText.bodyLimit - "Codex wants to run: ".count)
  t.expect(summary(fits).complete && summary(fits).body.count == NotificationText.bodyLimit)
  t.expect(!summary(fits + "y").complete)
  // Characters a banner draws nothing for: tabs, escapes, zero-width and direction marks.
  for hidden in ["ls\t-la", "echo a\u{1B}[2K", "rm \u{202E}fdp.exe", "git\u{200B} push"] {
    let s = summary(hidden)
    t.expect(!s.complete && s.body == "Codex wants to run a command with hidden characters. Open the thread to review it.", s.body)
  }
  // Nothing to show.
  t.eq(NotificationText.permission(agent: "Claude", permission: nil), .init(body: "Claude needs your input", complete: false))
  t.eq(summary("  "), .init(body: "Codex needs your input", complete: false))
  t.eq(NotificationText.permission(agent: "Claude", permission: PermissionPrompt(id: "1", tool: nil, options: [])).complete, false)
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
  // The flag survives a save, and a feed saved before it existed still loads.
  let round = try JSONDecoder().decode(NotificationFeed.self, from: JSONEncoder().encode(g))
  t.eq(round, g)
  let legacy = #"{"items":[{"id":"\#(UUID().uuidString)","kind":"finished","title":"t","body":"b","date":0,"read":false}]}"#
  let old = try JSONDecoder().decode(NotificationFeed.self, from: Data(legacy.utf8))
  t.eq(old.items.count, 1)
  t.expect(old.items.first?.threadEvent == nil)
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
  t.expect(!BannerPayload.thread(thread, session: sub, prompt: asked).actionable)
  t.expect(!BannerPayload.thread(thread, session: sub, prompt: asked, ticket: "").actionable)
  let p = BannerPayload.thread(thread, session: sub, prompt: asked, ticket: "T1")
  t.expect(p.actionable)
  t.expect(!p.userInfo.values.contains("a2"), "always-allow must never travel in a banner")
  t.expect(!p.userInfo.values.contains("42"), "the reusable prompt id must not travel in a banner")
  t.eq(BannerPayload.response(action: BannerPayload.allowAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, ticket: "T1", optionID: "a1"))
  t.eq(BannerPayload.response(action: BannerPayload.denyAction, userInfo: p.userInfo),
    .answer(session: sub, thread: thread, ticket: "T1", optionID: "r1"))
  t.eq(BannerPayload.response(action: nil, userInfo: p.userInfo), .open(thread))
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
  t.expect(tickets.redeem(session: sub, ticket: fresh, optionID: "r1", current: other) == reject)  // stale presses left it live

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
  tickets.revoke(session: sub)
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
