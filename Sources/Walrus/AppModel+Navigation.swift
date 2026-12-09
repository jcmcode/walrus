import AppKit
import SwiftUI
import WalrusCore

/// Keyboard navigation: stepping through threads, jumping to the one that needs the user,
/// and moving between split panes. The ordering rules live in `ThreadNavigation` and
/// `WorkspaceLayout.neighbor(of:toward:)`; this applies them to the live model.
extension AppModel {
  /// Threads in the order the sidebar lists them (groups keep their members together):
  /// the active project's, or every project's when the sidebar shows all projects, the same
  /// rule ⌘1–9 follows.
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

  private var attentionCandidates: [ThreadNavigation.Candidate] {
    allSidebarThreads.map {
      ThreadNavigation.Candidate(id: $0.id, status: status(of: $0), unread: self[unread: $0.id])
    }
  }

  /// The thread ⇧⌘J would open, or nil when nothing else is waiting. Opening an unread
  /// thread marks it read, so the reason for the last jump is remembered while that thread
  /// stays selected: the next press continues past it rather than starting over.
  var nextAttentionThread: UUID? {
    let arrived = attentionJump.flatMap { $0.thread == selection ? $0.reason : nil }
    return ThreadNavigation.nextAttention(from: selection, in: attentionCandidates, arrivedAs: arrived)
  }

  /// ⇧⌘J: the next thread waiting on a permission, then errored ones, then unread ones, in
  /// any project. Always looks across projects: what needs you is rarely in the one on screen.
  func jumpToNextAttention() {
    let candidates = attentionCandidates
    guard let next = nextAttentionThread else {
      NSSound.beep()
      return
    }
    let reason = candidates.first { $0.id == next }?.attention
    selection = next
    attentionJump = reason.map { (next, $0) }
  }

  /// ⌥⌘arrows: make the pane beside the active one active and give it the keyboard.
  func focusPane(toward edge: PaneEdge) {
    guard kanbanProject == nil, githubProject == nil, gitGraphProject == nil, openRambleID == nil,
      let current = workspace.active, let next = workspace.neighbor(of: current, toward: edge)
    else { return }
    activatePane(next)
    giveKeyboard(to: next)
  }

  /// Whether ⌥⌘arrow has somewhere to go (menu and palette state).
  func canFocusPane(toward edge: PaneEdge) -> Bool {
    workspace.active.flatMap { workspace.neighbor(of: $0, toward: edge) } != nil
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
  var canCloseActivePane: Bool {
    guard let id = workspace.active, workspace.threadIDs.count > 1 else { return false }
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

  /// App came forward with a thread on screen: the user is looking at it now, so a
  /// notification that arrived while they were away is no longer news.
  func markVisibleThreadRead() {
    guard isMainWindowVisible, kanbanProject == nil, gitGraphProject == nil, githubProject == nil,
      openRambleID == nil, let id = selection
    else { return }
    markThreadRead(id)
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

  /// Only in the main window with nothing modal over it: sheets, Settings and standalone
  /// terminal windows keep these keys.
  private static func handle(_ event: NSEvent, model: AppModel) -> Bool {
    // The chord first: it is the cheap test, and nearly every key press fails it.
    guard
      let action = action(
        keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
        modifiers: event.modifierFlags),
      let window = event.window, window === model.mainWindow, window.attachedSheet == nil
    else { return false }
    perform(action, model: model)
    return true
  }

  static func perform(_ action: Action, model: AppModel) {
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

  var body: some View {
    Button("Session Board") { model.toggleSessionBoard() }
      .disabled(model.projects.isEmpty)
    Divider()
    Button("Next Thread") { model.cycleThread(by: 1) }
      .keyboardShortcut(.tab, modifiers: .control)
      .disabled(model.projects.isEmpty)
    Button("Previous Thread") { model.cycleThread(by: -1) }
      .keyboardShortcut(.tab, modifiers: [.control, .shift])
      .disabled(model.projects.isEmpty)
    Button("Next Thread Needing Attention") { model.jumpToNextAttention() }
      .keyboardShortcut("j", modifiers: [.command, .shift])
      .disabled(model.projects.isEmpty)
    Divider()
  }
}

/// View menu: moving between split panes and closing one.
struct PaneNavigationCommands: View {
  let model: AppModel

  var body: some View {
    let multiple = model.workspace.threadIDs.count > 1 && model.workspace.zoomed == nil
    Button("Focus Pane Left") { model.focusPane(toward: .leading) }
      .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
      .disabled(!multiple)
    Button("Focus Pane Right") { model.focusPane(toward: .trailing) }
      .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
      .disabled(!multiple)
    Button("Focus Pane Up") { model.focusPane(toward: .top) }
      .keyboardShortcut(.upArrow, modifiers: [.command, .option])
      .disabled(!multiple)
    Button("Focus Pane Down") { model.focusPane(toward: .bottom) }
      .keyboardShortcut(.downArrow, modifiers: [.command, .option])
      .disabled(!multiple)
    Button("Close Pane") { model.closeActivePane() }
      .keyboardShortcut("w", modifiers: [.command, .shift])
      .disabled(!model.canCloseActivePane)
    Divider()
  }
}
