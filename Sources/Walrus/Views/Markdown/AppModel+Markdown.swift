import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// A project's editor panel: its open files (tabs; markdown, CSV, code, pictures and PDFs) and how it is
/// shown. "Markdown" in these names is where it started. Not persisted; documents are files, and unsaved ones are confirmed before quitting.
@MainActor
@Observable
final class MarkdownDock {
  var docs: [MarkdownDocument] = []
  /// Picking a file leaves the Changes tab.
  var selectedID: UUID? { didSet { showsChanges = false } }
  var visible = false
  /// The chat beside the editor is hidden.
  var expanded = false
  /// The editor has the whole window body: no column, chat or rail (⇧⌘↩). Laid over the layout,
  /// which it never changes, so leaving finds every width and panel as it was. Not saved:
  /// starting with the agents out of sight would be a surprise.
  var maximized = false
  /// The Changes tab, always first, is the one on show.
  var showsChanges = false
  /// The user's own width (fraction of the workspace), nil follows the layout.
  var widthFraction: Double?
  /// The user last clicked in the panel: its shortcuts (⌘S) win over a note pane's.
  var focused = false
  /// Bumped to move keyboard focus into the panel (a document was opened or made).
  var focusRequests = 0

  var selected: MarkdownDocument? { docs.first { $0.id == selectedID } ?? docs.last }
  /// Code view is on. It can be on with nothing open: the user picks a file there.
  var isShown: Bool { visible }
  var hasUnsaved: Bool { docs.contains(where: \.isDirty) }
  /// No chat is beside the editor.
  var alone: Bool { expanded || maximized }
  /// Only documents are open: no code, and no pictures or PDFs, which use all the room they get.
  var isProse: Bool { !docs.isEmpty && !docs.contains { $0.isCode || $0.isMedia } }

  /// The checkout the user picked to work in, whatever chat is in front. Nil follows the chat.
  var checkout: String?
  /// Keep an external checkout's commit message and tree even after the pin moves.
  @ObservationIgnored var visitedCheckouts = Set<String>()

  /// Move the keyboard into the panel, whatever it shows.
  func takeKeyboard() {
    focused = true
    focusRequests += 1
  }
}

extension AppModel {
  /// The active project's markdown panel, if it has ever had one.
  var markdownDock: MarkdownDock? { markdownProjectID.flatMap { markdownDocks[$0] } }

  /// Panes of the active workspace that Code view keeps out of sight: all but the one beside
  /// the editor, or every one when it fills the window. Chats there aren't being watched.
  /// Worked out, not reported by the views: a report that came late, or not at all, had
  /// notifications count a hidden chat as seen.
  var markdownCoveredPanes: Set<UUID> {
    guard let dock = markdownDock, dock.isShown else { return [] }
    let all = Set(workspace.threadIDs)
    guard !dock.alone, let beside = workspace.active else { return all }
    return all.subtracting([beside])
  }

  /// The one pane beside the editor in Code view; nil while the workspace shows its split. It
  /// follows the selection, so picking a chat anywhere puts that chat beside the code.
  var codeViewPane: UUID? {
    guard markdownDock?.isShown == true, workspace.threadIDs.count > 1 else { return nil }
    return workspace.active
  }

  /// A new chat in a project with no panes is laid out like any other, with the code beside it.
  var showingCode: Bool {
    markdownDock?.isShown == true && (showingWorkspace || (newChatProject != nil && workspace.root == nil && !coveredByBoard))
  }

  private var coveredByBoard: Bool { openRambleID != nil || githubProject != nil || gitGraphProject != nil }

  /// The editor fills the window: no pane can be seen, so none may be typed into or closed.
  var codeHidesPanes: Bool {
    guard let dock = markdownDock, showingCode else { return false }
    return dock.alone
  }

  /// The pane being watched, as the window shows it: in Code view that is the one beside the
  /// editor, whatever is zoomed in the split behind it.
  var watchedPane: UUID? {
    workspace.watchedPane(covered: markdownCoveredPanes, ignoringZoom: codeViewPane != nil)
  }

  /// The user asked for a pane (picked a chat, stepped to one, opened a terminal, handed code
  /// to a chat): an editor filling the window makes room for it. Only for that. What happens by itself (an agent closing its browser, a shell
  /// ending, a project switch) must not move the user out of the code; it goes through
  /// `focusComposer` and `focusPaneContent`, which do nothing while the panes are hidden.
  func revealPanes() {
    columnPeek = false
    guard let dock = markdownDock, dock.isShown else { return }
    if dock.expanded { dock.expanded = false }
    if dock.maximized { dock.maximized = false }
  }

  private func leaveCode(_ dock: MarkdownDock) {
    columnPeek = false
    dock.focused = false
    dock.maximized = false
    let active = workspace.active
    // Another chat was picked beside the code: the split comes back, not the zoom of the old one.
    if let zoomed = workspace.zoomed, zoomed != active { toggleZoom(zoomed) }
    dock.checkout = nil
    dock.visible = false
  }

  /// A split was asked for: show it. Code view has room for one of the two.
  func showSplit() {
    if let dock = markdownDock, dock.isShown { leaveCode(dock) }
  }

  /// The panel has the user's attention (its ⌘S, not a note pane's).
  var markdownPanelFocused: Bool { markdownDock.map { $0.isShown && $0.focused } ?? false }

  /// The project whose panel the window shows: the active one (the first, before any is).
  private var markdownProjectID: UUID? { activeProjectID ?? newThreadTarget?.id }

  private func dock(for project: UUID) -> MarkdownDock {
    if let dock = markdownDocks[project] { return dock }
    let dock = MarkdownDock()
    markdownDocks[project] = dock
    return dock
  }

  /// The workspace (not GitHub, a graph or a board) shows the panel.
  private func revealWorkspace() {
    leaveBoards()
  }

  private func present(_ dock: MarkdownDock, focus: Bool = true) {
    columnPeek = false
    revealWorkspace()
    if focus { dock.takeKeyboard() }
    guard !dock.visible else { return }
    withAnimation(Self.markdownAnimation) { dock.visible = true }
  }

  /// `/tmp/x.md` and `/private/tmp/x.md` are one file, so they share a tab.
  static func sameFile(_ a: URL, _ b: URL) -> Bool {
    a == b || a.resolvingSymlinksInPath() == b.resolvingSymlinksInPath()
  }

  static let markdownAnimation = Animation.spring(response: 0.3, dampingFraction: 0.92)

  /// Open a document beside the project's chats, or show the
  /// tab already open on it. When `line` is given, scroll to and mark that 1-based line
  /// (switching out of Preview to Code view when needed; re-clicking scrolls again).
  func openPanelDocument(_ path: String, project: UUID? = nil, line: Int? = nil, from thread: UUID? = nil) {
    guard let pid = project ?? markdownProjectID else {
      let url = URL(fileURLWithPath: path)
      if CSVTable.isCSV(path) { openInEditor(url) } else { NSWorkspace.shared.open(url) }
      return
    }
    if pid != activeProjectID, projects.contains(where: { $0.id == pid }) { switchProject(pid) }
    let dock = dock(for: pid)
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let doc: MarkdownDocument
    if let open = dock.docs.first(where: { $0.url.map { Self.sameFile($0, url) } ?? false }) {
      dock.selectedID = open.id
      open.restored = false  // asked for by name: say so if it is gone
      if !open.loaded { open.load() } else if open.loadError != nil { open.reloadFromDisk() }
      doc = open
    } else {
      let created = makeDocument(url, mode: line != nil ? .edit : .preview)
      created.load()
      dock.docs.append(created)
      dock.selectedID = created.id
      doc = created
    }
    // Opened again from nowhere in particular (the palette) keeps the chat it came from.
    if let thread { doc.discussionThread = thread }
    if let line {
      doc.jumpTo(line: line)
    } else {
      doc.lineJump = nil
    }
    present(dock)
  }

  func makeDocument(_ url: URL, mode: EditorMode) -> MarkdownDocument {
    let doc = MarkdownDocument(url: url, mode: mode)
    doc.writeBlocker = { [weak self] in self?.writeBlocker(for: $0) }
    doc.askText = unsentAsks[url.path] ?? ""
    doc.onAskText = { [weak self] path, text in self?.unsentAsks[path] = text.isEmpty ? nil : text }
    wireLanguageServer(doc)
    return doc
  }

  /// A new, unsaved markdown document. Save asks where, starting in the project folder.
  func newMarkdown() {
    guard let pid = markdownProjectID else { return }
    let dock = dock(for: pid)
    let folder = projects.first { $0.id == pid }.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    let title = MarkdownNaming.untitledTitle(taken: dock.docs.filter(\.isUntitled).map(\.title))
    let doc = MarkdownDocument(untitled: title, directory: folder)
    doc.writeBlocker = { [weak self] in self?.writeBlocker(for: $0) }
    wireLanguageServer(doc)
    dock.docs.append(doc)
    dock.selectedID = doc.id
    present(dock)
  }

  /// A user-picked document may live outside the checkout.
  func choosePanelDocuments(contentTypes: [UTType] = MarkdownPanelActions.contentTypes) {
    let panel = NSOpenPanel()
    panel.directoryURL = (activeProject ?? newThreadTarget).map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = contentTypes
    panel.prompt = "Open"
    guard panel.runModal() == .OK else { return }
    for url in panel.urls { openPanelDocument(url.path) }
  }

  /// ⇧⌘M: from the agents to the code and back.
  func toggleMarkdownPanel() {
    if showingCode { hideMarkdownPanel() } else { showCode() }
  }

  /// Code view, with the project's files listed when there is nothing open to show.
  func showCode() {
    guard let pid = markdownProjectID else { return }
    let dock = dock(for: pid)
    present(dock)
    if dock.docs.isEmpty, chromeThread != nil { showFiles() }
  }

  /// The editor is on screen and has the whole window body.
  var editorMaximized: Bool { showingCode && markdownDock?.maximized == true }

  /// ⇧⌘↩ in Code view, and the button on the editor's tab bar.
  func toggleMaximizedEditor() {
    guard showingCode, let dock = markdownDock else { return }
    coverChat(dock) {
      dock.maximized.toggle()
      columnPeek = false
    }
  }

  /// The tab bar's Hide Chat / Show Chat.
  func toggleChatBesideEditor() {
    guard showingCode, let dock = markdownDock else { return }
    coverChat(dock) { dock.expanded.toggle() }
  }

  /// `change` may put the chat out of sight. Where the keyboard is has to be read before it
  /// does: afterwards the chat lies under the editor, in the same place.
  private func coverChat(_ dock: MarkdownDock, _ change: () -> Void) {
    let covered = codeHidesPanes, inside = !covered && MarkdownPanelHitArea.keyboardIsInside
    withAnimation(Self.markdownAnimation, change)
    guard !covered, codeHidesPanes else { return }
    // Someone typing a question for an agent keeps their place.
    if inside { dock.focused = true } else { dock.takeKeyboard() }
  }

  /// What ⇧⌘↩ does now, as its menu item names it: the editor in Code view, else the active
  /// pane of a split. Nil with nothing to enlarge.
  var enlargeTitle: String? {
    if showingCode { return editorMaximized ? "Restore Editor" : "Maximize Editor" }
    guard showingWorkspace, selection != nil, workspace.threadIDs.count > 1 else { return nil }
    return workspace.zoomed != nil ? "Restore Panes" : "Zoom Pane"
  }

  /// Only from the main window with nothing over it, like the other navigation keys: a sheet,
  /// the palette and other windows keep the chord.
  var canEnlarge: Bool {
    enlargeTitle != nil && MainWindowFocus.shared.isKey && mainWindowHasKeyboard && !showPalette
      && mainWindow?.attachedSheet == nil
  }

  func toggleEnlarged() {
    if showingCode { return toggleMaximizedEditor() }
    if enlargeTitle != nil, let id = selection { toggleZoom(id) }
  }

  // MARK: The Changes tab

  /// A checkout can have changes without a chat to receive comments.
  func changesThread(in dock: MarkdownDock) -> (cwd: String, thread: UUID?)? {
    dock.showsChanges ? workPlace : nil
  }

  /// ⌘W in Code view, unless the chat beside the code has the keyboard (false): from the
  /// changes back to the files, else close the file, and with nothing open leave the code.
  /// Never the window, and nothing the editor covers.
  func closeInEditor() -> Bool {
    guard showingCode, let dock = markdownDock else { return false }
    if columnPeek {  // lying over the file, which must not close behind it
      columnPeek = false
      return true
    }
    if !codeHidesPanes, MarkdownPanelHitArea.chatHoldsKeyboard { return false }
    if changesThread(in: dock) != nil {
      dock.showsChanges = false
    } else if let doc = dock.selected {
      closeMarkdown(doc, in: dock)
    } else {
      hideMarkdownPanel()
    }
    return true
  }

  // MARK: The left column

  /// The column lists files. Agents and Code each remember their own.
  var showsFiles: Bool {
    get { showingCode ? codeShowsFiles : agentsShowFiles }
    set { if showingCode { codeShowsFiles = newValue } else { agentsShowFiles = newValue } }
  }

  /// The window has room for the column beside the content. Worked out from the two widths
  /// `RootView` measures: a verdict it reported came a layout late, so ⇧⌘M in a small window
  /// asked for a column that was about to give way.
  var columnFits: Bool { windowWidth == 0 || columnWidth <= widestColumn }
  /// The widest the column can be dragged before it would have to give way.
  var widestColumn: CGFloat {
    LeftColumnGeometry.widest(
      window: windowWidth, rail: Theme.railWidth, code: showingCode, chat: markdownDock?.expanded != true)
  }

  /// The column is on screen, beside the content or over it.
  var columnShown: Bool { columnPeek || (sidebarVisible && columnFits && !editorMaximized) }

  /// Bring the column into view: beside the content where it fits, else over it.
  func showColumn() {
    guard !columnShown else { return }
    if columnFits, !editorMaximized { sidebarVisible = true } else { columnPeek = true }
  }

  /// ⌃⌘S.
  func toggleColumn() {
    if columnPeek {
      columnPeek = false
    } else if columnShown {
      sidebarVisible = false
    } else {
      showColumn()
    }
  }

  // MARK: A checkout's changes

  /// The one `DiffModel` of a checkout, whichever view shows it.
  func changes(in cwd: String) -> DiffModel {
    if let model = changeModels[cwd] { return model }
    let model = DiffModel(cwd: cwd)
    changeModels[cwd] = model
    return model
  }

  /// Drop what is remembered for checkouts no thread or project has any more, and for `removed`,
  /// a worktree that was just taken off disk. One still on screen goes with its next cleanup.
  func forgetCheckouts(removed: String? = nil) {
    if let removed {
      for dock in markdownDocks.values where dock.checkout == removed { dock.checkout = nil }
    }
    let known = Set(threads.map(\.cwd) + projects.map(\.path) + markdownDocks.values.flatMap(\.visitedCheckouts))
    func gone(_ cwd: String) -> Bool {
      !known.contains(cwd) || removed.map { cwd == $0 || cwd.hasPrefix($0 + "/") } == true
    }
    changeModels = changeModels.filter { cwd, model in !gone(cwd) || model.isOnScreen }
    filePanelStates = filePanelStates.filter { cwd, _ in !gone(cwd) }
    if let cwd = gitGraphCWD, gone(cwd) { closeGitGraph() }
    if let map = codeMap, gone(map.cwd) {
      map.cancel()
      codeMap = nil
    }
  }

  /// The checkout being worked in: the one picked in Code view, else that of the chat in front,
  /// else the project's folder. Files, Changes, Go to File and the terminal panel all read this,
  /// so they can't disagree. `thread` is a chat working there, the one in front if it does.
  var workPlace: (cwd: String, thread: UUID?)? {
    let front = chromeThread
    if showingCode, let picked = markdownDock?.checkout, picked != front?.cwd {
      let there = threads.filter { $0.projectID == activeProjectID && $0.cwd == picked && !$0.archived && !$0.isHidden && !$0.isSubagent }
      return (picked, there.max { $0.updated < $1.updated }?.id)
    }
    if let front { return (front.cwd, front.id) }
    return newThreadTarget.map { ($0.path, nil) }
  }

  /// Picking another checkout opens Code. Keep the original tab and its undo history,
  /// even when the file has a counterpart (or is absent) on the other branch.
  func chooseCheckout(_ path: String?, from root: String? = nil) {
    guard let pid = markdownProjectID else { return }
    let previous = root ?? workPlace?.cwd
    let dock = dock(for: pid)
    let prior = dock.isShown && !dock.showsChanges ? dock.selected : nil
    dock.checkout = path == chromeThread?.cwd ? nil : path
    if let path { dock.visitedCheckouts.insert(path) }
    if !showingCode { showCode() }
    guard let next = workPlace?.cwd, let previous, previous != next, let prior, let url = prior.url,
      let relative = editorPath(url, in: previous) else { return }
    let target = URL(fileURLWithPath: next).appendingPathComponent(relative)
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: target.path, isDirectory: &directory), !directory.boolValue,
      Git.path(target.path, isInside: next), !Self.sameFile(url, target)
    else { return }
    openPanelDocument(target.path, project: pid, line: prior.isCode ? prior.caret.lines.lowerBound : prior.lineJump?.line,
                      from: workPlace?.thread)
  }

  func showFiles() {
    guard !projects.isEmpty else { return }
    if !showingCode, inspectorTab == .files {
      showDiff = false
      inspectorTab = .diff
    }
    showsFiles = true
    showColumn()
  }

  /// ⇧⌘E: the files, and again for the chats (or, over the code, to put them away).
  func toggleFiles() {
    // Closing the Files inspector remembers its side until another tab is chosen.
    if !showingCode, workspace.root != nil, inspectorTab == .files, !agentsShowFiles {
      return toggleInspector(.files)
    }
    guard columnShown, showsFiles else { return showFiles() }
    if columnPeek { columnPeek = false } else { showsFiles = false }
  }

  /// The keyboard is being moved into a pane (navigation, a composer focus request): the panel
  /// stays on screen but stops claiming ⌘S, ⇧⌘P, Esc and ⌘W, which `focused` decides and which
  /// would otherwise keep going to it until the user clicked into the panel and out again.
  func releaseMarkdownFocus() {
    guard let dock = markdownDock, dock.focused else { return }
    dock.focused = false
  }

  /// Back to the agents, in the split they were in. Documents stay open (unsaved edits included).
  func hideMarkdownPanel() {
    guard let dock = markdownDock, dock.visible else { return }
    withAnimation(Self.markdownAnimation) { leaveCode(dock) }
    if let id = selection { focusComposer(id) }
  }

  /// Close a tab, asking first when it has unsaved edits.
  func closeMarkdown(_ doc: MarkdownDocument, in dock: MarkdownDock) {
    guard doc.isDirty else { return removeMarkdown(doc, from: dock) }
    confirmDiscard(doc) { [weak self] proceed in
      if proceed { self?.removeMarkdown(doc, from: dock) }
    }
  }

  func closeOtherMarkdown(than keep: MarkdownDocument, in dock: MarkdownDock) {
    let others = dock.docs.filter { $0.id != keep.id }
    func next(_ rest: ArraySlice<MarkdownDocument>) {
      guard let doc = rest.first else {
        if dock.docs.contains(where: { $0 === keep }) { dock.selectedID = keep.id }
        return
      }
      guard doc.isDirty else {
        removeMarkdown(doc, from: dock)
        return next(rest.dropFirst())
      }
      dock.selectedID = doc.id
      confirmDiscard(doc) { [weak self] proceed in
        guard proceed else { return }
        self?.removeMarkdown(doc, from: dock)
        next(rest.dropFirst())
      }
    }
    next(others[...])
  }

  func removeMarkdown(_ doc: MarkdownDocument, from dock: MarkdownDock) {
    guard let index = dock.docs.firstIndex(where: { $0.id == doc.id }) else { return }
    doc.close()
    let changes = dock.showsChanges
    dock.docs.remove(at: index)
    if dock.docs.isEmpty {
      // Still Code view, as it was, offering what to open next: only the user changes views.
      dock.selectedID = nil
      if dock.focused { dock.focusRequests += 1 }
    } else if dock.selectedID == doc.id {
      dock.selectedID = dock.docs[min(index, dock.docs.count - 1)].id
    }
    dock.showsChanges = changes  // closing a file behind them doesn't leave the changes
  }

  /// "Save changes?" as a sheet on the main window. `done(true)` once saved or discarded.
  private func confirmDiscard(_ doc: MarkdownDocument, done: @escaping (Bool) -> Void) {
    let alert = NSAlert()
    alert.messageText = "Save changes to \(doc.title)?"
    alert.informativeText = "Your changes will be lost if you don't save them."
    alert.addButton(withTitle: doc.isUntitled ? "Save…" : "Save")
    alert.addButton(withTitle: "Cancel")
    let discard = alert.addButton(withTitle: "Don't Save")
    discard.hasDestructiveAction = true
    let window = mainWindow
    alert.run(on: window) { response in
      switch response {
      case .alertFirstButtonReturn:
        // Let the alert sheet finish closing before a save panel takes its place.
        DispatchQueue.main.async { MarkdownPanelActions.save(doc, in: window, done: done) }
      case .alertThirdButtonReturn: done(true)
      default: done(false)
      }
    }
  }

  /// Before quitting: save or discard unsaved markdown documents. False cancels the quit.
  func confirmUnsavedMarkdownBeforeQuit() -> Bool {
    let dirty = markdownDocks.values.flatMap { $0.docs.filter(\.isDirty) }
    guard !dirty.isEmpty else { return true }
    let alert = NSAlert()
    alert.messageText = dirty.count == 1
      ? "Save changes to \(dirty[0].title) before quitting?"
      : "\(dirty.count) documents have unsaved changes"
    alert.informativeText = "Your changes will be lost if you don't save them."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    let discard = alert.addButton(withTitle: "Don't Save")
    discard.hasDestructiveAction = true
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      for doc in dirty {
        var saved = false
        // No window: the panel runs modally, so `done` is called before this returns.
        MarkdownPanelActions.save(doc, in: nil, blocking: true) { saved = $0 }
        if !saved {
          reveal(doc)
          return false
        }
      }
      return true
    case .alertThirdButtonReturn:
      return true
    default:
      if let first = dirty.first { reveal(first) }
      return false
    }
  }

  /// Show the panel (and project) holding `doc`.
  private func reveal(_ doc: MarkdownDocument) {
    guard let (pid, dock) = markdownDocks.first(where: { $0.value.docs.contains { $0 === doc } }) else { return }
    if pid != activeProjectID, projects.contains(where: { $0.id == pid }) { switchProject(pid) }
    dock.selectedID = doc.id
    showMainWindow()
    present(dock)
  }

  /// A project is going away: offer to save its unsaved documents, then drop its panel.
  /// False keeps the project: a save was refused or cancelled, and closing the document
  /// would lose what the user asked to keep.
  func discardMarkdownDock(for project: UUID, beforeClose: () -> Bool) -> Bool {
    guard let dock = markdownDocks[project] else { return beforeClose() }
    let dirty = dock.docs.filter(\.isDirty)
    if !dirty.isEmpty {
      let alert = NSAlert()
      alert.messageText = dirty.count == 1
        ? "Save changes to \(dirty[0].title)?"
        : "Save changes to \(dirty.count) documents?"
      alert.informativeText = "They were open in the document panel of the project you're removing."
      alert.addButton(withTitle: "Save")
      let discard = alert.addButton(withTitle: "Don't Save")
      discard.hasDestructiveAction = true
      if alert.runModal() == .alertFirstButtonReturn {
        for doc in dirty {
          var saved = false
          MarkdownPanelActions.save(doc, in: nil, blocking: true) { saved = $0 }
          if !saved {
            reveal(doc)
            return false
          }
        }
      }
    }
    guard beforeClose() else { return false }
    markdownDocks[project] = nil
    for doc in dock.docs { doc.close() }
    return true
  }
}
