import AppKit
import SwiftUI
import WalrusCore

/// Keyboard navigation between threads: stepping through them and jumping to the one that
/// needs the user. The ordering rules live in `ThreadNavigation`; this applies them to the
/// live model. Moving between split panes (⌥⌘←/→) and closing one (⌘W) are
/// `AppModel.cyclePane` and `performCloseCommand`.
extension AppModel {
  /// The panes are what the main window shows: not a Ramble, GitHub or
  /// the branch graph, each of which replaces the workspace (see `RootView.detail`).
  var showingWorkspace: Bool {
    openRambleID == nil && githubProject == nil && gitGraphProject == nil
      && newChatProject == nil
  }

  /// Threads in the order the sidebar lists them (groups keep their members together):
  /// the active project's, every project's when the sidebar shows all projects, or the
  /// Threads tab's, newest first. ⌃Tab
  /// and ⌘1–9 (`selectThread(number:)`) both read this.
  var navigationThreads: [ThreadInfo] {
    if showsThreadList { return recentThreads }
    if UserDefaults.standard.bool(forKey: "sidebarAllProjects") { return allSidebarThreads }
    guard let project = activeProject else { return [] }
    return sidebarThreads(in: project)
  }

  /// Every project's open threads, newest first: the sidebar's Threads tab.
  var recentThreads: [ThreadInfo] { ThreadList.recent(threads, projects: projects) }

  /// Every project's sidebar threads. `threads(in:)` already leaves out archived, hidden
  /// (planner, Status) and subagent threads.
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

  /// Sidebar thread → one of its subagents that is blocked on a permission. A subagent has
  /// no row of its own, so its owner is where the user is sent.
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

  /// Sessions with a subagent that waits on the user. A subagent has no card or row, so its
  /// owner is what needs them.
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

  /// Where ⇧⌘J walks from: the active pane, or the chat it belongs to when it is that chat's
  /// own terminal or browser beside it (as `WorkspaceLayout.watchedPane` reads it), so
  /// focusing the chat's terminal after a jump doesn't restart the walk. Nil while the active
  /// pane is out of sight (behind the editor, a board or a new chat): the user isn't at it, so
  /// it is somewhere to go like any other.
  private var attentionCursor: UUID? {
    guard let active = selection, showingWorkspace, !markdownCoveredPanes.contains(active) else { return nil }
    // Only an owner actually in view: behind its zoomed terminal (or under the markdown
    // panel) the chat isn't in front, so jumping to it is not "already there".
    guard let owner = workspace.owner(of: active), owner != active,
      watchedPane == owner
    else { return active }
    return owner
  }

  private func nextAttention(in candidates: [ThreadNavigation.Candidate], waiting: [UUID: UUID]) -> UUID? {
    let cursor = attentionCursor
    let arrived = attentionJump.flatMap { $0.thread == cursor ? $0.reason : nil }
    // The selected thread's own subagent may be what is waiting, with the thread itself
    // already in front: then the jump is to that subagent, not to "nowhere".
    let childToOpen = cursor.flatMap { waiting[$0] }.map {
      !SubagentNavigator.shared.path.contains(.session(threadID: $0))
    }
    return ThreadNavigation.nextAttention(
      from: cursor, in: candidates, arrivedAs: arrived, currentHasMore: childToOpen == true)
  }

  /// The thread ⇧⌘J would open, or nil when nothing else is waiting. Opening an unread
  /// thread marks it read, so the reason for the last jump is remembered while that thread
  /// stays in front (`threadBecameVisible` forgets it once another thread is): the next
  /// press continues past it rather than starting over.
  var nextAttentionThread: UUID? {
    let waiting = waitingSubagents
    return nextAttention(in: attentionCandidates(waiting: waiting), waiting: waiting)
  }

  /// The chat in front waits on the user, whose keyboard is in the code beside it: the jump is
  /// then into its message box. Read from `focused`, which a menu item can observe.
  private var waitsBesideCode: Bool {
    guard showingCode, markdownPanelFocused, let here = attentionCursor, let thread = threadInfo(for: here) else { return false }
    return waitingSubagents[here] != nil
      || ThreadNavigation.Candidate(id: here, status: status(of: thread), unread: false).attention != nil
  }

  /// ⇧⌘J: the next thread waiting on a permission (its own or a subagent's), then errored
  /// ones, then unread ones, in any project. Always looks across projects: what needs you
  /// is rarely in the one on screen.
  func jumpToNextAttention() {
    let waiting = waitingSubagents
    let candidates = attentionCandidates(waiting: waiting)
    guard let next = nextAttention(in: candidates, waiting: waiting) else {
      // The one that waits is on screen already: put the keyboard there to answer it.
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
    // Go straight to the subagent that is asking, as the island does, rather than leave
    // the user to find it. The thread's own prompt comes first, unless the thread was
    // already in front (then its prompt is on screen and the subagent is what is left).
    if let child = waiting[next], alreadyInFront || existingSession(next)?.permission == nil {
      SubagentNavigator.shared.open(.session(threadID: child), owner: next)
    }
  }

  /// Another tool keeps the navigation order of the last chat list, but isn't itself that list.
  var threadsTabSelected: Bool { showsThreadList && columnTool == .chats }

  /// ⇧⌘K always reaches Threads from another tool or a hidden column, even when Threads was the
  /// last chat list.
  func toggleThreadList() {
    guard !projects.isEmpty else { return }
    showMainWindow()
    showsThreadList = !(threadsTabSelected && columnShown)  // out of sight, it is asked for, not left
    showChats()
  }

  /// Threads that wait for the user, as the chat list's badge counts them.
  var threadsNeedingYou: Int {
    let waiting = sessionsWaitingOnSubagents
    return ThreadList.needingYou(threads, projects: projects) {
      waiting.contains($0.id) ? .needsInput : status(of: $0)
    }
  }

  /// Whether a thread navigation action may run right now: the one rule behind the menu
  /// items, the key monitor and the palette entries (`NavigationGate`). From a shortcut that
  /// means the main window has the keyboard with no sheet or palette over it; from anywhere
  /// it means the action would do something.
  ///
  /// `focus` is what has the keyboard, read live when nil. The menu items pass `.other`:
  /// they can't observe the first responder (so would go stale), and they never receive
  /// ⌃Tab from a text field anyway, because the key monitor hands that to the field first.
  func canNavigate(
    _ action: NavigationKeys.Action, from source: NavigationGate.Source = .shortcut,
    focus: NavigationGate.Focus? = nil
  ) -> Bool {
    // The window state is read first, and through `MainWindowFocus`, so a menu item that
    // asks is re-evaluated when the keyboard moves to another window.
    let state = NavigationGate.State(
      mainWindowKey: MainWindowFocus.shared.isKey && mainWindowHasKeyboard,
      sheetAttached: mainWindow?.attachedSheet != nil, paletteOpen: showPalette, focus: focus ?? keyboardFocus)
    let kind: NavigationGate.Action = action == .attention ? .attention : .cycleThreads
    // `possible` walks every thread (twice for attention), so it runs only once the window
    // state alone would allow the action.
    return NavigationGate.allows(kind, from: source, state: state) {
      switch action {
      case .cycle(let offset):
        return ThreadNavigation.step(from: selection, in: navigationThreads.map(\.id), by: offset) != nil
      case .attention:
        return waitsBesideCode || nextAttentionThread != nil
      }
    }
  }

  /// What is being typed into in the main window. ⌃Tab switches threads from a composer
  /// (the main use of the key) but belongs to any other editable text: an inline rename
  /// field, a find field, the sidebar filter, a note.
  var keyboardFocus: NavigationGate.Focus {
    guard let text = mainWindow?.firstResponder as? NSTextView, text.isEditable else { return .other }
    return text is ComposerNSTextView ? .composer : .otherText
  }
}

/// ⌃Tab / ⌃⇧Tab in a text field that isn't a composer.
///
/// The shortcuts themselves are plain menu items (Thread › Next Thread…): the generated
/// Ghostty config unbinds every chord the app uses (`TerminalThemeConfig.appShortcutUnbinds`),
/// so a focused terminal no longer claims them first. What a menu item can't do is stand
/// aside: ⌃Tab in an inline rename field, a find field or the sidebar filter belongs to the
/// field, but the enabled Next Thread item would take the key equivalent before the field
/// saw the key. This monitor hands exactly that key to the field.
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

  /// A thread navigation command, as its menu item and palette entry name it.
  enum Action: Equatable {
    case cycle(Int), attention
  }

  /// The thread step a key chord asks for (⌃Tab forward, ⌃⇧Tab back), apart from any window
  /// state so it can be checked on its own.
  static func cycle(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Int? {
    guard keyCode == 48 else { return nil }
    switch modifiers.intersection([.command, .option, .control, .shift]) {
    case [.control]: return 1
    case [.control, .shift]: return -1
    default: return nil
    }
  }

  /// Only in the main window, with an editable text other than a composer holding the
  /// keyboard, and only when Next / Previous Thread would otherwise act (`canNavigate`):
  /// then the field gets the key directly. Everything else is not touched and reaches the
  /// menu as usual.
  private static func handle(_ event: NSEvent, model: AppModel) -> Bool {
    // The chord first: it is the cheap test, and nearly every key press fails it.
    guard let offset = cycle(keyCode: event.keyCode, modifiers: event.modifierFlags),
      let window = event.window, window === model.mainWindow,
      model.keyboardFocus == .otherText, model.canNavigate(.cycle(offset), focus: .other),
      let field = window.firstResponder
    else { return false }
    field.keyDown(with: event)
    return true
  }

  /// A menu item's action. Checked again here: the item's disabled state follows the
  /// model, but AppKit may still deliver its key equivalent before the menu has caught up.
  static func run(_ action: Action, model: AppModel) {
    guard model.canNavigate(action, focus: .other) else { return }
    switch action {
    case .cycle(let offset): model.cycleThread(by: offset)
    case .attention: model.jumpToNextAttention()
    }
  }
}

/// Thread menu: the sidebar's thread list and the thread-stepping commands.
struct ThreadNavigationCommands: View {
  let model: AppModel
  /// Which threads there are to step through depends on the sidebar's scope, which only
  /// lives in defaults: read here so the items below are enabled again when it changes.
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
