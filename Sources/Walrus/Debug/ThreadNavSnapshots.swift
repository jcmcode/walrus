import AppKit
import SwiftUI
import WalrusCore

/// Unread markers in the sidebar and the rail, plus a headless check of keyboard navigation
/// against a real `AppModel` (`WALRUS_SNAPSHOT_ONLY=ThreadNav`). Prints `PASS`/`FAIL` lines.
@MainActor
enum ThreadNavSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let p1 = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let p2 = Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk")
    func thread(_ project: Project, _ agent: String, _ title: String, age: TimeInterval) -> ThreadInfo {
      var t = ThreadInfo(projectID: project.id, agent: agent, title: title, cwd: project.path, branch: "main")
      t.updated = Date().addingTimeInterval(-age)
      t.created = t.updated
      return t
    }
    let quiet = thread(p1, "claude", "Redesign sidebar & Files panel", age: 60)
    let unread = thread(p1, "codex", "Fix ACP reconnect race on wake", age: 420)
    let waiting = thread(p1, "claude", "Migrate settings storage", age: 900)
    let errored = thread(p2, "agy", "Add streaming diff benchmarks", age: 3600)
    let unread2 = thread(p2, "claude", "Tighten retry backoff", age: 7200)

    let model = Snapshots.scratchModel("nav-snap")
    model.projects = [p1, p2]
    model.threads = [quiet, unread, waiting, errored, unread2]
    // No window here: stand in for "the main window has the keyboard", and run the hook the
    // live app runs when the active pane changes (`threadBecameVisible`).
    model.notificationPrefs.assumesKeyWindow = true
    model.selection = quiet.id
    model.threadBecameVisible()
    model.session(for: waiting, cachedItems: []).status = .needsInput
    model.session(for: errored, cachedItems: []).status = .error
    /// The feed entry `t`'s agent leaves when its turn ends.
    func postFinished(_ t: ThreadInfo) {
      model.postNotification(
        AppNotification(kind: .finished, title: t.title, body: "finished", threadID: t.id, agent: t.agent))
    }
    [unread, unread2].forEach(postFinished)

    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    // "All projects" mode, in a throwaway suite so the user's defaults are never written.
    let suite = "walrus-nav-snap-\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: suite) {
      defaults.set(true, forKey: "sidebarAllProjects")
      shots.shot("threadnav-sidebar", CGSize(width: 270, height: 420)) {
        SidebarView().defaultAppStorage(defaults)
      }
      defaults.removePersistentDomain(forName: suite)
    }
    shots.shot("threadnav-rail", CGSize(width: 120, height: 300)) {
      HStack(spacing: 0) {
        SessionRail()
        Spacer(minLength: 0)
      }
    }

    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
      Snapshots.check(ok, "threadnav \(name)\(ok ? "" : " — \(detail())")")
    }

    // Unread markers follow the feed, and a thread coming into view clears its own.
    check("unread marker set", model[unread: unread.id] && model[unread: unread2.id] && !model[unread: quiet.id])
    // Selecting is not seeing: with another window in front nothing is marked read, and
    // the window taking the keyboard back is what marks the thread then in view.
    model.notificationPrefs.assumesKeyWindow = false
    model.selection = unread.id
    model.threadBecameVisible()
    check("not read while another window is in front", model[unread: unread.id] && model.watchedThread == nil)
    model.selection = quiet.id
    model.notificationPrefs.assumesKeyWindow = true
    model.threadBecameVisible(force: true)
    check("only the visible thread is read", model[unread: unread.id] && model[unread: unread2.id])
    // A pane click goes through `activatePane`, not the selection setter.
    model.placeThread(unread.id, beside: quiet.id, edge: .trailing)
    model.selection = quiet.id
    model.threadBecameVisible()
    check("split pane keeps its dot until active", model[unread: unread.id])
    model.activatePane(unread.id)
    model.threadBecameVisible()
    check("pane click marks read", !model[unread: unread.id])
    do {
      let editable = NSTextView(frame: .zero)
      let window = Snapshots.hiddenWindow(editable, size: CGSize(width: 220, height: 60))
      defer { window.discard() }
      model.peek = .column
      check("clicks do not reach a split under the sidebar",
        !model.paneAcceptsInput(quiet.id) && !model.paneAcceptsInput(unread.id))
      check("a late terminal leaves the keyboard in the sidebar", !model.shouldFocusTerminalOnShow(in: unread.id))
      model.toggleZoom(unread.id)
      check("Esc belongs to the sidebar over a zoomed pane", !model.unzoomOnEscape(in: window))
      model.peek = nil
      check("only the zoomed pane can receive input", model.paneAcceptsInput(unread.id) && !model.paneAcceptsInput(quiet.id))
      check("an empty text field keeps Esc", window.makeFirstResponder(editable) && !model.unzoomOnEscape(in: window))
      window.makeFirstResponder(nil)
      model.showPalette = true
      check("the palette keeps Esc", !model.unzoomOnEscape(in: window))
      model.showPalette = false
      check("Esc still restores the split", model.unzoomOnEscape(in: window) && model.workspace.zoomed == nil)
      check("a late terminal in another pane cannot take focus",
        model.shouldFocusTerminalOnShow(in: unread.id) && !model.shouldFocusTerminalOnShow(in: quiet.id))
    }
    if let root = model.workspace.root {
      // A find bar in a zoomed pane gets first use of Esc even when its query is empty.
      _ = model.session(for: unread, cachedItems: [])
      _ = model.session(for: quiet, cachedItems: [])
      model.toggleZoom(unread.id)
      let (window, _) = Snapshots.mount(WorkspaceView(root: root), model, size: CGSize(width: 1000, height: 600))
      defer { window.discard() }
      let commands = TranscriptCommands.shared
      Snapshots.wait(upTo: 3, step: 0.02) { commands.controller(for: unread.id, in: window) != nil }
      let controller = commands.controller(for: unread.id, in: window)
      controller?.openFind()
      let focused = Snapshots.wait(upTo: 3, step: 0.02) { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
      if focused, let escape = Snapshots.keyDown("\u{1b}", code: 53, in: window), !model.unzoomOnEscape(in: window) {
        window.sendEvent(escape)
      }
      let closed = Snapshots.wait(upTo: 1, step: 0.02) { controller?.find.open == false }
      check("Esc closes an empty find bar before the split", focused && closed && model.workspace.zoomed == unread.id)
      if model.workspace.zoomed != nil { model.toggleZoom(unread.id) }
    }
    postFinished(unread)
    // Behind a board the thread is not on screen.
    let paneTitles = NavigationPalette.items(model: model, sidebarVisible: true) { _ in }.map(\.title)
    check("palette offers pane commands over the workspace",
      ["Focus Next Pane", "Focus Previous Pane", "Zoom Pane", "Close Pane"].allSatisfy(paneTitles.contains)
        && !paneTitles.contains("Split Right") && !paneTitles.contains { $0.hasPrefix("Focus Pane ") },
      "\(paneTitles)")
    model.githubProject = p1.id
    model.threadBecameVisible()
    check("not read behind a board", model[unread: unread.id] && model.watchedThread == nil)
    check("threads still step behind the board", model.canNavigate(.cycle(1), from: .palette))
    // Behind a board ⌘W closes the window, so the palette doesn't call it Close Pane there.
    // Focus Next Pane stays, as in the menu: it leaves the board for the pane.
    let boardTitles = NavigationPalette.items(model: model, sidebarVisible: true) { _ in }.map(\.title)
    check("palette hides close and zoom behind the board",
      !boardTitles.contains("Close Pane") && !boardTitles.contains("Zoom Pane") && boardTitles.contains("Next Thread")
        && boardTitles.contains("Focus Next Pane"))
    model.leaveBoards()
    model.threadBecameVisible()
    check("read once the board closes", !model[unread: unread.id])
    postFinished(unread)
    model.closePane(unread.id)
    model.selection = quiet.id
    model.threadBecameVisible()
    // Attention order: the permission, then the error (another project), then unread ones.
    var visited: [UUID] = []
    for _ in 0..<4 {
      guard let next = model.nextAttentionThread else { break }
      model.jumpToNextAttention()
      model.threadBecameVisible()
      visited.append(next)
      if model.selection != next { break }
    }
    check(
      "attention order", visited == [waiting.id, errored.id, unread.id, unread2.id],
      "\(visited.map { id in model.threadInfo(for: id)?.title ?? "?" })")
    check("attention switches project", model.activeProjectID == p2.id)
    check("visiting marks read", !model[unread: unread.id] && !model[unread: unread2.id] && model.notifications.unread == 0)
    // Nothing unread is left, so the queue is the permission and the error again.
    check("attention wraps", model.nextAttentionThread == waiting.id)

    // Leaving the thread a jump landed on forgets why it landed there (the next press
    // starts from the most urgent again instead of resuming a stale walk).
    check("jump remembered while in front", model.attentionJump?.thread == unread2.id)
    model.selection = quiet.id
    model.threadBecameVisible()
    model.selection = unread2.id
    model.threadBecameVisible()
    check("jump forgotten after leaving", model.attentionJump == nil)

    // Manual unread: stays marked while selected (including after palette close / refocus),
    // is visited by ⇧⌘J, and clears once the user leaves and reopens the thread.
    model.setManualUnread(true, thread: unread2.id)
    check("manual unread set on active chat", model[unread: unread2.id])
    // S2: real news arriving while held is still settled when looking at the chat.
    model.notifications.add(AppNotification(kind: .finished, title: "Done", threadID: unread2.id, threadEvent: true))
    check("news added while held", model.notifications.unreadThreadIDs.contains(unread2.id))
    model.showPalette = true
    model.threadBecameVisible()
    model.showPalette = false
    model.threadBecameVisible(force: true)
    check("manual unread survives palette close and refocus", model[unread: unread2.id])
    check("held chat still settles feed news", !model.notifications.unreadThreadIDs.contains(unread2.id))
    model.setManualUnread(true, thread: unread.id)
    check("manual unread is visited by attention", !model[unread: quiet.id] && model[unread: unread.id])
    model.selection = quiet.id
    model.threadBecameVisible()
    model.selection = unread2.id
    model.threadBecameVisible()
    check("manual unread clears after leaving and reopening", !model[unread: unread2.id])
    model.setManualUnread(false, thread: unread.id)
    check("explicit mark as read clears manual unread", !model[unread: unread.id])
    // S5: deleting a manually unread thread removes its mark from saved state.
    let doomed = thread(p1, "claude", "Delete me while unread", age: 90)
    model.threads.append(doomed)
    model.setManualUnread(true, thread: doomed.id)
    check("doomed thread marked unread", model.hasManualUnread && model.notificationPrefs.state.isManuallyUnread(doomed.id))
    model.deleteThread(doomed)
    check("deleting thread clears its manual unread mark", !model.notificationPrefs.state.isManuallyUnread(doomed.id) && !model.hasManualUnread)

    // A subagent blocked on a permission sends ⇧⌘J to its owner, and opens the subagent.
    var child = thread(p1, "codex", "Run the migration", age: 30)
    child.parentThreadID = quiet.id
    model.threads.append(child)
    let asking = model.session(for: child, cachedItems: [])
    asking.permission = PermissionPrompt(
      id: "0", tool: ToolInfo(id: "t", title: "swift test", kind: "execute"),
      options: [PermissionOption(id: "a", name: "Allow", kind: "allow_once")])
    model.selection = unread2.id
    check("owner of a waiting subagent comes first", model.nextAttentionThread == quiet.id)
    model.jumpToNextAttention()
    check("jump opens the waiting subagent",
      model.selection == quiet.id && SubagentNavigator.shared.path == [.session(threadID: child.id)]
        && SubagentNavigator.shared.ownerThreadID == quiet.id)
    SubagentNavigator.shared.close()

    // With that subagent the only thing waiting and its owner already in front, ⇧⌘J still
    // has somewhere to go: the subagent.
    let waitingSession = model.session(for: waiting, cachedItems: [])
    let erroredSession = model.session(for: errored, cachedItems: [])
    waitingSession.status = .idle
    erroredSession.status = .idle
    check("selected owner's waiting subagent is a destination",
      model.selection == quiet.id && model.nextAttentionThread == quiet.id && model.canNavigate(.attention, from: .palette))
    model.jumpToNextAttention()
    check("jump from the owner opens its subagent",
      model.selection == quiet.id && SubagentNavigator.shared.path == [.session(threadID: child.id)])
    check("nothing further once it is open", model.nextAttentionThread == nil)
    SubagentNavigator.shared.close()
    waitingSession.status = .needsInput
    erroredSession.status = .error

    // The subagent's prompt is filed under its owner, with the subagent as its source.
    model.threadBecameVisible()
    model.notifyNeedsInput(child)
    let filed = model.notifications.items.first
    check("subagent prompt filed under its owner",
      model[unread: quiet.id] && filed?.threadID == quiet.id && filed?.sessionID == child.id
        && filed?.body == "Codex subagent needs approval: swift test")
    // Seeing the subagent in the viewer sheet settles that entry, and a notice replayed
    // while it is on screen is not news.
    SubagentNavigator.shared.open(.session(threadID: child.id), owner: quiet.id)
    model.notificationPrefs.assumesViewerSheet = true
    model.threadBecameVisible()
    check("seeing the subagent in the viewer marks its entry read",
      !model[unread: quiet.id] && model.watchedSessions == [child.id] && model.watchedThread == nil)
    model.notifyNeedsInput(child)
    check("no notice for a subagent on screen", !model[unread: quiet.id])
    model.notificationPrefs.assumesViewerSheet = false
    SubagentNavigator.shared.close()
    if let filed {
      model.selection = unread2.id
      model.open(filed)
      check("feed opens the source subagent", model.selection == quiet.id
        && SubagentNavigator.shared.path == [.session(threadID: child.id)])
      model.handleBanner(action: nil, userInfo: BannerPayload.thread(unread.id, session: child.id).userInfo)
      check("unrelated session falls back to banner owner", model.selection == unread.id && SubagentNavigator.shared.path.isEmpty)
      model.handleBanner(action: nil, userInfo: BannerPayload.thread(quiet.id, session: child.id).userInfo)
      check("banner opens the source subagent", SubagentNavigator.shared.path == [.session(threadID: child.id)])
      SubagentNavigator.shared.close()
    }
    // Docked as a split pane and made active, it is watched the same way; its owner's own
    // entry is not touched by that.
    model.threadBecameVisible()
    model.notifyNeedsInput(child)
    model.selection = unread2.id
    model.threadBecameVisible()
    model.postNotification(
      AppNotification(kind: .finished, title: quiet.title, body: "finished", threadID: quiet.id, threadEvent: true))
    model.selection = quiet.id
    model.notificationPrefs.assumesKeyWindow = false
    model.placeThread(child.id, beside: quiet.id, edge: .trailing)
    model.activatePane(child.id)
    model.notificationPrefs.assumesKeyWindow = true
    model.threadBecameVisible()
    let left = model.notifications.items.filter { $0.threadID == quiet.id && !$0.read }
    check("seeing the subagent in a pane settles only its own entry",
      model.watchedSessions == [child.id] && left.count == 1 && left.first?.sessionID == nil,
      "\(left.map { "\($0.kind) \($0.sessionID?.uuidString ?? "own")" })")
    model.closePane(child.id)
    model.selection = quiet.id
    model.threadBecameVisible()

    // The command palette covers the workspace: the thread beneath it is not being watched.
    model.showPalette = true
    model.threadBecameVisible()
    model.postNotification(
      AppNotification(kind: .finished, title: quiet.title, body: "finished", threadID: quiet.id, threadEvent: true))
    model.threadBecameVisible(force: true)
    check("not read under the palette", model[unread: quiet.id] && model.watchedSessions.isEmpty)
    model.showPalette = false
    model.threadBecameVisible()
    check("read once the palette closes", !model[unread: quiet.id])

    let original = asking.permission
    check("the pending banner belongs to this subagent and owner",
      model.permissionForBanner(original, session: child.id, owner: quiet.id)
        && !model.permissionForBanner(original, session: child.id, owner: unread.id))
    asking.permission = PermissionPrompt(id: "0", tool: nil, options: [])
    check("changing the command retires a pending banner even with the same id",
      !model.permissionForBanner(original, session: child.id, owner: quiet.id))
    asking.permission = nil
    check("canceling a request while macOS checks banners keeps it silent",
      !model.permissionForBanner(original, session: child.id, owner: quiet.id))
    check("owner leaves the queue once answered", model.nextAttentionThread == waiting.id)
    let beforeReplay = model.notifications.items.map(\.id)
    model.notifyNeedsInput(child)
    check("a replayed notice for a canceled request stays silent",
      model.notifications.items.map(\.id) == beforeReplay && !model[unread: quiet.id])
    model.threads.removeAll { $0.id == child.id }

    // The host still reports the chat as it was when the turn finished.
    do {
      let late = Snapshots.scratchModel("nav-late-finish")
      late.projects = [p1]
      late.threads = [quiet]
      let session = late.session(for: quiet, cachedItems: [])
      var archived = quiet, hidden = quiet, terminal = quiet, renamed = quiet
      archived.archived = true
      hidden.isRamblePlanner = true
      terminal.terminalHandoff = true
      renamed.title = "Updated chat title"
      for index: [ThreadInfo] in [[archived], [hidden], [terminal], []] {
        late.threads = index
        session.onTurnEnd?(quiet, "end_turn")
        session.onError?(quiet, "late error")
      }
      check("late finishes and errors skip archived, hidden, terminal and deleted chats", late.notifications.items.isEmpty)
      late.threads = [renamed]
      session.onTurnEnd?(quiet, "end_turn")
      check("a late finish uses the current chat title", late.notifications.items.map(\.title) == [renamed.title])
    }

    // ⌘1–9 follow the same order as ⌃Tab and the sidebar.
    let listed = model.navigationThreads.map(\.id)
    model.selectThread(number: 2)
    check("⌘2 is the second sidebar row", listed.count > 1 && model.selection == listed[1])
    model.selectThread(number: 99)
    check("⌘9 past the end does nothing", model.selection == listed[1])

    // Shortcuts need the main window to have the keyboard; there is none here.
    check("no shortcut without the main window", !model.canNavigate(.cycle(1)) && model.canNavigate(.cycle(1), from: .palette))
    check("Stop and Terminal UI leave a chat in another window alone", model.visibleChat != nil && model.shortcutChat == nil)

    // Stepping wraps through whatever the sidebar lists.
    let order = model.navigationThreads.map(\.id)
    model.selection = order.first
    var walked: [UUID] = []
    for _ in order {
      model.cycleThread(by: 1)
      if let id = model.selection { walked.append(id) }
    }
    check("next thread wraps", order.count > 1 && walked == Array(order.dropFirst()) + [order[0]], "\(walked.count) of \(order.count)")
    model.cycleThread(by: -1)
    check("previous thread", model.selection == order.last)

    // Pane focus (⌥⌘→ / ⌥⌘←, `cyclePane`) and close, in a split of the first project:
    // quiet | (unread over waiting).
    model.selection = quiet.id
    model.placeThread(unread.id, beside: quiet.id, edge: .trailing)
    model.placeThread(waiting.id, beside: unread.id, edge: .bottom)
    model.selection = quiet.id
    model.cyclePane(by: 1)
    check("focus next pane", model.selection == unread.id)
    model.cyclePane(by: 1)
    check("focus next again", model.selection == waiting.id)
    check("composer asked to focus", model.composerFocus?.thread == waiting.id)
    model.cyclePane(by: 1)
    check("focus wraps", model.selection == quiet.id)
    model.cyclePane(by: -1)
    check("focus previous pane", model.selection == waiting.id)
    model.cyclePane(by: 1)
    // From a board, moving to a pane leaves the board (as the menu item does).
    model.githubProject = p1.id
    model.cyclePane(by: 1)
    check("focus next pane leaves the board", model.githubProject == nil && model.selection == unread.id)
    model.cyclePane(by: -1)
    // What ⌘W does to a chat pane (`performCloseCommand` needs a key window, so its pane step).
    if let active = model.workspace.active { model.closePane(active) }
    check(
      "close pane keeps the thread",
      !model.workspace.threadIDs.contains(quiet.id) && model.threadInfo(for: quiet.id)?.archived == false
        && model.workspace.threadIDs.count == 2)
    check("focus follows the closed pane", model.workspace.active.map(model.workspace.threadIDs.contains) == true
      && model.composerFocus?.thread == model.workspace.active)
    if let active = model.workspace.active { model.closePane(active) }
    if let active = model.workspace.active { model.closePane(active) }
    check("last pane stays", model.workspace.threadIDs.count == 1)

    // A chat's own terminal (⌘T): in it, the chat beside it is still the one being watched,
    // so its news isn't news; zoomed on the terminal, or under the markdown panel, it is.
    if let chat = model.workspace.active.flatMap({ model.threadInfo(for: $0) }) {
      let store = ScratchStore.shared
      let before = Set(store.entries.map(\.id))
      model.threadBecameVisible()
      model.openTerminal(beside: chat)
      let terminal = model.workspace.active
      model.threadBecameVisible()
      check("chat watched from its own terminal",
        terminal != chat.id && terminal.flatMap { model.workspace.owner(of: $0) } == chat.id
          && model.watchedSessions == [chat.id] && model.watchedThread == chat.id
          && TranscriptCommands.shared.activeThread(model) == chat.id)
      // The window's chrome stays the chat's too: otherwise its inspector and activity rail
      // leave on every click into the terminal and the shell reflows to a new width.
      check("chrome stays on the chat from its own terminal",
        model.selectedThread == nil && model.chromeThread?.id == chat.id)
      check("insert output reads the focused chat terminal",
        terminal.map { model.terminalOutputSource(for: chat).session == ScratchWindows.sessionName($0) } == true
          && model.terminalOutputTarget?.id == chat.id)
      model.notifyFinished(chat)
      check("no notice for a chat watched from its terminal", !model[unread: chat.id])
      model.togglePalette(.files)
      check("Go to File uses the focused terminal’s chat", model.paletteScope == .files
        && model.chromeThread?.id == chat.id && model.selectedThread == nil)
      model.togglePalette(.all)
      check("⌘K switches an open file palette", model.paletteScope == .all)
      model.togglePalette(.files)
      check("⌘P switches an open command palette", model.paletteScope == .files)
      model.togglePalette(.files)
      check("same palette shortcut closes", !model.showPalette)
      // ⇧⌘J walks on from the chat's own terminal exactly as from the chat itself.
      if let terminal {
        var same = true
        for reason in [ThreadNavigation.Attention.permission, .error, .unread] {
          model.attentionJump = (chat.id, reason)
          let fromTerminal = model.nextAttentionThread
          model.selection = chat.id
          let fromChat = model.nextAttentionThread
          model.selection = terminal
          if fromTerminal != fromChat { same = false }
        }
        model.attentionJump = nil
        check("attention walk continues from the chat's terminal", same && model.workspace.active == terminal)
      }
      if let terminal { model.toggleZoom(terminal) }
      model.threadBecameVisible()
      check("not watched behind its zoomed terminal",
        model.watchedSessions.isEmpty && TranscriptCommands.shared.activeThread(model) == nil)
      let zoomedTitles = Set(NavigationPalette.items(model: model, sidebarVisible: true) { _ in }.map(\.title))
      check("archive hidden behind zoomed terminal",
        model.visibleChat == nil && model.activeChat?.id == chat.id && !zoomedTitles.contains("Archive Thread"))
      // Behind its zoomed terminal the chat isn't in front: when it is the only thing
      // waiting, ⇧⌘J still goes to it.
      let chatSession = model.session(for: chat, cachedItems: [])
      let statuses = (waitingSession.status, erroredSession.status, chatSession.status)
      waitingSession.status = .idle
      erroredSession.status = .idle
      chatSession.status = .error
      check("attention reaches a chat behind its zoomed terminal",
        model.nextAttentionThread == chat.id && model.canNavigate(.attention, from: .palette))
      (waitingSession.status, erroredSession.status, chatSession.status) = statuses
      if let terminal { model.toggleZoom(terminal) }
      model.showCode()  // the terminal is in focus, so it is what is beside the code
      model.threadBecameVisible()
      check("not watched behind the code",
        model.watchedSessions.isEmpty && TranscriptCommands.shared.activeThread(model) == nil)
      model.notifyFinished(chat)
      check("news for a chat behind the code", model[unread: chat.id])
      model.hideMarkdownPanel()
      model.threadBecameVisible()
      check("read once back with the agents", !model[unread: chat.id] && model.watchedSessions == [chat.id])
      // With the chat itself in focus the panel's tab is read while it is open, else the
      // terminal beside it.
      model.cyclePane(by: 1)
      check("insert output reads the terminal beside the chat",
        model.selection == chat.id
          && terminal.map { model.terminalOutputSource(for: chat).session == ScratchWindows.sessionName($0) } == true)
      model.showTerminal = true
      check("insert output reads the open panel",
        model.terminalOutputSource(for: chat).session == model.terminalSessionName(chat))
      model.showTerminal = false
      // A terminal not on screen beside the chat is never read: behind the zoomed chat, or
      // behind the code. Then it falls back to the (closed) panel's tab.
      model.toggleZoom(chat.id)
      check("insert output skips a terminal behind the zoomed chat",
        model.terminalOutputSource(for: chat).session == model.terminalSessionName(chat))
      model.toggleZoom(chat.id)
      model.showCode()
      check("insert output skips a terminal behind the code",
        model.terminalOutputSource(for: chat).session == model.terminalSessionName(chat))
      model.hideMarkdownPanel()
      check("insert output reads the terminal beside the chat again",
        terminal.map { model.terminalOutputSource(for: chat).session == ScratchWindows.sessionName($0) } == true)
      // ⌘W on the terminal goes through its own close; the pane leaves and focus returns.
      if let terminal { model.closeScratch(terminal) }
      check("closing the terminal returns to the chat",
        model.workspace.threadIDs == [chat.id] && model.workspace.active == chat.id)
      for entry in store.entries where !before.contains(entry.id) { store.remove(entry.id) }
    } else {
      check("a chat pane is left", false)
    }

    // Opening a notification for a chat in another project that is showing code: the chat
    // comes up beside it and is seen, even if the editor filled the window.
    let selectedBefore = model.selection
    model.selection = errored.id
    model.newMarkdown()  // the other project shows code
    let otherDock = model.markdownDock
    otherDock?.expanded = true
    model.threadBecameVisible()
    check("not watched with the chat hidden", model.watchedSessions.isEmpty)
    model.selection = quiet.id
    model.threadBecameVisible()
    postFinished(errored)
    check("still unread in a project showing code", model[unread: errored.id])
    model.select(errored.id)
    check("a notification brings its chat beside the code", model.activeProjectID == p2.id
      && otherDock?.isShown == true && otherDock?.expanded == false && !model[unread: errored.id]
      && model.watchedSessions == [errored.id])
    if let otherDock { for doc in otherDock.docs { model.closeMarkdown(doc, in: otherDock) } }
    model.selection = selectedBefore
    model.threadBecameVisible()

    // The terminal must not claim the app's shortcuts before the menu sees them.
    if !TerminalShortcutCheck.run(check: { name, ok, detail in check(name, ok, detail) }) {
      print("NOTE threadnav libghostty config could not be loaded in this run")
    }

    // ⇧⌘G steps back in an open find bar only for that key press itself.
    check("find previous key",
      Snapshots.keyDown("G", code: 5, [.command, .shift]).map(TranscriptCommands.isFindPreviousKey) == true
        && Snapshots.keyDown("\r", code: 36).map(TranscriptCommands.isFindPreviousKey) == false
        && Snapshots.keyDown("g", code: 5, [.command]).map(TranscriptCommands.isFindPreviousKey) == false
        && Snapshots.keyDown("G", code: 5, [.command, .shift, .option]).map(TranscriptCommands.isFindPreviousKey) == false)

    // The one chord the event monitor still reads (⌃Tab for a text field); the rest are menu keys.
    typealias Keys = NavigationKeys
    check("keys", Keys.cycle(keyCode: 48, modifiers: [.control]) == 1
      && Keys.cycle(keyCode: 48, modifiers: [.control, .shift]) == -1
      && Keys.cycle(keyCode: 48, modifiers: [.control, .capsLock]) == 1
      && Keys.cycle(keyCode: 48, modifiers: []) == nil
      && Keys.cycle(keyCode: 48, modifiers: [.control, .command]) == nil
      && Keys.cycle(keyCode: 38, modifiers: [.command, .shift]) == nil
      && Keys.cycle(keyCode: 123, modifiers: [.command, .option]) == nil)

    // The palette lists the new commands for this state.
    model.placeThread(quiet.id, beside: model.selection ?? waiting.id, edge: .leading)
    let titles = NavigationPalette.items(model: model, sidebarVisible: true) { _ in }.map(\.title)
    let expected = [
      "Collapse Sidebar", "Next Theme", "Previous Theme", "Open Note…", "Reload Terminal Config",
      "Next Thread", "Previous Thread", "Next Thread Needing Attention", "Focus Next Pane",
      "Focus Previous Pane", "Zoom Pane", "Close Pane", "Show Code",
      "Rename Thread…", "Archive Thread", "Delete Thread…",
    ]
    let missing = expected.filter { !titles.contains($0) }
    check("palette items", missing.isEmpty && titles.contains { $0 == "All Threads" }, "missing \(missing) in \(titles)")
    check("palette ids unique", Set(NavigationPalette.items(model: model, sidebarVisible: true) { _ in }.map(\.id)).count == titles.count)

    // Bring the column back before asking the list for a field, even over a maximized editor.
    model.showFiles()
    model.sidebarVisible = false
    model.sidebarFilterRequested = true
    shots.shot("threadnav-filter-from-files", CGSize(width: 1120, height: 580), settle: 0.5) { RootView() }
    check("filter leaves Files and opens a collapsed column",
      model.columnShown && model.columnTool == .chats && !model.sidebarFilterRequested)
    model.newMarkdown()
    model.showFiles()
    func maximizeItem() -> PaletteItem? {
      NavigationPalette.items(model: model, sidebarVisible: model.columnShown) { _ in }
        .first { $0.id == "nav-maximize-editor" }
    }
    check("maximize offered only in Code", !titles.contains("Maximize Editor")
      && maximizeItem()?.title == "Maximize Editor" && maximizeItem()?.shortcut == "⇧⌘↩")
    maximizeItem()?.action()
    check("maximize hides the column", model.editorMaximized && !model.columnShown && maximizeItem()?.title == "Restore Editor")
    model.threadRenameRequest = model.selection
    shots.shot("threadnav-rename-from-files", CGSize(width: 1120, height: 580), settle: 0.5) { RootView() }
    check("rename leaves Files and opens the column over the editor",
      model.threadRenameRequest == nil && model.peek == .column && model.columnTool == .chats && model.editorMaximized)
    maximizeItem()?.action()
    check("restore closes the overlay", model.peek == nil && !model.editorMaximized)
    model.hideMarkdownPanel()
    model.showFiles()
    model.sidebarVisible = false
    // A thread gone by presentation time exercises the request without putting up an AppKit alert.
    model.threadDeleteRequest = UUID()
    shots.shot("threadnav-delete-from-files", CGSize(width: 1120, height: 580), settle: 0.5) { RootView() }
    check("delete opens the column on the chats", model.threadDeleteRequest == nil && model.columnShown && model.columnTool == .chats)

    // m3: Threads-tab filter showing archived matches, and Rambles in All Projects mode.
    var archivedOld = thread(p1, "claude", "Old migration archive", age: 1800)
    archivedOld.archived = true
    model.threads.append(archivedOld)
    model.showsThreadList = true
    let matchedArchived = ArchivedThreads.matching(model.archivedThreads, filter: "migration", projects: model.projects)
    check("threads filter matches archived thread", matchedArchived.map(\.id) == [archivedOld.id])
    shots.shot("threadnav-threads-filter-archived", CGSize(width: 280, height: 340), settle: 0.4) {
      SidebarView(initialFilter: "migration")
    }
    model.showsThreadList = false
    let ramble = Ramble(projectID: p1.id, title: "Release checklist")
    model.rambles.append(ramble)
    check("all projects has ramble", !model.rambles(in: p1.id).isEmpty)
    shots.shot("threadnav-all-projects-ramble", CGSize(width: 280, height: 420), settle: 0.4) {
      SidebarView(allProjectsOverride: true)
    }
    model.rambles.removeAll { $0.id == ramble.id }
    model.threads.removeAll { $0.id == archivedOld.id }

    // The menu shortcuts, when AppKit has built the menu this early.
    if let menu = NSApp.mainMenu {
      // M1: force SwiftUI to build the Thread menu with a selected open chat on AppModel.shared,
      // catching any menu item that reads @Environment(AppModel.self) instead of taking `model`.
      let shared = AppModel.shared
      let savedProjects = shared.projects
      let savedThreads = shared.threads
      let savedSelection = shared.selection
      let probeProject = Project(name: "probe", path: p1.path)
      let probeThread = thread(probeProject, "claude", "Menu probe chat", age: 10)
      shared.projects = [probeProject]
      shared.threads = [probeThread]
      shared.selection = probeThread.id
      Snapshots.spin(0.3)
      func collectTitles(_ m: NSMenu) -> [String] {
        m.delegate?.menuNeedsUpdate?(m)
        var titles: [String] = []
        for entry in m.items {
          titles.append(entry.title)
          if let sub = entry.submenu { titles += collectTitles(sub) }
        }
        return titles
      }
      let titles = collectTitles(menu)
      let unreadBuilt = titles.contains("Mark as Unread") || titles.contains("Mark as Read")
      let unreadDetail = "visibleChat=\(shared.visibleChat?.title ?? "nil") items=\(titles.filter { !$0.isEmpty }.prefix(40))"
      shared.selection = savedSelection
      shared.threads = savedThreads
      shared.projects = savedProjects
      Snapshots.spin(0.1)
      check("menu builds ThreadUnreadMenuItem with selected chat", unreadBuilt, unreadDetail)

      func item(_ title: String, in menu: NSMenu) -> NSMenuItem? {
        for entry in menu.items {
          if entry.title == title { return entry }
          if let found = entry.submenu.flatMap({ item(title, in: $0) }) { return found }
        }
        return nil
      }
      let wanted: [(String, String, NSEvent.ModifierFlags)] = [
        ("Next Thread", "\t", [.control]), ("Previous Thread", "\t", [.control, .shift]),
        ("Next Thread Needing Attention", "j", [.command, .shift]),
        ("Close", "w", [.command]),
        ("Focus Next Pane", String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .option]),
        ("Focus Previous Pane", String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option]),
        ("Show Code", "m", [.command, .shift]),
        ("Toggle Files", "e", [.command, .shift]),
        ("Toggle Source Control", "g", [.control, .shift]),
        ("All Threads", "k", [.command, .shift]),
        ("Toggle Terminal Panel", "j", [.command]),
        ("Previous Prompt", String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command, .control]),
        ("Filter Threads", "f", [.command, .shift]),
        ("Collapse Sidebar", "s", [.command, .control]),
      ]
      for (title, key, modifiers) in wanted {
        guard let found = item(title, in: menu) else {
          print("NOTE threadnav menu “\(title)” not built yet")
          continue
        }
        let held = found.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
        check("menu \(title)", found.keyEquivalent.lowercased() == key && held == modifiers,
              "key \(found.keyEquivalent.unicodeScalars.map(\.value)) mods \(held.rawValue)")
      }
      check("menu All Threads", item("All Threads", in: menu) != nil)
      // One command per key: the directional pane items and ⇧⌘W Close Pane are gone.
      let gone = ["Close Pane", "Focus Pane Left", "Focus Pane Right", "Focus Pane Up", "Focus Pane Down"]
        .filter { item($0, in: menu) != nil }
      check("menu has no second pane commands", gone.isEmpty, "\(gone)")
      var byKey: [String: [String]] = [:]
      func collect(_ menu: NSMenu) {
        for entry in menu.items {
          if let submenu = entry.submenu { collect(submenu) }
          // Alternates count too: AppKit marks an item as the alternate of the one before it
          // when only the modifiers differ, which hid a ⌥⌘N clash between two File items.
          guard !entry.keyEquivalent.isEmpty else { continue }
          let held = entry.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
          // An uppercase letter means Shift, as AppKit reads it.
          let shifted = entry.keyEquivalent != entry.keyEquivalent.lowercased()
          let mods = shifted ? held.union(.shift) : held
          byKey["\(mods.rawValue):\(entry.keyEquivalent.lowercased())", default: []].append(entry.title)
        }
      }
      collect(menu)
      let clashes = byKey.values.filter { $0.count > 1 }.map { $0.joined(separator: " = ") }.sorted()
      check("menu shortcuts are unique", clashes.isEmpty, "\(clashes)")
    } else {
      print("NOTE threadnav main menu not available in this run")
    }
  }
}
