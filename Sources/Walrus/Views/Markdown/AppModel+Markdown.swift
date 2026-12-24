import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// A project's editor panel: its open files (markdown, CSV, code, pictures and PDFs), the panes
/// they are tabs of, and how it is shown. What other code reads as "the file in the editor"
/// (`selected`) is the one in the pane in use.
/// "Markdown" in these names is where it started. Not persisted; documents are files, and unsaved ones are confirmed before quitting.
@MainActor
@Observable
final class MarkdownDock {
  /// Every open file, whichever panes have a tab for it.
  private(set) var docs: [MarkdownDocument] = []
  /// Changed only through the methods below, which keep each file's editors with their panes.
  var panes: EditorPanes {
    _ = settled
    return layout
  }
  private var layout = EditorPanes() { didSet { settled += 1 } }
  /// Bumped once a change to what the panel shows is in. SwiftUI may draw as soon as a change is
  /// announced, which is before the value is in, when an animated change and one that isn't meet
  /// in one turn; it then never hears of the new value, and now and then the code didn't come up
  /// at all. Whatever decides what is on screen reads this too, so it is told again.
  private(set) var settled = 0
  /// The file of the pane in use. Setting it shows that file in the pane that has it, and
  /// leaves the Changes tab there.
  var selectedID: UUID? {
    get { panes.current.selected }
    set { if let newValue { select(newValue) } }
  }
  var visible = false { didSet { settled += 1 } }
  /// The chat beside the editor is hidden.
  var expanded = false { didSet { settled += 1 } }
  /// The editor has the whole window body: no column, chat or rail (⇧⌘↩). Laid over the layout,
  /// which it never changes, so leaving finds every width and panel as it was. Not saved:
  /// starting with the agents out of sight would be a surprise.
  var maximized = false { didSet { settled += 1 } }
  /// The pane in use shows the changes instead of a file. Setting it shows them there, or
  /// puts them away wherever they are.
  var showsChanges: Bool {
    get { panes.changesPane == panes.focused }
    set {
      if newValue { arrange { $0.showChanges() } } else if panes.changesPane != nil { arrange { $0.hideChanges() } }
    }
  }
  /// The user's own width (fraction of the workspace), nil follows the layout.
  var widthFraction: Double?
  /// The user last clicked in the panel: its shortcuts (⌘S) win over a note pane's.
  var focused = false
  /// Bumped to move keyboard focus into the panel (a document was opened or made).
  var focusRequests = 0

  var selected: MarkdownDocument? { doc(selectedID) }
  func doc(_ id: UUID?) -> MarkdownDocument? { id.flatMap { id in docs.first { $0.id == id } } }
  /// Code view is on. It can be on with nothing open: the user picks a file there.
  var isShown: Bool {
    _ = settled
    return visible
  }
  var hasUnsaved: Bool { docs.contains(where: \.isDirty) }
  /// No chat is beside the editor.
  var alone: Bool {
    _ = settled
    return expanded || maximized
  }
  /// Only documents are open: no code, and no pictures or PDFs, which use all the room they get.
  var isProse: Bool { !docs.isEmpty && !docs.contains { $0.isCode || $0.isMedia } }

  /// The checkout the user picked to work in, whatever chat is in front. Nil follows the chat.
  var checkout: String? {
    didSet {
      holdsCheckout = false
      currentCheckout = checkout
      settled += 1
    }
  }
  /// `checkout` was never picked: it is where the last chat was when it was closed, so that the
  /// files on screen stay the ones being worked on. Opening a chat lets go of it.
  @ObservationIgnored private var holdsCheckout = false
  /// `checkout`, for what is remembered between launches. Not observed: whatever saves the tabs
  /// would watch it all the time, and a change to something watched while an animated one waits
  /// makes SwiftUI draw at once, with the old value, and miss the new.
  @ObservationIgnored private(set) var currentCheckout: String?
  /// The same, when it is the user's own pick.
  var pickedCheckout: String? { holdsCheckout ? nil : currentCheckout }
  /// The user closed the last chat beside the code. The workspace stays empty until they open
  /// one, rather than filling itself with the most recent.
  private(set) var emptied = false
  /// The chat that was, for the way back. Nil when it was a terminal or browser.
  private(set) var closedChat: UUID?

  func chatsClosed(last: UUID?, in cwd: String?) {
    if checkout == nil, let cwd {
      checkout = cwd
      holdsCheckout = true
    }
    closedChat = last
    emptied = true
    expanded = true
  }

  /// As it was left at the last launch. A checkout other than the chat's was picked, and stays.
  func restoreClosed(chat: ThreadInfo?, checkout: String?) {
    chatsClosed(last: chat?.id, in: checkout)
    if let checkout { visitedCheckouts.insert(checkout) }
    if let chat, chat.cwd != checkout { holdsCheckout = false }
  }

  func chatOpened() {
    guard emptied else { return }
    emptied = false
    closedChat = nil
    expanded = false
    if holdsCheckout { checkout = nil }
  }
  /// Keep an external checkout's commit message and tree even after the pin moves.
  @ObservationIgnored var visitedCheckouts = Set<String>()

  /// Move the keyboard into the panel, whatever it shows.
  func takeKeyboard() {
    focused = true
    focusRequests += 1
  }

  // MARK: Panes

  /// Every change to the panes. A file's editor (its caret, scroll position and undo) follows
  /// its tab to another pane, and the file's caret is that of the pane in use.
  private func arrange(_ change: (inout EditorPanes) -> Void) {
    var next = panes
    change(&next)
    guard next != panes else { return }
    layout = next
    settleEditors()
    selected?.use(next.focused)
  }

  private func settleEditors() {
    for doc in docs { doc.keepEditors(for: Set(panes.panes(holding: doc.id))) }
  }

  /// Show `doc` where it is open, else in a new tab of the pane in use.
  func open(_ doc: MarkdownDocument) {
    if self.doc(doc.id) == nil { docs.append(doc) }
    arrange { $0.open(doc.id) }
  }

  func select(_ id: UUID, in pane: UUID? = nil) { arrange { $0.select(id, in: pane) } }
  /// For a click or a keyboard that is already there. `goToPane` brings the keyboard.
  func focusPane(_ id: UUID) { arrange { $0.focus(id) } }

  /// Go to a pane, and take the keyboard along if it was anywhere in the editor: left where it
  /// was, it would type into a pane that isn't the one in use.
  func goToPane(_ id: UUID) {
    let inside = focused || MarkdownPanelHitArea.keyboardIsInside
    focusPane(id)
    if inside { takeKeyboard() }
  }

  func stepPane(_ offset: Int) {
    arrange { $0.step(offset) }
    takeKeyboard()
  }

  /// The new pane shows the same file, so splitting moves nothing: scroll one of them, or open
  /// another file there. Beside the changes, a picture or nothing, it starts empty and offers files.
  func split(_ edge: PaneEdge, pane: UUID? = nil, tab: UUID? = nil) {
    let pane = pane ?? panes.focused
    let tab = tab ?? (panes.changesPane == pane ? nil : panes.pane(pane)?.selected.flatMap(doc).flatMap { $0.isMedia ? nil : $0.id })
    arrange { $0.split(pane, edge, showing: tab) }
    takeKeyboard()
  }

  func move(_ tab: UUID, from: UUID, to: UUID, at zone: PaneDropZone = .center, index: Int? = nil) {
    arrange { if let next = $0.dropping(tab, from: from, at: zone, of: to, index: index) { $0 = next } }
    takeKeyboard()
  }

  /// Show `doc` at `zone` of `pane` (at `index` in its tab bar when given); other tabs it has
  /// stay. With no room for a split it opens like any other file.
  func open(_ doc: MarkdownDocument, at zone: PaneDropZone, of pane: UUID, index: Int? = nil) {
    guard panes.dropping(doc.id, at: zone, of: pane, index: index) != nil else { return open(doc) }
    if self.doc(doc.id) == nil { docs.append(doc) }
    arrange { if let next = $0.dropping(doc.id, at: zone, of: pane, index: index) { $0 = next } }
  }

  /// Close a pane and keep its files, in the pane beside it.
  func dissolvePane(_ id: UUID) {
    arrange { $0.dissolve(id) }
    takeKeyboard()
  }

  func resizePanes(_ divider: UUID, fraction: Double) { arrange { $0.resize(divider, fraction: fraction) } }
  func evenPanes() { arrange { $0.even() } }

  /// Take the tab out of one pane. The file stays open: another pane has it too.
  func closeTab(_ id: UUID, in pane: UUID) {
    arrange { $0.close(id, in: pane) }
    if focused { focusRequests += 1 }
  }

  func remove(_ doc: MarkdownDocument) {
    guard let index = docs.firstIndex(where: { $0 === doc }) else { return }
    doc.close()
    // First, so no pane still names it when it is gone.
    arrange { $0.remove(doc.id) }
    docs.remove(at: index)
    // Its editor had the keyboard; what took its place, or nothing at all, gets it.
    if focused { focusRequests += 1 }
  }

  /// `new` takes the tabs of `old`, a file that was renamed.
  func replace(_ old: MarkdownDocument, with new: MarkdownDocument) {
    guard let index = docs.firstIndex(where: { $0 === old }) else { return }
    docs[index] = new
    arrange { $0.replace(old.id, with: new.id) }
  }

  /// Tabs from the last launch.
  func restore(_ docs: [MarkdownDocument], _ saved: EditorTabs) {
    self.docs = docs
    let ids = Dictionary(docs.compactMap { doc in doc.url.map { ($0.path, doc.id) } }, uniquingKeysWith: { a, _ in a })
    layout = EditorPanes(saved.split, all: docs.map(\.id), selected: saved.selected.flatMap { ids[$0] }) { ids[$0] }
    settleEditors()
    selected?.use(panes.focused)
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
    if terminalFillsContent || readerFillsContent { return Set(workspace.threadIDs) }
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

  var coveredByBoard: Bool { openRambleID != nil || githubProject != nil || gitGraphProject != nil }

  /// The editor, the terminal panel or a file being read fills the window: no pane can be seen, so none may be
  /// typed into or closed.
  var codeHidesPanes: Bool {
    if terminalFillsContent || readerFillsContent { return true }
    guard let dock = markdownDock, showingCode else { return false }
    return dock.alone
  }

  /// The pane being watched, as the window shows it: in Code view that is the one beside the
  /// editor, whatever is zoomed in the split behind it.
  var watchedPane: UUID? {
    workspace.watchedPane(covered: markdownCoveredPanes, ignoringZoom: codeViewPane != nil)
  }

  /// The user asked for a pane (picked a chat, stepped to one, opened a terminal beside one,
  /// handed code to a chat): an editor or terminal panel filling the window makes room for it. Only for that. What happens by itself (an agent closing its browser, a shell
  /// ending, a project switch) must not move the user out of the code; it goes through
  /// `focusComposer` and `focusPaneContent`, which do nothing while the panes are hidden.
  func revealPanes() {
    peek = nil
    terminalFilled = false
    readerExpanded = false
    guard let dock = markdownDock, dock.isShown else { return }
    if dock.expanded { dock.expanded = false }
    if dock.maximized { dock.maximized = false }
  }

  private func leaveCode(_ dock: MarkdownDock) {
    peek = nil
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
  var markdownProjectID: UUID? { activeProjectID ?? newThreadTarget?.id }

  private func dock(for project: UUID) -> MarkdownDock {
    if let dock = markdownDocks[project] { return dock }
    let dock = MarkdownDock()
    markdownDocks[project] = dock
    return dock
  }

  private func present(_ dock: MarkdownDock, focus: Bool = true) {
    // Coming from Agents with the list open on the left: it comes along to the right.
    if showsFiles, columnShown { codeShowsFiles = true }
    peek = nil
    terminalFilled = false
    leaveBoards()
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
  /// `place` puts it at a pane's edge, or in that pane (the one in use when nil).
  func openPanelDocument(
    _ path: String, project: UUID? = nil, line: Int? = nil, from thread: UUID? = nil,
    at place: (zone: PaneDropZone, pane: UUID?)? = nil, index: Int? = nil
  ) {
    // A file of this Mac picked while a remote project is active gets a pane or app of its own.
    guard let pid = project ?? markdownProjectID, projects.first(where: { $0.id == pid })?.isRemote != true else {
      let url = URL(fileURLWithPath: path)
      if CSVTable.isCSV(path) { openInEditor(url) } else { NSWorkspace.shared.open(url) }
      return
    }
    if pid != activeProjectID, projects.contains(where: { $0.id == pid }) { switchProject(pid) }
    let dock = dock(for: pid)
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let show = { (doc: MarkdownDocument) in
      if let place {
        dock.open(doc, at: place.zone, of: place.pane ?? dock.panes.focused, index: index)
      } else {
        dock.open(doc)
      }
    }
    let doc: MarkdownDocument
    if let open = dock.docs.first(where: { $0.url.map { Self.sameFile($0, url) } ?? false }) {
      show(open)
      open.restored = false  // asked for by name: say so if it is gone
      if !open.loaded { open.load() } else if open.loadError != nil { open.reloadFromDisk() }
      doc = open
    } else {
      let created = makeDocument(url, mode: line != nil ? .edit : .preview)
      created.load()
      show(created)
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

  /// Files let go over the editor: the first where it was dropped, the rest right after it.
  func openDropped(
    _ files: [EditorFileDrag], in dock: MarkdownDock, at zone: PaneDropZone, of pane: UUID, index: Int? = nil
  ) {
    guard let project = markdownDocks.first(where: { $0.value === dock })?.key else { return }
    var place: (zone: PaneDropZone, pane: UUID?) = (zone, pane)
    var nextIndex = index
    for file in files {
      openPanelDocument(file.url.path, project: project, line: file.line, from: file.thread, at: place, index: nextIndex)
      nextIndex = index == nil ? nil : dock.panes.current.selected.flatMap { dock.panes.current.tabs.firstIndex(of: $0) }.map { $0 + 1 }
      place = (.center, dock.panes.focused)
    }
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
    guard let pid = markdownProjectID, !refusesRemote(!offersCode) else { return }
    let dock = dock(for: pid)
    let folder = projects.first { $0.id == pid }.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    let title = MarkdownNaming.untitledTitle(taken: dock.docs.filter(\.isUntitled).map(\.title))
    let doc = MarkdownDocument(untitled: title, directory: folder)
    doc.writeBlocker = { [weak self] in self?.writeBlocker(for: $0) }
    wireLanguageServer(doc)
    dock.open(doc)
    present(dock)
  }

  /// A user-picked document may live outside the checkout.
  func choosePanelDocuments(contentTypes: [UTType] = MarkdownPanelActions.contentTypes) {
    let folder = (offersCode ? newThreadTarget : nil).map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    for url in ScratchWindows.chooseFiles(in: folder, contentTypes: contentTypes, multiple: showingCode) {  // Agents shows one at a time
      openDocument(url.path, project: nil)
    }
  }

  /// ⇧⌘M: from the agents to the code and back.
  func toggleMarkdownPanel() {
    if showingCode { hideMarkdownPanel() } else { showCode() }
  }

  /// Code view, with the project's files listed when there is nothing open to show.
  func showCode() {
    guard let pid = markdownProjectID, !refusesRemote(!offersCode) else { return }
    let dock = dock(for: pid)
    present(dock)
    if dock.docs.isEmpty, chromeThread != nil { showFiles() }
  }

  /// The editor is on screen and has the whole window body.
  var editorMaximized: Bool { showingCode && markdownDock?.isShown == true && markdownDock?.maximized == true }

  /// ⇧⌘↩ in Code view, and the button on the editor's tab bar.
  func toggleMaximizedEditor() {
    guard showingCode, let dock = markdownDock else { return }
    coverChat(dock) {
      dock.maximized.toggle()
      peek = nil
    }
  }

  /// Hide Chat / Show Chat.
  func toggleChatBesideEditor() {
    guard showingCode, let dock = markdownDock else { return }
    if dock.expanded, closedChat != nil { return bringBackChat() }
    coverChat(dock) { dock.expanded.toggle() }
  }

  /// The chat that was closed last, while Code view has none open.
  var closedChat: ThreadInfo? {
    guard showingCode, workspace.root == nil, let id = markdownDock?.closedChat,
      let thread = threadInfo(for: id), !thread.archived
    else { return nil }
    return thread
  }

  /// What the rail's chat button brings back: the pane in front, hidden, or the chat closed last.
  var hiddenChat: UUID? { codeHidesPanes ? workspace.active ?? closedChat?.id : nil }

  /// Back beside the code, keyboard included; with nothing to bring back, a new chat.
  func bringBackChat() {
    if readerFillsContent {
      terminalFilled = false
      return toggleReaderExpanded()
    }
    if let id = hiddenChat {
      bringForward(id)
    } else if let project = newThreadTarget {
      openNewSession(in: project)
    }
  }

  /// The new chat beside the code goes away; what was typed stays in its draft.
  func closeNewChatBesideCode() {
    guard showingCode, workspace.root == nil, let dock = markdownDock, !dock.expanded else { return }
    newChatProject = nil
    coverChat(dock) { dock.expanded = true }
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
    if terminalFillsContent { return "Restore Terminal Panel" }
    if showingCode { return editorMaximized ? "Restore Editor" : "Maximize Editor" }
    if readerFillsContent { return "Restore Chats" }
    if reader != nil, FileReaderMarker.hasKeyboard || workspace.threadIDs.count < 2 { return "Expand File" }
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
    if terminalFillsContent { return toggleTerminalFill() }
    if showingCode { return toggleMaximizedEditor() }
    if reader != nil, readerExpanded || FileReaderMarker.hasKeyboard || workspace.threadIDs.count < 2 { return toggleReaderExpanded() }
    if enlargeTitle != nil, let id = selection { toggleZoom(id) }
  }

  // MARK: Editor panes

  /// From the main window with nothing over it, like the other navigation keys.
  private var editorTakesKeys: Bool {
    showingCode && MainWindowFocus.shared.isKey && mainWindowHasKeyboard && !showPalette && mainWindow?.attachedSheet == nil
  }
  var canSplitEditor: Bool { editorTakesKeys && markdownDock?.panes.canSplit == true }
  var canStepEditorPane: Bool { editorTakesKeys && (markdownDock?.panes.count ?? 1) > 1 }

  func splitEditor(_ edge: PaneEdge) {
    guard showingCode, let dock = markdownDock, dock.panes.canSplit else { return }
    peek = nil
    terminalFilled = false
    dock.split(edge)
  }

  func stepEditorPane(by offset: Int) {
    guard showingCode, let dock = markdownDock else { return }
    peek = nil
    terminalFilled = false
    dock.stepPane(offset)
  }

  // MARK: The Changes tab

  /// A checkout can have changes without a chat to receive comments. None beside a chat on a
  /// device: its changes are there.
  func changesThread(in dock: MarkdownDock) -> (cwd: String, thread: UUID?)? {
    dock.showsChanges && offersInspector ? workPlace : nil
  }

  /// ⌘W in Code view, unless the chat beside the code has the keyboard (false): from the
  /// changes back to the files, else close the pane's file (its last takes the pane with it),
  /// and with nothing open leave the code.
  /// Never the window, and nothing the editor covers.
  func closeInEditor() -> Bool {
    guard showingCode, let dock = markdownDock else { return false }
    if peek != nil {  // lying over the file, which must not close behind it
      peek = nil
      return true
    }
    if !codeHidesPanes, MarkdownPanelHitArea.chatHoldsKeyboard { return false }
    if changesThread(in: dock) != nil {
      dock.showsChanges = false
    } else if let doc = dock.selected {
      closeMarkdown(doc, in: dock, pane: dock.panes.focused)
    } else if dock.panes.count > 1 {
      dock.dissolvePane(dock.panes.focused)  // an empty one
    } else {
      hideMarkdownPanel()
    }
    return true
  }

  // MARK: The left column

  /// The column lists files, which it only does outside Code view. Asking there for the chats
  /// leaves what Agents goes back to alone.
  var showsFiles: Bool {
    get { !showingCode && agentsShowFiles }
    set { if !showingCode { agentsShowFiles = newValue } }
  }

  /// The window has room for the column beside the content. Worked out from the two widths
  /// `RootView` measures: a verdict it reported came a layout late, so ⇧⌘M in a small window
  /// asked for a column that was about to give way.
  var columnFits: Bool { windowWidth == 0 || columnWidth <= widestColumn }
  /// The widest the column can be dragged before it would have to give way.
  var widestColumn: CGFloat {
    LeftColumnGeometry.widest(
      window: windowWidth, rail: Theme.railWidth, code: showingCode, chat: markdownDock?.expanded != true,
      files: filesDocked ? filesWidth : 0)
  }

  var columnDocked: Bool { sidebarVisible && columnFits && !editorMaximized }

  /// The column is on screen, beside the content or over it.
  var columnShown: Bool { peek == .column || columnDocked }

  /// Bring the column into view: beside the content where it fits, else over it.
  func showColumn() {
    if peek == .files { peek = nil }  // it would stay over the column
    guard !columnShown else { return }
    if columnFits, !editorMaximized { sidebarVisible = true } else { peek = .column }
  }

  /// ⌃⌘S.
  func toggleColumn() {
    if peek == .column {
      peek = nil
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
    if let removed { forgetReaders { _, path in Git.path(path, isInside: removed) } }
    let known = Set(threads.map(\.cwd) + projects.map(\.path) + markdownDocks.values.flatMap(\.visitedCheckouts))
    func gone(_ cwd: String) -> Bool {
      !known.contains(cwd) || removed.map { cwd == $0 || cwd.hasPrefix($0 + "/") } == true
    }
    if let removed {
      for dock in markdownDocks.values where dock.checkout.map({ $0 == removed || $0.hasPrefix(removed + "/") }) == true {
        dock.checkout = nil
      }
    }
    changeModels = changeModels.filter { cwd, model in !gone(cwd) || model.isOnScreen }
    filePanelStates = filePanelStates.filter { cwd, _ in !gone(cwd) }
    projectCommands = projectCommands.filter { cwd, _ in !gone(cwd) }
    if let removed { TerminalTabStore.shared.forgetFolders(in: removed) }
    if let cwd = gitGraphCWD, gone(cwd) { closeGitGraph() }
    if let map = codeMap, gone(map.cwd) {
      map.cancel()
      codeMap = nil
    }
  }

  /// The checkout being worked in: the one picked in Code view, else that of the chat in front,
  /// else the project's folder. Files, Changes, Go to File and the terminal panel all read this,
  /// so they can't disagree. `thread` is a chat working there, the one in front if it does.
  ///
  /// Always a folder on this Mac. Beside a chat on a device it is the project's checkout here,
  /// which Files then says (`filesElsewhere`), and nil for a project that has none.
  var workPlace: (cwd: String, thread: UUID?)? {
    let front = chromeThread
    _ = markdownDock?.settled
    if showingCode, let picked = markdownDock?.checkout, picked != front?.cwd {
      let there = threads.filter { $0.projectID == activeProjectID && $0.cwd == picked && !$0.archived && !$0.isHidden && !$0.isSubagent }
      return (picked, there.max { $0.updated < $1.updated }?.id)
    }
    if let front, !isRemote(front) { return (front.cwd, front.id) }
    return newThreadTarget.flatMap { $0.isRemote ? nil : ($0.path, nil) }
  }

  /// Said above the Files column when the chat in front, or the project, is on another machine:
  /// what is listed (or missing) isn't what the agent is working on.
  var filesElsewhere: String? {
    let device: String
    if let thread = chromeThread, isRemote(thread) { device = deviceName(thread) }
    else if chromeThread == nil, let project = newThreadTarget, project.isRemote { device = deviceName(project) }
    else { return nil }
    return workPlace == nil
      ? "The files are on \(device). Walrus can’t list them yet; ask the agent about them."
      : "This chat works on \(device). These are the files on this Mac."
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
    defer { saveEditorTabs() }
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
    guard showingCode else {
      showsFiles = true
      return showColumn()
    }
    if filesFit, !editorMaximized {
      peek = nil
      codeShowsFiles = true
    } else {
      peek = .files
    }
  }

  /// ⇧⌘E: the files, and again to put them away (in Agents, for the chats).
  func toggleFiles() {
    guard filesShown else { return showFiles() }
    if !showingCode {
      showsFiles = false
    } else if peek == .files {
      peek = nil
    } else {
      codeShowsFiles = false
    }
  }

  // MARK: Files on the right, in Code view

  /// There is room for them beside the code and its chat. The column gives way first, so it
  /// counts as the strip.
  private var filesFit: Bool {
    windowWidth == 0 || filesWidth <= LeftColumnGeometry.widestFiles(
      window: windowWidth, rail: Theme.railWidth, chat: markdownDock?.expanded != true, column: SessionRail.width)
  }
  /// The widest they can be dragged without the column having to give way.
  var widestFiles: CGFloat {
    LeftColumnGeometry.widestFiles(
      window: windowWidth, rail: Theme.railWidth, chat: markdownDock?.expanded != true,
      column: columnDocked ? columnWidth : SessionRail.width)
  }
  /// They stand beside the code.
  var filesDocked: Bool { showingCode && codeShowsFiles && filesFit && !editorMaximized }
  /// The files are on screen, on whichever side this view has them.
  var filesShown: Bool { showingCode ? filesDocked || peek == .files : showsFiles && columnShown }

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

  /// Close a tab, asking first when it has unsaved edits. A file that another pane has open too
  /// only leaves `pane`.
  func closeMarkdown(_ doc: MarkdownDocument, in dock: MarkdownDock, pane: UUID? = nil) {
    if let pane, dock.panes.panes(holding: doc.id).count > 1 { return dock.closeTab(doc.id, in: pane) }
    guard doc.isDirty else { return removeMarkdown(doc, from: dock) }
    confirmDiscard(doc) { [weak self] proceed in
      if proceed { self?.removeMarkdown(doc, from: dock) }
    }
  }

  func closeOtherMarkdown(than keep: MarkdownDocument, in dock: MarkdownDock, pane: UUID) {
    let others = (dock.panes.pane(pane)?.tabs ?? []).filter { $0 != keep.id }.compactMap(dock.doc)
    func next(_ rest: ArraySlice<MarkdownDocument>) {
      guard let doc = rest.first else {
        dock.select(keep.id, in: pane)
        return
      }
      // Open in another pane too: nothing is lost by closing it here.
      guard doc.isDirty, dock.panes.panes(holding: doc.id).count < 2 else {
        closeMarkdown(doc, in: dock, pane: pane)
        return next(rest.dropFirst())
      }
      dock.select(doc.id, in: pane)
      confirmDiscard(doc) { [weak self] proceed in
        guard proceed else { return }
        self?.removeMarkdown(doc, from: dock)
        next(rest.dropFirst())
      }
    }
    next(others[...])
  }

  func removeMarkdown(_ doc: MarkdownDocument, from dock: MarkdownDock) {
    // With nothing left it is still Code view, as it was, offering what to open next: only the
    // user changes views.
    dock.remove(doc)
  }

  /// "Save changes?" as a sheet on the main window. `done(true)` once saved or discarded.
  private func confirmDiscard(_ doc: MarkdownDocument, done: @escaping (Bool) -> Void) {
    let alert = NSAlert(
      "Save changes to \(doc.title)?",
      "Your changes will be lost if you don't save them.",
      buttons: [doc.isUntitled ? "Save…" : "Save", "Cancel", "Don't Save"], destructive: 2)
    let window = mainWindow
    alert.run(on: window) { response in
      switch response {
      case .alertFirstButtonReturn:
        // Let the alert sheet finish closing before a save panel takes its place.
        DispatchQueue.main.async { MarkdownPanelActions.save(doc, in: window, tidy: true, done: done) }
      case .alertThirdButtonReturn: done(true)
      default: done(false)
      }
    }
  }

  /// Before quitting: save or discard unsaved markdown documents. False cancels the quit.
  func confirmUnsavedMarkdownBeforeQuit() -> Bool {
    let dirty = markdownDocks.values.flatMap { $0.docs.filter(\.isDirty) }
    guard !dirty.isEmpty else { return true }
    let alert = NSAlert(
      dirty.count == 1
        ? "Save changes to \(dirty[0].title) before quitting?"
        : "\(dirty.count) documents have unsaved changes",
      "Your changes will be lost if you don't save them.",
      buttons: ["Save", "Cancel", "Don't Save"], destructive: 2)
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      return saveDirty(dirty)
    case .alertThirdButtonReturn:
      return true
    default:
      if let first = dirty.first { reveal(first) }
      return false
    }
  }

  /// Saves `dirty` synchronously with no window (the panel runs modally). Reveals the first
  /// document that fails or is cancelled and returns false.
  private func saveDirty(_ dirty: [MarkdownDocument]) -> Bool {
    for doc in dirty {
      var saved = false
      MarkdownPanelActions.save(doc, in: nil, blocking: true, tidy: true) { saved = $0 }
      if !saved {
        reveal(doc)
        return false
      }
    }
    return true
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
    guard let dock = markdownDocks[project] else {
      guard beforeClose() else { return false }
      forgetReaders { id, _ in id == project }
      return true
    }
    let dirty = dock.docs.filter(\.isDirty)
    if !dirty.isEmpty {
      let alert = NSAlert(
        dirty.count == 1
          ? "Save changes to \(dirty[0].title)?"
          : "Save changes to \(dirty.count) documents?",
        "They were open in the document panel of the project you're removing.",
        buttons: ["Save", "Don't Save"], destructive: 1)
      if alert.runModal() == .alertFirstButtonReturn, !saveDirty(dirty) { return false }
    }
    guard beforeClose() else { return false }
    forgetReaders { id, _ in id == project }
    markdownDocks[project] = nil
    for doc in dock.docs { doc.close() }
    return true
  }
}
