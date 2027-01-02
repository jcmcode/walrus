import Foundation
import WalrusCore

func islandActivityTests(_ t: T) throws {
  let project = UUID()
  let now = Date(timeIntervalSince1970: 1_000)
  func thread(_ title: String) -> ThreadInfo { ThreadInfo(projectID: project, agent: "test", title: title, cwd: "/tmp") }
  let running = thread("A"), waiting = thread("B"), finished = thread("C"), starting = thread("D")
  var child = thread("E"), archived = thread("F"), hidden = thread("G"), terminal = thread("H")
  child.parentThreadID = running.id
  archived.archived = true
  hidden.isStatusAgent = true
  terminal.terminalHandoff = true
  let threads = [finished, starting, child, running, archived, hidden, waiting, terminal]
  var states: [UUID: ThreadStatus] = [finished.id: .idle, starting.id: .starting, child.id: .working,
    running.id: .working, archived.id: .working, hidden.id: .needsInput, waiting.id: .needsInput, terminal.id: .working]

  func activity(
    _ seconds: TimeInterval,
    replying: UUID? = nil,
    permArrivals: [UUID: Date] = [:],
    dismissed: Set<UUID> = [],
    showPermissionPeek: Bool = true,
    pinnedPeekID: UUID? = nil,
    suppressNewPeek: Bool = false
  ) -> IslandActivity {
    IslandActivity(
      threads: threads,
      completions: [finished.id: now],
      permissionArrivals: permArrivals,
      dismissedPeeks: dismissed,
      showPermissionPeek: showPermissionPeek,
      pinnedPeekID: pinnedPeekID,
      suppressNewPeek: suppressNewPeek,
      replyingTo: replying,
      now: now.addingTimeInterval(seconds)
    ) { states[$0] }
  }

  let busy = activity(0)
  t.eq(busy.rows.count, 5)
  t.eq(busy.rows.first?.id, waiting.id)
  t.eq(busy.rows.last?.id, finished.id)
  t.eq(IslandActivity.owner(of: child, in: threads), running.id)
  var terminalParent = running
  terminalParent.terminalHandoff = true
  t.eq(IslandActivity.owner(of: child, in: [child, terminalParent]), running.id)
  t.eq(busy.needsInput, 1)
  t.eq(busy.running, 3)
  t.eq(busy.peek, nil)
  t.eq(busy.permissionPeek, nil)
  t.expect(busy.visible(expanded: false, showWhenIdle: false))

  // Newly arrived permission triggers a temporary permission peek, suppresses completion peek,
  // can be dismissed early, and expires after permissionPeekDuration.
  let permPeeking = activity(2, permArrivals: [waiting.id: now])
  t.eq(permPeeking.permissionPeek?.id, waiting.id)
  t.eq(permPeeking.peek, nil)
  t.eq(activity(2, permArrivals: [waiting.id: now], dismissed: [waiting.id]).activePeek, nil)
  t.eq(activity(2, permArrivals: [waiting.id: now], showPermissionPeek: false).activePeek, nil)
  t.eq(activity(IslandActivity.permissionPeekDuration, permArrivals: [waiting.id: now]).activePeek, nil)

  // Hovering a permission banner pins that exact thread even past expiry and even if a
  // newer permission arrives on another thread; resolving it suppresses swapping under the cursor.
  let waiting2 = thread("J")
  var hoverStates = states
  hoverStates[waiting2.id] = .needsInput
  let pinnedPastExpiry = IslandActivity(
    threads: threads + [waiting2],
    completions: [finished.id: now.addingTimeInterval(15)],
    permissionArrivals: [waiting.id: now, waiting2.id: now.addingTimeInterval(14)],
    pinnedPeekID: waiting.id,
    replyingTo: nil,
    now: now.addingTimeInterval(15)
  ) { hoverStates[$0] }
  t.eq(pinnedPastExpiry.permissionPeek?.id, waiting.id)

  let suppressedAfterResolve = IslandActivity(
    threads: threads + [waiting2],
    completions: [:],
    permissionArrivals: [waiting2.id: now.addingTimeInterval(14)],
    suppressNewPeek: true,
    replyingTo: nil,
    now: now.addingTimeInterval(15)
  ) { hoverStates[$0] }
  t.eq(suppressedAfterResolve.activePeek, nil)

  states[waiting.id] = .working
  t.eq(activity(0).peek?.id, finished.id)
  t.eq(activity(0, dismissed: [finished.id]).peek, nil)
  states = [finished.id: .idle]
  t.expect(activity(7).visible(expanded: false, showWhenIdle: false))
  let retracted = activity(IslandActivity.peekDuration)
  t.eq(retracted.rows.map(\.id), [finished.id])
  t.expect(!retracted.visible(expanded: false, showWhenIdle: false))
  t.expect(retracted.visible(expanded: true, showWhenIdle: false))
  t.expect(retracted.visible(expanded: false, showWhenIdle: true))
  t.expect(activity(IslandActivity.recentDuration).rows.isEmpty)
  t.eq(activity(IslandActivity.recentDuration, replying: finished.id).rows.first?.phase, .ready)

  states[finished.id] = .starting
  t.eq(activity(1).peek, nil)
  t.eq(activity(1).rows.first?.phase, .starting)
  states[finished.id] = .error
  t.expect(activity(1).rows.isEmpty)
  t.eq(activity(1, replying: finished.id).rows.first?.phase, .failed)
  states[finished.id] = nil
  t.expect(activity(1).rows.isEmpty)

  for parent in [archived.id, hidden.id, child.id, UUID()] {
    child.parentThreadID = parent
    let retired = IslandActivity(threads: [archived, hidden, child], completions: [:], replyingTo: nil, now: now) { _ in .working }
    t.expect(retired.rows.isEmpty)
  }

  child.parentThreadID = running.id
  var grandchild = thread("I")
  grandchild.parentThreadID = child.id
  t.eq(IslandActivity.owner(of: grandchild, in: [running, child, grandchild]), running.id)
  // Only the grandchild has a session. It still belongs to its indexed ancestors, unless one retires.
  var index = [running.id: running, child.id: child]
  func loadedOnly() -> IslandActivity {
    IslandActivity(threads: [grandchild], completions: [:], replyingTo: nil, now: now, lookup: { index[$0] }) { _ in .working }
  }
  t.eq(loadedOnly().rows.map(\.id), [grandchild.id])
  index[child.id]?.archived = true
  t.expect(loadedOnly().rows.isEmpty)
  index[child.id]?.archived = false
  index[running.id] = nil
  t.expect(loadedOnly().rows.isEmpty)
  states = [waiting.id: .needsInput]
  t.expect(activity(500).visible(expanded: false, showWhenIdle: false))

  // Quick permission actions: only unambiguous one-time options get one-click Allow/Deny.
  let prompt = PermissionPrompt(
    id: "p1",
    tool: ToolInfo(id: "t1", title: "Run swift test\n--verbose", kind: "execute", status: "pending"),
    options: [
      PermissionOption(id: "always", name: "Allow always", kind: "allow_always"),
      PermissionOption(id: "once", name: "Allow once", kind: "allow_once"),
      PermissionOption(id: "reject", name: "Reject", kind: "reject_once"),
    ]
  )
  let actions = IslandActivity.quickActions(for: prompt)
  t.eq(actions.allow?.id, "once")
  t.eq(actions.deny?.id, "reject")

  // Persistent-only options must never be disguised as one-time Allow/Deny.
  let persistentOnly = PermissionPrompt(
    id: "p2",
    tool: nil,
    options: [
      PermissionOption(id: "always", name: "Allow always", kind: "allow_always"),
      PermissionOption(id: "never", name: "Reject always", kind: "reject_always"),
    ]
  )
  let persistentActions = IslandActivity.quickActions(for: persistentOnly)
  t.eq(persistentActions.allow, nil)
  t.eq(persistentActions.deny, nil)

  // Multiple allow_once choices are ambiguous and route to Review instead of one-click Allow.
  let multiAllow = PermissionPrompt(
    id: "p3",
    tool: nil,
    options: [
      PermissionOption(id: "a1", name: "Allow for workspace", kind: "allow_once"),
      PermissionOption(id: "a2", name: "Allow for command", kind: "allow_once"),
      PermissionOption(id: "r1", name: "Deny", kind: "reject_once"),
    ]
  )
  t.eq(IslandActivity.quickActions(for: multiAllow).allow, nil)
  t.eq(IslandActivity.quickActions(for: multiAllow).deny?.id, "r1")

  // Partitioning 4+ options keeps primary allow + primary reject visible and preserves overflow.
  let fourOptions = [
    PermissionOption(id: "a1", name: "Allow once", kind: "allow_once"),
    PermissionOption(id: "a2", name: "Allow for session", kind: "allow_always"),
    PermissionOption(id: "a3", name: "Allow always", kind: "allow_always"),
    PermissionOption(id: "r1", name: "Deny", kind: "reject_once"),
  ]
  let part = IslandActivity.partitionOptions(fourOptions, maxInline: 3)
  t.eq(part.inline.map(\.option.id), ["a1", "r1", "a2"])
  t.eq(part.overflow.map(\.id), ["a3"])

  // Colliding long labels don't produce identical inline button text.
  let colliding = [
    PermissionOption(id: "c1", name: "Allow running git push to origin", kind: "allow_once"),
    PermissionOption(id: "c2", name: "Allow running git push to upstream", kind: "allow_once"),
    PermissionOption(id: "r1", name: "Deny", kind: "reject_once"),
  ]
  let collidedPart = IslandActivity.partitionOptions(colliding, maxInline: 3)
  t.eq(Set(collidedPart.inline.map(\.label)).count, collidedPart.inline.count)
  t.eq(collidedPart.inline.count + collidedPart.overflow.count, 3)

  // Bounded live summaries stop at the current turn boundary and handle long prefixes/lines.
  t.eq(IslandActivity.permissionSummary(prompt), "Run swift test")

  // Allow sits only beside a request shown whole.
  func asking(_ input: String?, kind: String = "execute") -> PermissionPrompt {
    PermissionPrompt(id: "c", tool: ToolInfo(id: "c", title: "Tidy up", kind: kind, rawInput: input), options: [])
  }
  func detail(_ input: String?, kind: String = "execute", limit: Int = 600) -> IslandActivity.PermissionDetail {
    IslandActivity.permissionDetail(asking(input, kind: kind), threadCWD: "/tmp/a", limit: limit)
  }
  let split = detail(#"{"command":"make\n\rrm x\u202e"}"#)
  t.eq(split.text, "make ⏎ ⟨U+D⟩rm x⟨U+202E⟩")
  t.expect(!split.whole)
  t.expect(detail(#"{"command":"ls","description":"list"}"#).whole)
  t.expect(detail(#"{"command":"ls","cwd":"/tmp/a/"}"#).whole)
  t.expect(!detail(#"{"command":"ls","cwd":"/tmp/b"}"#).whole)
  t.expect(!detail(#"{"command":"ls","dangerouslyDisableSandbox":true}"#).whole)
  t.expect(!detail(#"{"command":"ls "}"#).whole)
  let cut = detail(#"{"command":"abcdefghijkl"}"#, limit: 6)
  t.eq(cut.text, "abcd … kl")
  t.expect(!cut.whole)
  let unread = detail(nil)
  t.eq(unread.text, "Tidy up")
  t.expect(!unread.whole && !unread.isCommand, "a command that can't be read isn't shown whole")
  t.expect(detail(nil, kind: "edit").whole)

  let crossTurnItems = [
    ChatItem(kind: .tool, tool: ToolInfo(id: "old", title: "Old pending tool", kind: "edit", status: "in_progress")),
    ChatItem(kind: .user, text: "New prompt"),
    ChatItem(kind: .thought, text: "Checking..."),
  ]
  t.eq(IslandActivity.liveSummary(items: crossTurnItems, permission: nil, phase: .working), "Thinking…")

  let toolItems = [
    ChatItem(kind: .tool, tool: ToolInfo(id: "1", title: "Read File.swift", kind: "read", status: "completed")),
    ChatItem(kind: .tool, tool: ToolInfo(id: "2", title: "Edit `IslandView.swift`", kind: "edit", status: "in_progress")),
  ]
  t.eq(IslandActivity.liveSummary(items: toolItems, permission: nil, phase: .working), "Edit IslandView.swift")
  let finishedItems = [ChatItem(kind: .assistant, text: "###### Done\nEverything passed.")]
  t.eq(IslandActivity.liveSummary(items: finishedItems, permission: nil, phase: .finished), "Done")
  let longPreview = IslandActivity.singleLine(String(repeating: "a", count: 200), maxLength: 20)
  t.eq(longPreview.count, 20)
  t.expect(longPreview.hasSuffix("…"))

  // Independent input scan budget stops whitespace/marker-only prefixes in O(1).
  let hugeSkippedPrefix = String(repeating: " \n`", count: 400) + "Late text"
  t.eq(IslandActivity.singleLine(hugeSkippedPrefix, maxLength: 40, maxScan: 64), "")

  // Raw ACP permission options omitting `kind` stay `"unknown"` and route to Review.
  let rawParams: JSON = [
    "options": [
      ["optionId": "session-allow", "name": "Allow for this session"],
      ["optionId": "bad-kind", "name": "Allow always", "kind": 42],
    ]
  ]
  let parsedOpts = ThreadSession.parsePermissionOptions(from: rawParams)
  t.eq(parsedOpts.map(\.kind), ["unknown", "unknown"])
  let rawPrompt = PermissionPrompt(id: "raw-1", tool: nil, options: parsedOpts)
  t.eq(IslandActivity.quickActions(for: rawPrompt).allow, nil)
  t.eq(IslandActivity.quickActions(for: rawPrompt).deny, nil)
}

func islandLayoutTests(_ t: T) throws {
  let thread = ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp")
  let now = Date()
  let live = IslandActivity(threads: [thread], completions: [:], replyingTo: nil, now: now) { _ in .working }
  let finish = IslandActivity(threads: [thread], completions: [thread.id: now], replyingTo: nil, now: now) { _ in .idle }
  let perm = IslandActivity(
    threads: [thread],
    completions: [:],
    permissionArrivals: [thread.id: now],
    replyingTo: nil,
    now: now
  ) { _ in .needsInput }
  let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
  let visible = CGRect(x: 0, y: 80, width: 1728, height: 1005)
  let left = CGRect(x: 0, y: 1085, width: 771, height: 32)
  let right = CGRect(x: 956, y: 1085, width: 772, height: 32)
  func layout(_ activity: IslandActivity, _ l: CGRect?, _ r: CGRect?, expanded: Bool = false,
    composing: Bool = false, hovered: Bool = false) -> IslandLayout
  {
    IslandLayout(screenFrame: screen, visibleFrame: visible, safeTop: 32, left: l, right: r,
      activity: activity, expanded: expanded, composing: composing, hovered: hovered)
  }

  // An odd-width camera on a Retina display puts the true anchor half a point off center.
  // Every state, including the hover, permission peek, and reply frames, must leave that same camera clear.
  for notch in [true, false] {
    let l = notch ? left : nil, r = notch ? right : nil
    let center = notch ? (left.maxX + right.minX) / 2 : visible.midX
    let top = notch ? screen.maxY : visible.maxY - 6
    let compact = layout(live, l, r)
    let hover = layout(live, l, r, hovered: true)
    let peek = layout(finish, l, r)
    let permPeek = layout(perm, l, r)
    let open = layout(live, l, r, expanded: true)
    let openPerm = layout(perm, l, r, expanded: true)
    let reply = layout(live, l, r, expanded: true, composing: true)
    for mode in [compact, hover, peek, permPeek, open, openPerm, reply] {
      t.eq(mode.frame.midX, center)
      t.eq(mode.frame.maxY, top)
      t.eq(mode.expandedWidth, open.frame.width)
      if notch {
        t.eq(mode.frame.minX + mode.notchWingWidth(at: mode.frame.width), left.maxX)
        t.eq(mode.frame.maxX - mode.notchWingWidth(at: mode.frame.width), right.minX)
        t.eq(mode.cutout, 185)
        t.eq(mode.notchWingWidth(at: mode.cutout - 1), 0)
      } else {
        t.eq(mode.notchWingWidth(at: mode.frame.width), 0)
      }
    }
    for (smaller, larger) in [(compact, hover), (hover, peek), (peek, permPeek), (permPeek, open)] {
      t.expect(larger.frame.minX < smaller.frame.minX)
      t.expect(larger.frame.maxX > smaller.frame.maxX)
      t.expect(larger.frame.minY < smaller.frame.minY)
    }
    t.eq(hover.frame.width - compact.frame.width, 14)
    t.eq(hover.frame.height - compact.frame.height, 3)
    t.eq(peek.frame.height, peek.headerHeight + IslandLayout.peekHeight)
    t.eq(permPeek.frame.height, permPeek.headerHeight + IslandLayout.permissionPeekHeight)
    t.eq(reply.frame.height, reply.headerHeight + IslandLayout.composerHeight)
    t.expect(openPerm.frame.height > open.frame.height)
    t.eq(open, layout(live, l, r, expanded: true, hovered: true))
    t.eq(open.rowsScrollable, false)
  }

  let flat = layout(live, nil, nil)
  t.eq(layout(live, right, left), flat)
  t.eq(layout(live, left, nil), flat)
  t.eq(layout(live, .zero, right), flat)

  // On flat displays the pill must also fit double-digit counts in the monospaced
  // themes. A camera display uses its fixed-width count wing for both.
  let many = (0..<12).map { _ in ThreadInfo(projectID: thread.projectID, agent: "fake", cwd: "/tmp") }
  for status in [ThreadStatus.working, .needsInput] {
    func compactActivity(_ threads: [ThreadInfo]) -> IslandActivity {
      IslandActivity(threads: threads, completions: [:], replyingTo: nil, now: now) { _ in status }
    }
    let single = compactActivity([thread]), dozen = compactActivity(many)
    let wider = layout(dozen, nil, nil).frame
    t.expect(wider.width > layout(single, nil, nil).frame.width)
    t.eq(wider.midX, flat.frame.midX)
    t.eq(layout(dozen, left, right).frame, layout(single, left, right).frame)
  }

  // Short display with 4 permission rows or 5 mixed rows budgets the scroll viewport so
  // the header and footer stay unclipped and scrolling enables automatically.
  let shortScreen = CGRect(x: 0, y: 0, width: 1280, height: 280)
  let shortVisible = CGRect(x: 0, y: 0, width: 1280, height: 255)
  let fourPerms = (0..<4).map { i in ThreadInfo(projectID: thread.projectID, agent: "fake", title: "P\(i)", cwd: "/tmp") }
  let fourPermActivity = IslandActivity(threads: fourPerms, completions: [:], replyingTo: nil, now: now) { _ in .needsInput }
  let shortLayout = IslandLayout(
    screenFrame: shortScreen, visibleFrame: shortVisible, safeTop: 0, left: nil, right: nil,
    activity: fourPermActivity, expanded: true, composing: false
  )
  t.expect(shortVisible.contains(shortLayout.frame))
  t.expect(shortLayout.rowsScrollable)
  t.eq(
    shortLayout.headerHeight + IslandLayout.bodyTopPadding + shortLayout.bodyRowsHeight + IslandLayout.footerHeight,
    shortLayout.frame.height
  )

  let fiveMixed = (0..<5).map { i in ThreadInfo(projectID: thread.projectID, agent: "fake", title: "M\(i)", cwd: "/tmp") }
  let fiveMixedActivity = IslandActivity(threads: fiveMixed, completions: [:], replyingTo: nil, now: now) { id in
    id == fiveMixed[0].id ? .needsInput : .working
  }
  let normalFive = layout(fiveMixedActivity, left, right, expanded: true)
  t.expect(normalFive.rowsScrollable)
  let shortFive = IslandLayout(
    screenFrame: shortScreen, visibleFrame: shortVisible, safeTop: 0, left: nil, right: nil,
    activity: fiveMixedActivity, expanded: true, composing: false
  )
  t.expect(shortVisible.contains(shortFive.frame))
  t.expect(shortFive.rowsScrollable)

  // Keep the island completely on screen with an off-center notch, even when the
  // remaining space on the narrower side is too small for the requested open width.
  let smallScreen = CGRect(x: -850, y: -80, width: 410, height: 140)
  let smallVisible = smallScreen.insetBy(dx: 0, dy: 8)
  let leftEdge = CGRect(x: -850, y: 32, width: 30, height: 28)
  let rightEdge = CGRect(x: -710, y: 32, width: 270, height: 28)
  let constrained = IslandLayout(screenFrame: smallScreen, visibleFrame: smallVisible, safeTop: 28,
    left: leftEdge, right: rightEdge, activity: live, expanded: true, composing: true)
  t.expect(smallScreen.contains(constrained.frame))
  t.eq(constrained.frame.minX + constrained.notchWingWidth(at: constrained.frame.width), leftEdge.maxX)
  t.eq(constrained.frame.maxX - constrained.notchWingWidth(at: constrained.frame.width), rightEdge.minX)
  t.eq(constrained.frame.minY, smallVisible.minY)
  t.eq(constrained.frame.maxY, smallScreen.maxY)

  // Multi-screen display picker behavior.
  let externalPrimary = IslandScreen(
    id: 1,
    frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
    visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415),
    safeTop: 0, left: nil, right: nil,
    isBuiltIn: false, isPrimary: true, hasPointer: true
  )
  let builtInNotch = IslandScreen(
    id: 2,
    frame: CGRect(x: -1728, y: 0, width: 1728, height: 1117),
    visibleFrame: CGRect(x: -1728, y: 0, width: 1728, height: 1085),
    safeTop: 32,
    left: CGRect(x: -1728, y: 1085, width: 771, height: 32),
    right: CGRect(x: -772, y: 1085, width: 772, height: 32),
    isBuiltIn: true, isPrimary: false, hasPointer: false
  )
  t.eq(IslandLayout.pickScreen(from: [externalPrimary, builtInNotch], mode: .auto)?.id, 2)
  t.eq(IslandLayout.pickScreen(from: [externalPrimary, builtInNotch], mode: .primary)?.id, 1)
  t.eq(IslandLayout.pickScreen(from: [externalPrimary, builtInNotch], mode: .active)?.id, 1)
  t.eq(IslandLayout.pickScreen(from: [externalPrimary], mode: .auto)?.id, 1)
  let noPointerExternal = IslandScreen(
    id: 1, frame: externalPrimary.frame, visibleFrame: externalPrimary.visibleFrame,
    safeTop: 0, left: nil, right: nil, isBuiltIn: false, isPrimary: true, hasPointer: false
  )
  t.eq(IslandLayout.pickScreen(from: [noPointerExternal, builtInNotch], mode: .active, previousID: 1)?.id, 1)

  // Panel transition state machine: ordinary resizes and hides animate (never mistaken for drift),
  // while external WindowServer shifts on an unchanged target snap cleanly back.
  let compactFrame = CGRect(x: 700, y: 1085, width: 260, height: 32)
  let expandedFrame = CGRect(x: 610, y: 800, width: 440, height: 317)
  let tuckedFrame = CGRect(x: 740, y: 1085, width: 180, height: 32)
  let driftedFrame = CGRect(x: 700, y: 1040, width: 260, height: 32)

  // Settled visible → hidden must animate (so settle() reaches orderOut).
  t.eq(
    IslandPanelAction.decide(
      entering: false, isVisible: true, wasShowing: true, visible: false,
      previousDestination: compactFrame, target: tuckedFrame, actualFrame: compactFrame,
      hasActiveLink: false, movedDisplay: false, animated: true, forceSnap: false
    ),
    .animate
  )
  // Settled compact → expanded must animate.
  t.eq(
    IslandPanelAction.decide(
      entering: false, isVisible: true, wasShowing: true, visible: true,
      previousDestination: compactFrame, target: expandedFrame, actualFrame: compactFrame,
      hasActiveLink: false, movedDisplay: false, animated: true, forceSnap: false
    ),
    .animate
  )
  // Settled unchanged target whose actual frame drifted externally must snap back.
  t.eq(
    IslandPanelAction.decide(
      entering: false, isVisible: true, wasShowing: true, visible: true,
      previousDestination: compactFrame, target: compactFrame, actualFrame: driftedFrame,
      hasActiveLink: false, movedDisplay: false, animated: true, forceSnap: false
    ),
    .snapDrift
  )
  // Settled unchanged target with matching frame is a no-op.
  t.eq(
    IslandPanelAction.decide(
      entering: false, isVisible: true, wasShowing: true, visible: true,
      previousDestination: compactFrame, target: compactFrame, actualFrame: compactFrame,
      hasActiveLink: false, movedDisplay: false, animated: true, forceSnap: false
    ),
    .noop
  )
  // Display switch or reduced motion settles immediately.
  t.eq(
    IslandPanelAction.decide(
      entering: false, isVisible: true, wasShowing: true, visible: true,
      previousDestination: compactFrame, target: expandedFrame, actualFrame: compactFrame,
      hasActiveLink: false, movedDisplay: true, animated: true, forceSnap: false
    ),
    .settleImmediately
  )
}
