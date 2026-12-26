import AppKit
import WalrusCore

// The terminal panel across the bottom of the window (⌘J), and running commands in it.
//
// It shows the terminals of the checkout being worked in (`workPlace`): the chat's own when a chat
// works there, else the folder's. Following a chat never moves the keyboard: a terminal gets it
// only when the user asks for one.

extension AppModel {
  var terminalPlace: TerminalPlace? {
    guard let work = workPlace else { return nil }
    // A checkout picked by hand goes with its most recently active chat, which changes as agents
    // work. The terminals on show stay: they must not be swapped under someone typing.
    if work.thread != chromeThread?.id, let shown = TerminalTabStore.shared.mounted.first, shown.cwd == work.cwd {
      let chat = shown.thread.flatMap(threadInfo(for:))
      if shown.thread == nil || (chat?.cwd == work.cwd && chat?.archived == false) { return shown }
    }
    return TerminalPlace(owner: work.thread.map(TerminalOwner.thread) ?? .folder(work.cwd), cwd: work.cwd)
  }

  var showTerminal: Bool {
    get { terminalOpen && !projects.isEmpty }
    set { if newValue { openTerminalPanel() } else { closeTerminalPanel() } }
  }

  /// The panel has the content's whole height: nothing behind it can be seen or typed into.
  var terminalFillsContent: Bool { showTerminal && terminalFilled }

  /// Its folder is missing (tmux would start in the home folder) or on its way out.
  func terminalUnavailable(_ place: TerminalPlace) -> String? {
    let bad = missingWorktrees.union(worktreeWork)
    func inside(_ root: String) -> Bool { place.cwd == root || place.cwd.hasPrefix(root + "/") }
    if checkoutsBeingDeleted.contains(where: inside) { return "This worktree is being removed." }
    guard let user = bad.first(where: { id in
      id == place.thread || threadInfo(for: id).map { inside($0.effectiveWorktreePath) } == true
    }) else { return nil }
    if worktreeWork.contains(user) {
      return missingWorktrees.contains(user) ? "This worktree is being recreated." : "This worktree is being removed."
    }
    return "This worktree isn’t on disk. Recreate it to use a terminal here."
  }

  // MARK: Showing it

  /// ⌘J: opens the panel with the keyboard in it, moves the keyboard into it, or hides it. Not from
  /// the palette or a sheet: the keyboard would go to a terminal behind it.
  func toggleTerminalPanel() {
    guard !showPalette, TerminalPanelMarker.window?.attachedSheet == nil else { return }
    let usable = terminalPlace.map { terminalUnavailable($0) == nil } ?? false
    if showTerminal, !usable || TerminalPanelMarker.hasKeyboard { closeTerminalPanel() } else { openTerminalPanel() }
  }

  /// With the keyboard in its terminal. A maximized editor stays: the panel opens under it.
  func openTerminalPanel(addingTab: Bool = false) {
    guard let place = terminalPlace, terminalUnavailable(place) == nil else { return NSSound.beep() }
    if !TerminalPanelMarker.hasKeyboard { terminalFromEditor = MarkdownPanelHitArea.keyboardIsInside }
    peek = nil
    terminalOpen = true
    let store = TerminalTabStore.shared
    if store.restores.failed.contains(place.owner) { store.cancelRestore(place.owner) }
    store.prepare(place, model: self, addingTab: addingTab)
    focusTerminal(TerminalTabStore.shared.activeTab(for: place).sessionName)
  }

  private func focusTerminal(_ session: String) {
    releaseMarkdownFocus()
    TerminalCache.shared.focus(session)
  }

  func closeTerminalPanel() {
    guard terminalOpen else { return }
    let hadKeyboard = TerminalPanelMarker.hasKeyboard || terminalFillsContent
    if let place = terminalPlace { TerminalTabStore.shared.cancelRestore(place.owner) }
    terminalOpen = false
    terminalFilled = false
    TerminalCache.shared.forgetFocus()
    guard hadKeyboard, let window = TerminalPanelMarker.window else { return }
    window.makeFirstResponder(nil)
    returnKeyboardFromTerminal(to: window)
  }

  /// The panel's fill button, and ⇧⌘↩ while it fills the content.
  func toggleTerminalFill() {
    guard let place = terminalPlace, showTerminal else { return }
    if terminalFilled {
      terminalFilled = false
      return
    }
    if !TerminalPanelMarker.hasKeyboard { terminalFromEditor = MarkdownPanelHitArea.keyboardIsInside }
    terminalFilled = true
    // Whatever had the keyboard is behind the panel now.
    TerminalPanelMarker.window?.makeFirstResponder(nil)
    if terminalUnavailable(place) == nil { focusTerminal(TerminalTabStore.shared.activeTab(for: place).sessionName) }
  }

  /// A terminal that had the keyboard went out of sight: back to the editor or chat, so typing goes
  /// on instead of beeping. Only fills that gap: a keyboard already somewhere else stays there.
  func returnKeyboardFromTerminal(to window: NSWindow) {
    let editor = terminalFromEditor
    DispatchQueue.main.async { [weak self, weak window] in
      guard let self, let window, window.firstResponder == nil || window.firstResponder === window,
        !self.terminalFillsContent, !self.showPalette
      else { return }
      // A file was asked for since, and its editor may not be on screen yet to answer for itself.
      if self.readerFillsContent {
        FileReaderMarker.takeKeyboard()
      } else if self.showingCode, let dock = self.markdownDock, editor || dock.alone || dock.focused {
        dock.takeKeyboard()
      } else if self.showingWorkspace, let id = self.workspace.active {
        self.focusPaneContent(id)
      } else if !self.coveredByBoard, let project = self.newChatProject ?? self.newThreadTarget?.id {
        self.focusComposer(project)  // a new chat answers to its project
      }
    }
  }

  // MARK: Tabs

  func newTerminalTab() {
    guard let place = terminalPlace, terminalUnavailable(place) == nil else { return NSSound.beep() }
    openTerminalPanel(addingTab: true)
  }

  func selectTerminalTab(_ tab: TerminalTabItem, in place: TerminalPlace) {
    TerminalTabStore.shared.select(tab.id, for: place)
    focusTerminal(tab.sessionName)
  }

  /// Asks first when something is running in it, as for a terminal beside a chat.
  func closeTerminalTab(_ tab: TerminalTabItem, in place: TerminalPlace) {
    let store = TerminalTabStore.shared
    guard store.tabs(for: place).count > 1 else { return }
    confirmEndingTerminals(tab.id, sessions: [tab.sessionName]) { [weak self] in
      self?.endTerminalTabs([tab], in: place)
    }
  }

  func closeOtherTerminalTabs(than tab: TerminalTabItem, in place: TerminalPlace) {
    let others = TerminalTabStore.shared.tabs(for: place).filter { $0.id != tab.id }
    guard !others.isEmpty else { return }
    confirmEndingTerminals(tab.id, sessions: others.map(\.sessionName)) { [weak self] in
      // The tab to keep may have gone while the question was up.
      guard TerminalTabStore.shared.tabs(for: place).contains(where: { $0.id == tab.id }) else { return }
      self?.endTerminalTabs(others, in: place)
    }
  }

  private func endTerminalTabs(_ tabs: [TerminalTabItem], in place: TerminalPlace) {
    let store = TerminalTabStore.shared
    let typing = TerminalPanelMarker.hasKeyboard && terminalPlace == place
      && tabs.contains { $0.id == store.activeTab(for: place).id }
    for tab in tabs { store.closeTab(tab, for: place) }
    if typing { focusTerminal(store.activeTab(for: place).sessionName) }
  }

  /// The keyboard is in a panel tab, so ⌘T adds one. Observed, for the File menu's title; the
  /// action itself asks the window.
  var terminalPanelTyping: Bool {
    guard showTerminal, let session = TerminalCache.shared.typingSession, let place = terminalPlace else { return false }
    return TerminalTabStore.shared.tabs(for: place).contains { $0.sessionName == session }
  }

  // MARK: Running commands

  /// Goes to a terminal known to be at an empty prompt in this checkout: the one that ran it
  /// before, else the one on show, else a new tab. It never lands in a running program or behind
  /// something half typed, at the price of a needless tab when that can't be told.
  func runInTerminal(_ command: String, execute: Bool = true) {
    guard let line = ProjectCommands.singleLine(command), let place = terminalPlace, terminalUnavailable(place) == nil
    else { return NSSound.beep() }
    noteTerminalCommand(line)
    openTerminalPanel()
    guard TerminalCache.startsShells else { return }
    // One at a time: a second command must see what the first did to the tab.
    let before = terminalRun
    let lookup = TerminalTabStore.shared.lookups[place.owner]
    terminalRun = Task { [weak self] in
      await before?.value
      if let lookup, !(await lookup.value) { return }
      await self?.run(line, at: place, execute: execute)
    }
  }

  private func run(_ line: String, at place: TerminalPlace, execute: Bool) async {
    let store = TerminalTabStore.shared, cache = TerminalCache.shared
    guard store.ready(place.owner), terminalUnavailable(place) == nil else { return }
    let active = store.activeTab(for: place)
    var target: TerminalTabItem?
    for tab in store.tabs(for: place).filter({ $0.command == line && $0 != active }) + [active] {
      let name = tab.sessionName
      let state = await Task.detached { Tmux.prompt(name, in: place.cwd) }.value
      let free = switch state {
      case .missing: true  // starts when it is shown
      // Its prompt exactly as when nothing had been typed, or still starting.
      case .editing(let now): cache.untouched.contains(name) || (cache.clean.contains(name) && cache.emptyPrompts[name] == now)
      case .busy: cache.untouched.contains(name)
      }
      if free {
        target = tab
        break
      }
    }
    guard terminalUnavailable(place) == nil, store.ready(place.owner),
      let tab = target ?? store.addTab(for: place),
      store.tabs(for: place).contains(where: { $0.id == tab.id }) else { return }
    let name = tab.sessionName
    store.select(tab.id, for: place)
    // Unless the user has gone somewhere else meanwhile.
    if terminalPlace == place, showTerminal { focusTerminal(name) }
    if cache.states[name] == nil { cache.prepare(name: name, cwd: place.cwd, makeCommand: nil) }

    // Once its prompt is known (`TerminalCache.learnPrompt`), unless the user typed into it first.
    for _ in 0..<170 {
      if cache.states[name] != nil, !cache.clean.contains(name) { break }
      if cache.states[name] != nil, let empty = cache.emptyPrompts[name] {
        cache.noteTyping(in: name, entered: execute)
        guard await Task.detached(operation: {
          Tmux.type(line, into: name, in: place.cwd, empty: empty, execute: execute)
        }).value else { break }
        if execute { store.note(command: line, in: tab.id, for: place) }
        return
      }
      try? await Task.sleep(for: .milliseconds(100))
    }
    postNotification(AppNotification(
      kind: .error, title: "Couldn’t run “\(line)”",
      body: "Its terminal never came to an empty prompt. Try again, or type it there.", threadID: place.thread))
  }

  /// The project whose saved commands the panel offers.
  var terminalProject: Project? {
    terminalPlace?.thread.flatMap(threadInfo(for:)).flatMap(project(for:)) ?? activeProject ?? newThreadTarget
  }

  private func noteTerminalCommand(_ line: String) {
    guard let i = projects.firstIndex(where: { $0.id == terminalProject?.id }) else { return }
    var kept = projects[i].terminalCommands ?? TerminalCommands()
    kept.note(line)
    projects[i].terminalCommands = kept
    persist()  // not `editSidebar`: an equal list is still saved, which retries a failed save
  }

  func saveTerminalCommands(_ list: [TerminalCommands.Saved], for project: UUID) {
    guard let i = projects.firstIndex(where: { $0.id == project }) else { return }
    var kept = projects[i].terminalCommands ?? TerminalCommands()
    kept.save(list)
    projects[i].terminalCommands = kept.isEmpty ? nil : kept
    persist()  // as above; strings that differ only in Unicode normalization also compare equal
  }

  /// Rereads what the checkout can run, off the main thread.
  func refreshProjectCommands() {
    guard let cwd = workPlace?.cwd else { return }
    Task {
      let found = await Task.detached(priority: .userInitiated) { ProjectCommands.find(in: cwd) }.value
      if projectCommands[cwd] != found { projectCommands[cwd] = found }
    }
  }

  // MARK: Output

  /// The chat that gets the panel's output: its own, else the one in front.
  var terminalOutputChat: ThreadInfo? {
    let chat = terminalPlace?.thread.flatMap(threadInfo(for:)) ?? chromeThread
    return chat.flatMap { $0.archived || $0.isHidden ? nil : $0 }
  }

  /// A tab's recent output, into the chat's message. Nothing is sent.
  func sendOutput(of tab: TerminalTabItem) {
    guard let chat = terminalOutputChat else { return NSSound.beep() }
    insertTerminalOutput(session: tab.sessionName, title: tab.displayTitle, into: chat.id)
  }

  /// The tab on show. `question` goes under the output. Nothing is sent.
  func sendPanelOutput(question: String? = nil) {
    guard let place = terminalPlace, let chat = terminalOutputChat else { return NSSound.beep() }
    let tab = TerminalTabStore.shared.activeTab(for: place)
    insertTerminalOutput(session: tab.sessionName, title: tab.displayTitle, into: chat.id, question: question)
  }

  static let explainOutput = "Explain this output. If something failed, say why and how to fix it."
}
