import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// A project's editor panel: its open files (tabs; markdown, CSV and code) and how it is
/// shown. "Markdown" in these names is where it started. Not persisted; documents are files, and unsaved ones are confirmed before quitting.
@MainActor
@Observable
final class MarkdownDock {
  var docs: [MarkdownDocument] = []
  var selectedID: UUID?
  var visible = false
  /// Fills the whole workspace instead of its right side.
  var expanded = false
  /// The user's own width (fraction of the workspace), nil follows the layout.
  var widthFraction: Double?
  /// The user last clicked in the panel: its shortcuts (⌘S) win over a note pane's.
  var focused = false
  /// Bumped to move keyboard focus into the panel (a document was opened or made).
  var focusRequests = 0

  var selected: MarkdownDocument? { docs.first { $0.id == selectedID } ?? docs.last }
  var isShown: Bool { visible && !docs.isEmpty }
  var hasUnsaved: Bool { docs.contains(where: \.isDirty) }
  /// The user's width, else half the workspace once there is code to read: lines of code need
  /// more room than the prose the default was made for.
  var preferredFraction: Double? { widthFraction ?? (docs.contains(where: \.isCode) ? 0.5 : nil) }
}

/// What the markdown panel covers, with the layout it was measured on (`MarkdownDockHost`
/// reports it a view update after the layout changes). A report for another project or
/// another arrangement of panes says nothing about this one.
struct MarkdownCoverage: Equatable {
  struct Layout: Equatable {
    var project: UUID?
    var root: WorkspaceNode?
    var zoomed: UUID?
  }
  var layout: Layout?
  var panes: Set<UUID> = []
}

extension AppModel {
  /// The active project's markdown panel, if it has ever had one.
  var markdownDock: MarkdownDock? { markdownProjectID.flatMap { markdownDocks[$0] } }

  /// The layout the window shows now, as `MarkdownCoverage` keys it.
  var markdownCoverageLayout: MarkdownCoverage.Layout {
    MarkdownCoverage.Layout(project: markdownProjectID, root: workspace.root, zoomed: workspace.zoomed)
  }

  /// Panes of the active workspace lying under the markdown panel right now. A chat there
  /// isn't being watched. Empty while the panel hasn't measured the current layout (see
  /// `markdownCoveragePending`). Setting it reports coverage for the current layout.
  var markdownCoveredPanes: Set<UUID> {
    get { markdownCoverage.layout == markdownCoverageLayout ? markdownCoverage.panes : [] }
    set { markdownCoverage = MarkdownCoverage(layout: markdownCoverageLayout, panes: newValue) }
  }

  /// The panel is up over a layout it hasn't reported on yet (just after a project switch, a
  /// pane opening or a zoom), so which panes it hides is unknown. Visibility isn't settled
  /// until it reports: a chat under it must not be marked read in the meantime.
  var markdownCoveragePending: Bool {
    markdownDock?.isShown == true && markdownCoverage.layout != markdownCoverageLayout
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
    revealWorkspace()
    if focus {
      dock.focused = true
      dock.focusRequests += 1
    }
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

  /// The top bar's button and ⇧⌘M: hide the panel, show it again, or, with nothing open,
  /// list the project's files to pick from (a new document when there is no chat to list for).
  func toggleMarkdownPanel() {
    if let dock = markdownDock, dock.isShown {
      hideMarkdownPanel()
    } else if let dock = markdownDock, !dock.docs.isEmpty {
      present(dock)
    } else if chromeThread != nil {
      leaveBoards()
      openInspector(.files)
    } else {
      newMarkdown()
    }
  }

  /// The keyboard is being moved into a pane (navigation, a composer focus request): the panel
  /// stays on screen but stops claiming ⌘S, ⇧⌘P, Esc and ⌘W, which `focused` decides and which
  /// would otherwise keep going to it until the user clicked into the panel and out again.
  func releaseMarkdownFocus() {
    guard let dock = markdownDock, dock.focused else { return }
    dock.focused = false
  }

  /// Slide the panel away. Its documents stay open (unsaved edits included).
  func hideMarkdownPanel() {
    guard let dock = markdownDock, dock.visible else { return }
    dock.focused = false
    withAnimation(Self.markdownAnimation) {
      dock.visible = false
      dock.expanded = false
    }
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
    if dock.docs.count == 1 {
      // The last tab: slide the panel out first so its content doesn't vanish mid-animation.
      dock.focused = false
      withAnimation(Self.markdownAnimation) {
        dock.visible = false
        dock.expanded = false
      }
      dock.docs.removeAll()
      dock.selectedID = nil
      if let id = selection { focusComposer(id) }
      return
    }
    dock.docs.remove(at: index)
    if dock.selectedID == doc.id {
      dock.selectedID = dock.docs[min(index, dock.docs.count - 1)].id
    }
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
  func discardMarkdownDock(for project: UUID) -> Bool {
    guard let dock = markdownDocks[project] else { return true }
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
    markdownDocks[project] = nil
    for doc in dock.docs { doc.close() }
    return true
  }
}
