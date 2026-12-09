import AppKit
import SwiftUI
import WalrusCore

/// Keyboard navigation: stepping through threads, jumping to the one that needs the user,
/// and moving between split panes. The ordering rules live in `ThreadNavigation` and
/// `WorkspaceLayout.neighbor(of:toward:)`; this applies them to the live model.
extension AppModel {
  /// The panes are what the main window shows: not the Session Board, a Ramble, GitHub or
  /// the branch graph, each of which replaces the workspace (see `RootView.detail`).
  var showingWorkspace: Bool {
    kanbanProject == nil && openRambleID == nil && githubProject == nil && gitGraphProject == nil
  }

  /// Threads in the order the sidebar lists them (groups keep their members together):
  /// the active project's, or every project's when the sidebar shows all projects. ⌃Tab
  /// and ⌘1–9 (`selectThread(number:)`) both read this.
  var navigationThreads: [ThreadInfo] {
    if UserDefaults.standard.bool(forKey: "sidebarAllProjects") { return allSidebarThreads }
    guard let project = activeProject else { return [] }
    return sidebarThreads(in: project)
  }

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

  private func attentionCandidates(waiting: [UUID: UUID]) -> [ThreadNavigation.Candidate] {
    allSidebarThreads.map {
      ThreadNavigation.Candidate(
        id: $0.id, status: status(of: $0), unread: self[unread: $0.id], subagentWaiting: waiting[$0.id] != nil)
    }
  }

  private func nextAttention(in candidates: [ThreadNavigation.Candidate], waiting: [UUID: UUID]) -> UUID? {
    let arrived = attentionJump.flatMap { $0.thread == selection ? $0.reason : nil }
    // The selected thread's own subagent may be what is waiting, with the thread itself
    // already in front: then the jump is to that subagent, not to "nowhere".
    let childToOpen = selection.flatMap { waiting[$0] }.map {
      !SubagentNavigator.shared.path.contains(.session(threadID: $0))
    }
    return ThreadNavigation.nextAttention(
      from: selection, in: candidates, arrivedAs: arrived, currentHasMore: childToOpen == true)
  }

  /// The thread ⇧⌘J would open, or nil when nothing else is waiting. Opening an unread
  /// thread marks it read, so the reason for the last jump is remembered while that thread
  /// stays in front (`threadBecameVisible` forgets it once another thread is): the next
  /// press continues past it rather than starting over.
  var nextAttentionThread: UUID? {
    let waiting = waitingSubagents
    return nextAttention(in: attentionCandidates(waiting: waiting), waiting: waiting)
  }

  /// ⇧⌘J: the next thread waiting on a permission (its own or a subagent's), then errored
  /// ones, then unread ones, in any project. Always looks across projects: what needs you
  /// is rarely in the one on screen.
  func jumpToNextAttention() {
    let waiting = waitingSubagents
    let candidates = attentionCandidates(waiting: waiting)
    guard let next = nextAttention(in: candidates, waiting: waiting) else {
      NSSound.beep()
      return
    }
    let reason = candidates.first { $0.id == next }?.attention
    let alreadyInFront = selection == next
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

  /// ⌥⌘arrows: make the pane beside the active one active and give it the keyboard.
  func focusPane(toward edge: PaneEdge) {
    guard showingWorkspace, let current = workspace.active,
      let next = workspace.neighbor(of: current, toward: edge)
    else { return }
    activatePane(next)
    giveKeyboard(to: next)
  }

  /// Whether ⌥⌘arrow has somewhere to go. Not while another view covers the panes.
  func canFocusPane(toward edge: PaneEdge) -> Bool {
    showingWorkspace && workspace.active.flatMap { workspace.neighbor(of: $0, toward: edge) } != nil
  }

  /// Move first responder into a pane: a chat's composer, a terminal's surface, a browser's
  /// page. Without this the pane would look active while typing still went to the old one.
  private func giveKeyboard(to id: UUID) {
    if let thread = threadInfo(for: id) {
      if existingSession(id)?.handedOff == true,
        let terminal = TerminalCache.shared.states[OpenInTerminal.sessionName(thread)]
      {
        terminal.requestFocus()
      } else {
        focusComposer(id)
      }
    } else if ScratchStore.shared.entry(id)?.item.isTerminal == true,
      let terminal = TerminalCache.shared.states[ScratchWindows.sessionName(id)]
    {
      terminal.requestFocus()
    } else if let page = browsers.page(pane: id), let window = page.webView.window {
      window.makeFirstResponder(page.webView)
    } else {
      // A note, or a pane still loading: at least take the keyboard away from the old pane.
      mainWindow?.makeFirstResponder(nil)
    }
  }

  /// ⇧⌘W closes the active pane when another stays on screen. A thread keeps running and
  /// stays in the sidebar; a browser pane is hidden and keeps its page. Terminals and notes
  /// are left alone: closing their pane ends them, which their own close button confirms.
  /// Never while the Session Board or another view covers the panes: the layout behind it
  /// is not something the user can see changing.
  var canCloseActivePane: Bool {
    guard showingWorkspace, let id = workspace.active, workspace.threadIDs.count > 1 else { return false }
    return threadInfo(for: id) != nil || browsers.page(pane: id) != nil
  }

  func closeActivePane() {
    guard canCloseActivePane, let id = workspace.active else { return }
    if threadInfo(for: id) != nil {
      closePane(id)
    } else {
      removeFromWorkspace(id)
    }
    if let next = workspace.active { giveKeyboard(to: next) }
  }

  /// Session Board for the project New Thread would use; again to go back to the workspace.
  func toggleSessionBoard() {
    if kanbanProject != nil {
      kanbanProject = nil
    } else if let project = newThreadTarget {
      showMainWindow()
      openKanban(project)
    }
  }

  /// Whether a navigation action may run right now: the one rule behind the key monitor,
  /// the menu items and the palette entries (`NavigationGate`). From a shortcut that means
  /// the main window has the keyboard with no sheet or palette over it; from anywhere it
  /// means the action would do something, and for pane actions that the panes are showing.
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
      sheetAttached: mainWindow?.attachedSheet != nil, paletteOpen: showPalette,
      workspaceShowing: showingWorkspace, focus: focus ?? keyboardFocus)
    let possible: Bool
    let kind: NavigationGate.Action
    switch action {
    case .cycle(let offset):
      kind = .cycleThreads
      possible = ThreadNavigation.step(from: selection, in: navigationThreads.map(\.id), by: offset) != nil
    case .attention:
      kind = .attention
      possible = nextAttentionThread != nil
    case .focus(let edge):
      kind = .pane
      possible = canFocusPane(toward: edge)
    case .closePane:
      kind = .pane
      possible = canCloseActivePane
    }
    return NavigationGate.allows(kind, possible: possible, from: source, state: state)
  }

  /// What is being typed into in the main window. ⌃Tab switches threads from a composer
  /// (the main use of the key) but belongs to any other editable text: an inline rename
  /// field, a find field, the sidebar filter, a note.
  var keyboardFocus: NavigationGate.Focus {
    guard let text = mainWindow?.firstResponder as? NSTextView, text.isEditable else { return .other }
    return text is ComposerNSTextView ? .composer : .otherText
  }
}

/// Navigation shortcuts are handled before the responder chain sees the key.
///
/// The menu items carry the same shortcuts, but a focused terminal gets the key first:
/// libghostty's view claims every key its config binds (`performKeyEquivalent`), and its
/// defaults bind ⌃Tab, ⌃⇧Tab, ⌥⌘arrows, ⇧⌘W and ⇧⌘J to tab and split actions that mean
/// nothing in an embedded surface. A web page can likewise swallow a key in a browser pane.
/// Catching these few chords here makes them work whatever has focus.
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

  /// What a key chord means, apart from any window state (so it can be checked on its own).
  enum Action: Equatable {
    case cycle(Int), attention, focus(PaneEdge), closePane
  }

  static func action(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) -> Action? {
    let held = modifiers.intersection([.command, .option, .control, .shift])
    let key = characters?.lowercased()
    switch keyCode {
    case 48 where held == [.control]: return .cycle(1)
    case 48 where held == [.control, .shift]: return .cycle(-1)
    case 123 where held == [.command, .option]: return .focus(.leading)
    case 124 where held == [.command, .option]: return .focus(.trailing)
    case 126 where held == [.command, .option]: return .focus(.top)
    case 125 where held == [.command, .option]: return .focus(.bottom)
    default: break
    }
    guard held == [.command, .shift] else { return nil }
    if key == "j" { return .attention }
    if key == "w" { return .closePane }
    return nil
  }

  /// Only in the main window with nothing over it, and only when the action would do
  /// something (`AppModel.canNavigate`). Otherwise the key is not touched: sheets, the
  /// palette's search field, Settings and standalone terminal windows keep it, and so does
  /// whatever has focus when there is, say, no second thread for ⌃Tab to go to.
  private static func handle(_ event: NSEvent, model: AppModel) -> Bool {
    // The chord first: it is the cheap test, and nearly every key press fails it.
    guard
      let action = action(
        keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
        modifiers: event.modifierFlags),
      let window = event.window, window === model.mainWindow
    else { return false }
    if model.canNavigate(action) {
      perform(action, model: model)
      return true
    }
    if case .cycle = action, model.keyboardFocus == .otherText, model.canNavigate(action, focus: .other),
      let field = window.firstResponder
    {
      // ⌃Tab in a text field (not the composer) is the field's, and only the field's being
      // there stops it. Handed over directly: left to travel on, the enabled Next Thread
      // menu item would claim the key equivalent before the field saw the key.
      field.keyDown(with: event)
      return true
    }
    return false
  }

  /// A menu item's action. Checked again here: the item's disabled state follows the
  /// model, but AppKit may still deliver its key equivalent before the menu has caught up.
  static func run(_ action: Action, model: AppModel) {
    guard model.canNavigate(action, focus: .other) else { return }
    perform(action, model: model)
  }

  private static func perform(_ action: Action, model: AppModel) {
    switch action {
    case .cycle(let offset): model.cycleThread(by: offset)
    case .attention: model.jumpToNextAttention()
    case .focus(let edge): model.focusPane(toward: edge)
    case .closePane: model.closeActivePane()
    }
  }
}

/// Thread menu: Session Board and the thread-stepping commands.
struct ThreadNavigationCommands: View {
  let model: AppModel
  /// Which threads there are to step through depends on the sidebar's scope, which only
  /// lives in defaults: read here so the items below are enabled again when it changes.
  @AppStorage("sidebarAllProjects") private var allProjects = false

  var body: some View {
    let _ = allProjects
    Button("Session Board") { model.toggleSessionBoard() }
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

/// View menu: moving between split panes and closing one. Like the thread commands above,
/// each is enabled only where its shortcut would act (`AppModel.canNavigate`): in a note or
/// terminal window ⇧⌘W must not close a pane of the main window behind it.
struct PaneNavigationCommands: View {
  let model: AppModel

  var body: some View {
    Button("Focus Pane Left") { NavigationKeys.run(.focus(.leading), model: model) }
      .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
      .disabled(!model.canNavigate(.focus(.leading)))
    Button("Focus Pane Right") { NavigationKeys.run(.focus(.trailing), model: model) }
      .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
      .disabled(!model.canNavigate(.focus(.trailing)))
    Button("Focus Pane Up") { NavigationKeys.run(.focus(.top), model: model) }
      .keyboardShortcut(.upArrow, modifiers: [.command, .option])
      .disabled(!model.canNavigate(.focus(.top)))
    Button("Focus Pane Down") { NavigationKeys.run(.focus(.bottom), model: model) }
      .keyboardShortcut(.downArrow, modifiers: [.command, .option])
      .disabled(!model.canNavigate(.focus(.bottom)))
    Button("Close Pane") { NavigationKeys.run(.closePane, model: model) }
      .keyboardShortcut("w", modifiers: [.command, .shift])
      .disabled(!model.canNavigate(.closePane))
    Divider()
  }
}
