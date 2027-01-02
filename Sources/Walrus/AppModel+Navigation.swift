import AppKit
import SwiftUI
import WalrusCore

/// Keyboard navigation between threads: applies `ThreadNavigation`'s ordering to the live model.
extension AppModel {
  /// False while a Ramble, GitHub or the branch graph covers it (see `RootView.detail`).
  var showingWorkspace: Bool {
    openRambleID == nil && githubProject == nil && gitGraphProject == nil
      && newChatProject == nil
  }

  /// Local monitors and late focus requests still run for panes underneath an overlay.
  /// Check the current layout when the event arrives, including during a transition.
  func paneAcceptsInput(_ id: UUID) -> Bool {
    guard showingWorkspace, !showPalette, peek == nil, newThreadProject == nil,
      !codeHidesPanes, workspace.threadIDs.contains(id)
    else { return false }
    return (codeViewPane ?? workspace.zoomed ?? id) == id
  }

  /// Stop and Switch to Terminal UI affect the running agent. The chat beneath a sheet,
  /// another window or the command palette must not answer those shortcuts.
  var shortcutChat: ThreadInfo? {
    guard MainWindowFocus.shared.isKey, mainWindowHasKeyboard, mainWindow?.attachedSheet == nil,
      !showPalette, peek == nil else { return nil }
    return visibleChat
  }

  /// Threads in sidebar order, which ⌃Tab and ⌘1–9 both step through.
  var navigationThreads: [ThreadInfo] {
    if showsThreadList { return recentThreads }
    if UserDefaults.standard.bool(forKey: "sidebarAllProjects") { return allSidebarThreads }
    guard let project = activeProject else { return [] }
    return sidebarThreads(in: project)
  }

  /// Every project's open threads, newest first: the sidebar's Threads tab.
  var recentThreads: [ThreadInfo] { ThreadList.recent(threads, projects: projects) }

  /// `threads(in:)` already leaves out archived, hidden (planner, Status) and subagent threads.
  private var allSidebarThreads: [ThreadInfo] { projects.flatMap { sidebarThreads(in: $0) } }

  private func sidebarThreads(in project: Project) -> [ThreadInfo] {
    project.sidebarSections(ordered: threads(in: project), matching: "").flatMap(\.threads)
  }

  /// ⌃Tab / ⌃⇧Tab: the next / previous thread in sidebar order, wrapping.
  func cycleThread(by offset: Int) {
    guard let next = ThreadNavigation.step(from: selection, in: navigationThreads.map(\.id), by: offset)
    else { return }
    selection = next
  }

  /// Sidebar thread → its subagent blocked on a permission, which has no row of its own.
  private var waitingSubagents: [UUID: UUID] {
    var out: [UUID: UUID] = [:]
    for thread in threads where thread.isSubagent && !thread.isHidden {
      guard existingSession(thread.id)?.permission != nil,
        let owner = IslandActivity.owner(of: thread, in: threads), owner != thread.id, out[owner] == nil
      else { continue }
      out[owner] = thread.id
    }
    return out
  }

  /// Sessions with a subagent that waits on the user, which has no card or row of its own.
  var sessionsWaitingOnSubagents: Set<UUID> {
    Set(threads.lazy.filter { $0.isSubagent && !$0.isHidden && self.status(of: $0) == .needsInput }
      .compactMap { IslandActivity.owner(of: $0, in: self.threads) })
  }

  private func attentionCandidates(waiting: [UUID: UUID]) -> [ThreadNavigation.Candidate] {
    allSidebarThreads.map {
      ThreadNavigation.Candidate(
        id: $0.id, status: status(of: $0), unread: self[unread: $0.id], subagentWaiting: waiting[$0.id] != nil)
    }
  }

  /// Where ⇧⌘J walks from: the active pane, or the chat owning that terminal or browser. Nil while
  /// the active pane is out of sight, which makes it somewhere to go like any other.
  private var attentionCursor: UUID? {
    guard let active = selection, showingWorkspace, !markdownCoveredPanes.contains(active) else { return nil }
    // Behind its zoomed terminal or the markdown panel, the chat isn't in front.
    guard let owner = workspace.owner(of: active), owner != active,
      watchedPane == owner
    else { return active }
    return owner
  }

  private func nextAttention(in candidates: [ThreadNavigation.Candidate], waiting: [UUID: UUID]) -> UUID? {
    let cursor = attentionCursor
    let arrived = attentionJump.flatMap { $0.thread == cursor ? $0.reason : nil }
    // The selected thread's own subagent may be what is waiting: then the jump is to it.
    let childToOpen = cursor.flatMap { waiting[$0] }.map {
      !SubagentNavigator.shared.path.contains(.session(threadID: $0))
    }
    return ThreadNavigation.nextAttention(
      from: cursor, in: candidates, arrivedAs: arrived, currentHasMore: childToOpen == true)
  }

  /// The thread ⇧⌘J would open. Opening an unread thread marks it read, so the reason for the last
  /// jump is remembered while it stays in front: the next press continues past it, not over again.
  var nextAttentionThread: UUID? {
    let waiting = waitingSubagents
    return nextAttention(in: attentionCandidates(waiting: waiting), waiting: waiting)
  }

  /// The chat in front waits on the user, whose keyboard is in the code beside it: the jump is into
  /// its message box. Read from `focused`, which a menu item can observe.
  private var waitsBesideCode: Bool {
    guard showingCode, markdownPanelFocused, let here = attentionCursor, let thread = threadInfo(for: here) else { return false }
    return waitingSubagents[here] != nil
      || ThreadNavigation.Candidate(id: here, status: status(of: thread), unread: false).attention != nil
  }

  /// ⇧⌘J: threads waiting on a permission (or whose subagent is), then errored, then unread ones.
  func jumpToNextAttention() {
    let waiting = waitingSubagents
    let candidates = attentionCandidates(waiting: waiting)
    guard let next = nextAttention(in: candidates, waiting: waiting) else {
      // The waiting one is already on screen: put the keyboard there to answer it.
      if let here = attentionCursor, candidates.contains(where: { $0.id == here && $0.attention != nil }) {
        focusPaneContent(here)
      } else {
        NSSound.beep()
      }
      return
    }
    let reason = candidates.first { $0.id == next }?.attention
    let alreadyInFront = attentionCursor == next
    SubagentNavigator.shared.close()
    selection = next
    attentionJump = reason.map { (next, $0) }
    // Straight to the asking subagent, unless the thread's own prompt hasn't been on screen yet.
    if let child = waiting[next], alreadyInFront || existingSession(next)?.permission == nil {
      SubagentNavigator.shared.open(.session(threadID: child), owner: next)
    }
  }

  /// Another tool keeps the navigation order of the last chat list, but isn't itself that list.
  var threadsTabSelected: Bool { showsThreadList && columnTool == .chats }

  /// Always reaches Threads from another tool or a hidden column.
  func toggleThreadList() {
    guard !projects.isEmpty else { return }
    showMainWindow()
    showsThreadList = !(threadsTabSelected && columnShown)  // out of sight, it is asked for, not left
    showChats()
  }

  var threadsNeedingYou: Int {
    let waiting = sessionsWaitingOnSubagents
    return ThreadList.needingYou(threads, projects: projects) {
      waiting.contains($0.id) ? .needsInput : status(of: $0)
    }
  }

  /// The one rule behind the menu items, key monitor and palette entries (`NavigationGate`).
  /// `focus` is what has the keyboard, read live when nil. Menu items pass `.other`: they can't
  /// observe the first responder, and the key monitor keeps a text field's ⌃Tab from them.
  func canNavigate(
    _ action: NavigationKeys.Action, from source: NavigationGate.Source = .shortcut,
    focus: NavigationGate.Focus? = nil
  ) -> Bool {
    // Read first, so a menu item is re-evaluated when the keyboard moves to another window.
    let state = NavigationGate.State(
      mainWindowKey: MainWindowFocus.shared.isKey && mainWindowHasKeyboard,
      sheetAttached: mainWindow?.attachedSheet != nil, paletteOpen: showPalette, focus: focus ?? keyboardFocus)
    let kind: NavigationGate.Action = action == .attention ? .attention : .cycleThreads
    // `possible` walks every thread, so it runs only once the window state allows the action.
    return NavigationGate.allows(kind, from: source, state: state) {
      switch action {
      case .cycle(let offset):
        return ThreadNavigation.step(from: selection, in: navigationThreads.map(\.id), by: offset) != nil
      case .attention:
        return waitsBesideCode || nextAttentionThread != nil
      }
    }
  }

  /// ⌃Tab switches threads from a composer but belongs to any other editable text.
  var keyboardFocus: NavigationGate.Focus {
    guard let text = mainWindow?.firstResponder as? NSTextView, text.isEditable else { return .other }
    return text is ComposerNSTextView ? .composer : .otherText
  }
}

/// ⌃Tab / ⌃⇧Tab in a text field that isn't a composer. An enabled Next Thread menu item would take
/// the key before the field saw it, so this monitor hands exactly that key to the field.
@MainActor
enum NavigationKeys {
  private static var monitor: Any?

  static func install(_ model: AppModel) {
    guard monitor == nil, !Snapshots.isIsolatedRun else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
      guard let model, handle(event, model: model) else { return event }
      return nil
    }
  }

  enum Action: Equatable {
    case cycle(Int), attention
  }

  /// ⌃Tab forward, ⌃⇧Tab back. Free of window state so it can be checked alone.
  static func cycle(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Int? {
    guard keyCode == 48 else { return nil }
    switch modifiers.intersection([.command, .option, .control, .shift]) {
    case [.control]: return 1
    case [.control, .shift]: return -1
    default: return nil
    }
  }

  /// Acts only in the main window, with editable text other than a composer focused, and only when
  /// Next / Previous Thread would act (`canNavigate`). Everything else reaches the menu untouched.
  private static func handle(_ event: NSEvent, model: AppModel) -> Bool {
    // The cheap test first: nearly every key press fails it.
    guard let offset = cycle(keyCode: event.keyCode, modifiers: event.modifierFlags),
      let window = event.window, window === model.mainWindow,
      model.keyboardFocus == .otherText, model.canNavigate(.cycle(offset), focus: .other),
      let field = window.firstResponder
    else { return false }
    field.keyDown(with: event)
    return true
  }

  /// Checked again: AppKit may deliver the key before the item's disabled state catches up.
  static func run(_ action: Action, model: AppModel) {
    guard model.canNavigate(action, focus: .other) else { return }
    switch action {
    case .cycle(let offset): model.cycleThread(by: offset)
    case .attention: model.jumpToNextAttention()
    }
  }
}

struct ThreadNavigationCommands: View {
  let model: AppModel
  /// The scope lives only in defaults: read here so the items below follow it.
  @AppStorage("sidebarAllProjects") private var allProjects = false

  var body: some View {
    let _ = allProjects
    Button(model.threadsTabSelected ? "Project Chats" : "All Threads") { model.toggleThreadList() }
      .keyboardShortcut("k", modifiers: [.command, .shift])
      .disabled(model.projects.isEmpty)
    Divider()
    Button("Next Thread") { NavigationKeys.run(.cycle(1), model: model) }
      .keyboardShortcut(.tab, modifiers: .control)
      .disabled(!model.canNavigate(.cycle(1), focus: .other))
    Button("Previous Thread") { NavigationKeys.run(.cycle(-1), model: model) }
      .keyboardShortcut(.tab, modifiers: [.control, .shift])
      .disabled(!model.canNavigate(.cycle(-1), focus: .other))
    Button("Next Thread Needing Attention") { NavigationKeys.run(.attention, model: model) }
      .keyboardShortcut("j", modifiers: [.command, .shift])
      .disabled(!model.canNavigate(.attention))
    Divider()
  }
}
