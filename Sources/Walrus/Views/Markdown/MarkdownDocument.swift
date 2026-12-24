import AppKit
import Foundation
import UniformTypeIdentifiers
import WalrusCore

/// A request to scroll to and mark a 1-based line in the markdown panel's Code editor.
/// A new value (new `id`) for the same line scrolls again, so re-clicking a link re-centers it.
struct MarkdownLineJump: Equatable {
  let id = UUID()
  let line: Int
}

/// One file (or an unsaved new markdown one) open in the editor panel: markdown and CSV with
/// a preview, pictures and PDFs in a viewer (`MediaViewer`), any other text file in the code
/// editor (`CodeEditorView`).
///
/// Unlike notes, nothing is written until the user saves: an agent may still be writing its
/// artifact, and an autosave would race it. A clean document follows the file as the agent
/// rewrites it; one with unsaved edits keeps them and offers to reload instead.
@MainActor
@Observable
final class MarkdownDocument: Identifiable {
  let id = UUID()
  /// Nil until a new document is saved.
  private(set) var url: URL?
  /// Shown for a document without a file, and suggests its file name.
  private(set) var untitledTitle: String
  /// Where Save puts a new document by default (the project folder).
  let defaultDirectory: URL?
  /// Any change to the text once it is on screen (an edit, a replacement from disk) moves
  /// lines, so a line jump made before it would mark, and scroll to, the wrong line when
  /// the editor is next made (switching tabs back): it is dropped.
  var text: String {
    get { buffer.text }
    set {
      if buffer.edit(newValue, csv: isExact), !jumpAwaitsLoad { lineJump = nil }
    }
  }
  private var buffer = FileTextBuffer()
  var textRevision: Int { buffer.revision }
  @ObservationIgnored private var savedTarget: URL?
  private(set) var loaded = false
  /// The file couldn't be read (gone, too big, not text); the editor isn't shown.
  private(set) var loadError: String?
  /// The last save failed.
  private(set) var saveError: String?
  /// The file changed on disk while there were unsaved edits here.
  private(set) var changedOnDisk = false
  /// Bumped whenever the text is replaced from disk (the editor drops its undo history).
  private(set) var reloads = 0
  /// The file isn't there (not written yet, or deleted). Checked again while shown, since
  /// the watcher gives up on a file that stays missing.
  private(set) var missing = false
  /// The disk text the user chose to keep their edits over ("Keep Mine"), so saving over
  /// that version doesn't ask again.
  @ObservationIgnored private var overriddenDisk: String?
  /// The disk version the "changed on disk" banner is about. "Keep Mine" answers for that one,
  /// not for whatever has been written since.
  @ObservationIgnored private var flagged: (text: String, target: URL)?
  /// Bumped by every write, so a Keep Mine read that was started before it is dropped.
  @ObservationIgnored private var saveEpoch = 0
  @ObservationIgnored private var keepMineTask: Task<Void, Never>?
  /// Keep Mine reads still in flight; `diskConflict` (blocking) must not judge before they land.
  @ObservationIgnored private var keepMineRunning = 0
  /// Callers of a save whose disk check (and any overwrite prompt) is still pending. A
  /// second ⌘S joins it, so one document never has two saves or two alerts at once.
  @ObservationIgnored var saveWaiters: [(Bool) -> Void]?
  var mode: EditorMode
  /// A file link belongs to the chat that opened it, even if another split pane has focus.
  var discussionThread: UUID?
  /// Target line from a `file.md:line` link, shown in Code and Split views.
  var lineJump: MarkdownLineJump? {
    didSet { if lineJump == nil { jumpAwaitsLoad = false } }
  }
  /// The jump was asked for before the file's text was here (still loading, or a load that
  /// failed being tried again), so the load that brings the text keeps it.
  @ObservationIgnored private var jumpAwaitsLoad = false

  /// Show 1-based `line` in the source editor, switching out of Preview when needed.
  func jumpTo(line: Int) {
    if mode == .preview { mode = .edit }
    lineJump = MarkdownLineJump(line: max(1, line))
    // A read already on its way (the watcher saw the file change just before the click)
    // brings the text the link was made for, so it doesn't count as a later change.
    jumpAwaitsLoad = !loaded || loadError != nil || reading == readGeneration
  }

  @ObservationIgnored private var watcher: FileWatcher?
  @ObservationIgnored private var readGeneration = 0
  /// The generation of the read still on its way, if any.
  @ObservationIgnored private var reading: Int?

  /// Start an asynchronous read; the returned generation identifies it.
  private func beginRead() -> Int {
    readGeneration += 1
    reading = readGeneration
    return readGeneration
  }

  /// The current read came back (whatever it found). Once a file's text is in, a jump made
  /// while waiting for it is settled, even when the text didn't change.
  private func endRead(_ result: ScratchDocument.DiskRead) {
    reading = nil
    if case .text = result { jumpAwaitsLoad = false }
  }

  init(url: URL, mode: EditorMode = .preview) {
    self.url = url.standardizedFileURL
    untitledTitle = url.lastPathComponent
    defaultDirectory = url.deletingLastPathComponent()
    self.mode = mode
    if isCode, !(isSVG && mode == .preview) { self.mode = .edit }
  }

  init(untitled title: String, directory: URL?) {
    url = nil
    untitledTitle = title
    defaultDirectory = directory
    mode = .edit
    loaded = true
  }

  var isUntitled: Bool { url == nil }
  var isCSV: Bool { url.map { CSVTable.isCSV($0.path) } ?? false }
  /// Shown in the code editor: any saved file without a preview of its own. A document that
  /// has no file yet is markdown until it is saved under another name.
  var isCode: Bool { url.map(Self.isCode) ?? false }
  static func isCode(_ url: URL) -> Bool {
    !CSVTable.isCSV(url.path) && !FileReference.isMarkdown(url.path) && FileViewer.of(url.path) == nil
  }
  /// A picture or PDF: shown, never edited or saved.
  var isMedia: Bool { url.map { FileViewer.of($0.path) != nil } ?? false }
  /// Code that is also a picture: it opens drawn, with its code one click away.
  var isSVG: Bool { url.map { FileViewer.isSVG($0.path) } ?? false }
  /// What a picture or PDF is shown in, once it has been read.
  private(set) var media: MediaViewer?
  /// What an SVG's preview is drawn in.
  @ObservationIgnored private(set) lazy var drawing = MediaViewer(pdf: false)
  /// The SVG as it stands can't be drawn.
  var drawingFailed = false
  @ObservationIgnored private var mediaRead: Task<MediaRead, Never>?
  /// The viewer on screen, if that is what the tab shows.
  var shownViewer: MediaViewer? {
    guard loaded, loadError == nil else { return nil }
    return isMedia ? media : isSVG && mode == .preview && !drawingFailed ? drawing : nil
  }
  /// The code editor is what its tab shows: not while it is read, or when it can't be.
  var showsCodeEditor: Bool { isCode && loaded && loadError == nil && !(isSVG && mode == .preview) }
  /// Compared byte for byte. Two spellings of an accent are the same prose, but in code and
  /// data they are an edit that has to be saved.
  private var isExact: Bool { isCSV || isCode }
  var language: Language { url.map { Language.detect(path: $0.path) } ?? .markdown }

  /// The code editor's views, kept with the document so switching tabs keeps the caret, the
  /// scroll position and the undo history: one per pane showing the file, all on one text. They
  /// live as long as the document, because undo steps name the view they were typed in.
  @ObservationIgnored private(set) var editors: [CodeEditorHost] = []
  /// The one in use: its caret is `caret`, and it is what menus and agent hand-offs act on.
  @ObservationIgnored private var usedEditor: CodeEditorHost?
  var editor: CodeEditorHost {
    if let usedEditor { return usedEditor }
    let host = CodeEditorHost(self)
    editors.append(host)
    usedEditor = host
    return host
  }
  /// The language server helping with this file, while there is one (`LanguageServers`).
  @ObservationIgnored weak var server: LanguageServerClient?
  @ObservationIgnored private var homes: Set<UUID> = []
  /// The pane `use` named, which may have no view of the file yet.
  @ObservationIgnored private var usedPane: UUID?
  /// Panes it is on screen in, so the server is told when the last one goes.
  @ObservationIgnored var mounts = 0

  /// `pane`'s own view of the text: the one it has, else one whose pane is gone (a tab that was
  /// moved brings its editor along), else another on the same text, at the same place.
  func editor(in pane: UUID) -> CodeEditorHost {
    let first = editor
    if let own = editors.first(where: { $0.pane == pane }) { return own }
    // A pane the tab has just left draws once more on its way out.
    guard homes.contains(pane) else { return first }
    let host = editors.first { $0.pane == nil } ?? {
      let new = CodeEditorHost(self, beside: first)
      editors.append(new)
      return new
    }()
    host.pane = pane
    if pane == usedPane, host !== usedEditor {
      usedEditor = host
      DispatchQueue.main.async { host.caretMoved() }  // not while the view that asked is drawn
    }
    return host
  }

  /// `panes` are the ones with a tab for this file now. The editors of others are free.
  func keepEditors(for panes: Set<UUID>) {
    homes = panes
    for host in editors where host.pane.map({ !panes.contains($0) }) == true {
      host.pane = nil
      host.ask.remove()  // a question asked there goes on in a pane that still has the file
    }
    if usedPane.map(panes.contains) == false { usedPane = nil }
    // The one in use has gone, and another pane still shows the file.
    if let usedEditor, usedEditor.pane == nil, let other = editors.first(where: { $0.pane != nil }) {
      self.usedEditor = other
      other.caretMoved()
    }
  }

  func uses(_ host: CodeEditorHost) -> Bool { usedEditor === host }

  /// `pane` has the user's attention. Its view is made now if it is yet to be shown there. (The
  /// very first is made when the file is.)
  func use(_ pane: UUID) {
    usedPane = pane
    guard isCode, !editors.isEmpty else { return }
    let host = editor(in: pane)
    guard host !== usedEditor else { return }
    usedEditor = host
    host.caretMoved()
  }
  /// The lines the caret or selection is on, for the status bar and agent hand-offs. Set
  /// only when it changes, so moving along a line redraws nothing.
  var caret = EditorCaret()
  /// Marks against the committed version (`CodeEditorHost.refreshMarks`).
  var changes: [LineChange] = []
  /// The text revision `changes` was measured on. Typing moves lines before the marks
  /// follow, and a mark for other text must not be acted on.
  @ObservationIgnored var changesRevision = -1
  /// What the language server says is wrong, top to bottom.
  var problems: [EditorProblem] = []
  /// Whether a language server is helping with this file, for the status bar.
  var languageStatus = EditorLanguageStatus.none
  /// Reopened from the last launch and not shown yet: a file gone since then is closed
  /// quietly instead of greeting the user with an error.
  @ObservationIgnored var restored = false
  /// The line to put the caret on once a restored file is first shown.
  @ObservationIgnored var restoredLine: Int?
  /// Only read, in Agents (`FileReader`): its text can be selected and copied.
  @ObservationIgnored var readOnly = false
  /// Go to definition and back, which open other files.
  @ObservationIgnored var editorActions: EditorActions?
  @ObservationIgnored var onSaved: ((MarkdownDocument) -> Void)?
  /// Save As gave it another file.
  @ObservationIgnored var onMoved: ((MarkdownDocument) -> Void)?
  @ObservationIgnored var onClose: ((MarkdownDocument) -> Void)?
  /// "Ask Agent" is open at the selection. On the document, so switching tabs keeps it.
  var asking = false { didSet { if !asking { askTarget = nil } } }
  /// Who the user picked there, for as long as it is open. Nil goes to the chat in front.
  var askTarget: AppModel.EditorAskTarget?
  /// The pane it was opened in. With the file on show in two, the question is about that one's
  /// selection.
  var askPane: UUID?
  /// Bumped to open it, or to give it the keyboard when it already is.
  var askRequests = 0 {
    didSet {
      askPane = usedEditor?.pane
      asking = true
    }
  }
  /// The request the keyboard was last given for: a card that only comes back on screen (its
  /// pane had no room for a while) mustn't take it from where the user is.
  @ObservationIgnored var askServed = 0
  /// What was typed there and not sent yet. On the document, so switching tabs keeps it.
  var askText = "" {
    didSet { if askText != oldValue, let url { onAskText?(url.path, askText) } }
  }
  /// It is being handed over, and why the last try failed. Here because the card can be closed
  /// meanwhile, and the question must be neither sent twice nor lost quietly.
  var askWorking = false
  var askError: String?
  @ObservationIgnored var onAskText: ((String, String) -> Void)?
  /// Says why a file can't be written right now (its worktree is missing or being removed).
  /// Saving would recreate the folder and leave it in the way of the real one.
  @ObservationIgnored var writeBlocker: ((URL) -> String?)?
  /// The text on screen is the document's real content, so writing it can't blank a file
  /// that failed to load or hasn't loaded yet.
  var canSave: Bool { isUntitled || (loaded && loadError == nil && !isMedia) }
  /// Unsaved edits. A new document counts once it has any text.
  var isDirty: Bool { isUntitled ? !text.isEmpty : (loaded && loadError == nil && buffer.isDirty) }
  var title: String { url?.lastPathComponent ?? untitledTitle }
  var directory: URL? { url?.deletingLastPathComponent() ?? defaultDirectory }
  /// Relative links in the preview resolve from here.
  var baseDirectory: String { directory?.path ?? Paths.home }

  /// Reads the file off the main thread (snapshot runs read inline so the first frame has it).
  func load() {
    guard let url, !loaded, watcher == nil else { return }
    if let restoredLine, isCode { jumpTo(line: restoredLine) }
    if isMedia {
      readMedia()
      return watch()
    }
    if Snapshots.requested != nil {
      accept(ScratchDocument.read(url))
    } else {
      let generation = beginRead()
      Task { [weak self] in
        let result = await Task.detached(priority: .userInitiated) { ScratchDocument.read(url) }.value
        guard let self, self.readGeneration == generation else { return }
        self.accept(result)
        self.endRead(result)
      }
    }
    watch()
  }

  /// Stop watching (the tab closed).
  func close() {
    watcher?.cancel()
    watcher = nil
    readGeneration += 1
    mediaRead?.cancel()
    media = nil
    onClose?(self)
    for editor in editors { editor.close() }
  }

  private func watch() {
    guard let url else { return }
    watcher?.cancel()
    watcher = FileWatcher(path: url.path) { [weak self] in self?.diskChanged() }
  }

  private func diskChanged() {
    guard let url else { return }
    if isMedia { return readMedia() }
    let generation = beginRead()
    Task { [weak self] in
      let result = await Task.detached(priority: .utility) { ScratchDocument.read(url) }.value
      guard let self, self.readGeneration == generation, self.url == url else { return }
      defer { self.endRead(result) }
      guard self.loaded else { return self.accept(result) }
      guard case .text(let disk, let target) = result else {
        // Keep unsaved work recoverable. A clean CSV grid must stop offering its old cells.
        self.flagged = nil
        if self.isDirty || (result == .missing && !self.isCSV) {
          self.missing = result == .missing
          self.changedOnDisk = true
        } else {
          self.accept(result)
        }
        return
      }
      self.missing = false
      // Our own saves fire the watcher too; they match what was saved.
      guard self.savedTarget != target || self.loadError != nil
        || !FileTextBuffer.matches(disk, self.buffer.savedText, csv: self.isExact) else { return }
      if self.isDirty {
        self.flagged = (disk, target)
        self.changedOnDisk = true
      } else {
        self.replace(with: disk, target: target)
      }
    }
  }

  /// Read a picture or PDF, and again each time it is rewritten.
  private func readMedia() {
    guard let url else { return }
    let generation = beginRead()
    mediaRead?.cancel()
    let read = Task.detached(priority: .userInitiated) { MediaRead.read(url) }
    mediaRead = read
    Task { [weak self] in
      let result = await read.value
      guard let self, self.readGeneration == generation, self.url == url else { return }
      self.reading = nil
      self.accept(result)
    }
  }

  private func accept(_ result: MediaRead) {
    loaded = true
    if case .failed(let error, let gone) = result.content {
      missing = gone
      loadError = error
      return
    }
    let viewer = media ?? MediaViewer(pdf: url.map { FileViewer.of($0.path) == .pdf } ?? false)
    switch result.content {
    case .failed: return
    case .picture(let image): viewer.show(image, bytes: result.bytes)
    case .pdf(let pdf): viewer.show(pdf, bytes: result.bytes)
    }
    missing = false
    loadError = nil
    restored = false
    media = viewer
  }

  private func accept(_ result: ScratchDocument.DiskRead) {
    loaded = true
    let name = title
    missing = result == .missing
    switch result {
    case .text(let disk, let target):
      replace(with: disk, target: target)
    case .missing: loadError = "\(name) doesn't exist yet, or was deleted"
    case .tooLarge: loadError = "\(name) is too large to open here (over \(ScratchDocument.maxBytes / 1_000_000) MB)"
    case .unreadable: loadError = "\(name) isn't a UTF-8 text file"
    }
  }

  private func replace(with disk: String, target: URL) {
    savedTarget = target
    loadError = nil
    restored = false
    restoredLine = nil
    changedOnDisk = false
    flagged = nil
    overriddenDisk = nil
    if buffer.load(disk, csv: isExact) {
      if !jumpAwaitsLoad { lineJump = nil }
      reloads += 1
    }
    // The text a waiting jump was for is here now; a later change drops it.
    jumpAwaitsLoad = false
  }

  /// Take the file's current contents, dropping unsaved edits.
  func reloadFromDisk() {
    guard let url else { return }
    if isMedia {
      readMedia()
      return watch()  // it may have given up while the file was missing
    }
    let generation = beginRead(), asked = textRevision
    Task { [weak self] in
      let result = await Task.detached(priority: .userInitiated) { ScratchDocument.read(url) }.value
      guard let self, self.readGeneration == generation, self.url == url else { return }
      // Typed while the file was being read: that is newer than the request to drop edits.
      if self.isDirty, self.textRevision != asked {
        self.endRead(result)
        self.flagged = if case .text(let disk, let target) = result { (disk, target) } else { nil }
        self.changedOnDisk = true
        return
      }
      self.accept(result)
      self.endRead(result)
      // The watcher may have given up while the file was missing or being replaced.
      if case .text = result { self.watch() }
    }
  }

  /// A missing file came back (an agent wrote it after the link was clicked, or recreated
  /// it): load it if there's nothing to lose, else start watching and flag the change.
  func recheckMissing() {
    guard missing, let url, FileManager.default.fileExists(atPath: url.path) else { return }
    if loadError != nil || !isDirty {
      reloadFromDisk()
    } else {
      missing = false
      flagged = nil
      changedOnDisk = true
      watch()
    }
  }

  /// Keep the edits on screen and stop offering the disk version (the next save replaces it).
  /// The banner goes at once; the file is read off the main thread, and a save that starts
  /// meanwhile waits for it (`diskConflictAsync`) so it can't ask about a version just kept.
  func keepMine() {
    changedOnDisk = false
    if let flagged {
      savedTarget = flagged.target
      overriddenDisk = flagged.text
      self.flagged = nil
      return
    }
    guard let url else { return }
    let epoch = saveEpoch
    let previous = keepMineTask
    keepMineRunning += 1
    keepMineTask = Task { [weak self] in
      defer { self?.keepMineRunning -= 1 }
      await previous?.value
      let result = await Task.detached(priority: .userInitiated) { ScratchDocument.read(url) }.value
      // A save in between made its own text the saved one; this read is older than that.
      guard let self, self.saveEpoch == epoch, self.url == url,
        case .text(let disk, let target) = result else { return }
      self.savedTarget = target
      self.overriddenDisk = disk
    }
  }

  /// The file holds something other than what this document last loaded or saved (an agent
  /// wrote it since), and the user hasn't chosen to keep their edits over that version.
  /// Reads the file on the calling thread: only for quit, where the user is already waiting
  /// on a modal; ⌘S uses `diskConflictAsync`.
  func diskConflict() -> Bool {
    guard let url else { return false }
    let result = ScratchDocument.read(url)
    // Keep Mine was just chosen and its own read hasn't landed: this read stands in for it.
    if keepMineRunning > 0, case .text(let disk, let target) = result {
      savedTarget = target
      overriddenDisk = disk
    }
    return conflict(for: result)
  }

  /// `diskConflict` with the read off the main thread. It judges the file against the
  /// document's state when the read lands, so typing during the read isn't lost track of.
  func diskConflictAsync() async -> Bool {
    await keepMineTask?.value
    guard let url else { return false }
    let result = await Task.detached(priority: .userInitiated) { ScratchDocument.read(url) }.value
    return conflict(for: result)
  }

  private func conflict(for result: ScratchDocument.DiskRead) -> Bool {
    switch result {
    case .text(let disk, _):
      return !FileTextBuffer.matches(disk, buffer.savedText, csv: isExact)
        && overriddenDisk.map { FileTextBuffer.matches(disk, $0, csv: isExact) } != true
    case .missing: return false  // saving recreates it
    case .tooLarge, .unreadable: return true
    }
  }

  /// Write to the document's file. Returns false (with `saveError` set) on failure; a new
  /// document has no file yet, so callers go through `MarkdownPanelActions.save` instead.
  @discardableResult
  func write() -> Bool {
    guard let url else { return false }
    return write(to: url)
  }

  /// Write the text to `dest` and make it this document's file.
  @discardableResult
  func write(to dest: URL) -> Bool {
    guard canSave else { return false }
    let dest = dest.standardizedFileURL
    if let blocked = writeBlocker?(dest) {
      saveError = blocked
      return false
    }
    let snapshot = text
    // A read already in flight is older than this save; don't let it land afterwards.
    readGeneration += 1
    saveEpoch += 1
    do {
      // A folder that is gone was removed with its worktree or branch. Making it again would
      // leave a stray folder where the checkout has to come back.
      guard FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path) else {
        saveError = "Its folder no longer exists. Use Save As to keep your edits."
        return false
      }
      let expected = url == dest ? savedTarget : nil
      savedTarget = try ScratchFile.write(snapshot, to: dest, expectedTarget: expected)
    } catch {
      saveError = "Couldn't save: \(error.localizedDescription)"
      return false
    }
    saveError = nil
    changedOnDisk = false
    missing = false
    overriddenDisk = nil
    flagged = nil
    let moved = url != dest
    if moved { onMoved?(self) }
    let wasCode = isCode
    url = dest
    if wasCode, !isCode {
      // Its editor goes off screen for good, and `close()` won't know it had one. What it shows
      // holds the document, which holds it.
      asking = false
      for editor in editors { editor.close() }
    }
    buffer.saved(snapshot, csv: isExact)
    loadError = nil
    loaded = true
    onSaved?(self)
    if moved {
      watch()
      if isCode { mode = .edit }
      if isMedia { reloadFromDisk() }  // text saved under a picture's name
    }
    return true
  }

  /// What Settings > Editor asks of a save, as an edit ⌘Z takes back. Code only: two spaces at
  /// the end of a markdown line are a line break, and in a CSV they are data.
  /// `dest` counts as well as the file it was: Save As can turn one into the other.
  func tidy(for dest: URL? = nil) {
    // Not what is on screen: an SVG can be saved while it is drawn.
    if isCode, loaded, loadError == nil, dest.map(Self.isCode) != false { editor.tidy() }
  }

  /// Suggested file name for Save: a new document's first heading, else its title.
  var suggestedFileName: String {
    if let url { return url.lastPathComponent }
    return MarkdownNaming.fileName(for: MarkdownNaming.headingTitle(text) ?? untitledTitle)
  }
}

/// Saving, with the save panel when a document has no file yet.
@MainActor
enum MarkdownPanelActions {
  nonisolated static var contentTypes: [UTType] {
    [UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText, .plainText]
  }

  /// Save in place, or ask where for a new document. `done` gets whether it was saved.
  /// Nothing is written for a document without edits (so ⌘S can't revert an agent's newer
  /// version), and overwriting a version the user hasn't seen asks first.
  ///
  /// The disk check runs off the main thread, so `done` can come later. `blocking` keeps the
  /// synchronous check for quit and project removal, which need the answer before they return.
  ///
  /// `tidy` is for the user's own Save: a file written on the way to something else (handed to
  /// an agent) is written as it is.
  static func save(
    _ doc: MarkdownDocument, in window: NSWindow?, blocking: Bool = false, tidy: Bool = false,
    done: @escaping (Bool) -> Void = { _ in }
  ) {
    /// Settings > Editor's edits are part of what is written, so they are made at the last moment.
    func write() -> Bool {
      if tidy { doc.tidy() }
      return doc.write()
    }
    guard doc.canSave else { return done(false) }
    if doc.isUntitled { return saveAs(doc, in: window, done: done) }
    guard doc.isDirty else { return done(true) }
    if doc.saveWaiters != nil {
      // A blocking caller (quit) can't wait for the pending save; it reveals the document.
      if blocking { return done(false) }
      doc.saveWaiters?.append(done)
      return
    }
    doc.saveWaiters = [done]
    func finish(_ saved: Bool) {
      let waiters = doc.saveWaiters ?? []
      doc.saveWaiters = nil
      for waiter in waiters { waiter(saved) }
    }
    func proceed(_ conflict: Bool) {
      // Saved, reloaded or closed while the file was being read.
      guard doc.canSave else { return finish(false) }
      guard doc.isDirty else { return finish(true) }
      guard conflict else { return finish(write()) }
      let alert = NSAlert(
        "\(doc.title) changed on disk",
        "Something else (perhaps an agent) wrote this file after you opened it. Saving replaces that version with yours.",
        buttons: ["Cancel", "Overwrite"], destructive: 1)
      alert.run(on: window) { response in
        finish(response == .alertSecondButtonReturn ? write() : false)
      }
    }
    if blocking { return proceed(doc.diskConflict()) }
    Task { @MainActor in proceed(await doc.diskConflictAsync()) }
  }

  /// Ask for a location (defaulting to the project folder) and save there. The panel is a
  /// sheet on the window when there is one, so the rest of the app stays visible.
  static func saveAs(_ doc: MarkdownDocument, in window: NSWindow?, done: @escaping (Bool) -> Void = { _ in }) {
    guard doc.canSave else { return done(false) }
    let panel = NSSavePanel()
    panel.title = doc.isUntitled ? "Save File" : "Save As"
    panel.nameFieldStringValue = doc.suggestedFileName
    panel.directoryURL = doc.directory
    panel.canCreateDirectories = true
    // A code file keeps whatever extension it is given; there is no one type to hold it to.
    if !doc.isCode { panel.allowedContentTypes = doc.isCSV ? [.commaSeparatedText] : contentTypes }
    panel.allowsOtherFileTypes = true
    panel.isExtensionHidden = false
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK, let dest = panel.url else { return done(false) }
      doc.tidy(for: dest)
      done(doc.write(to: dest))
    }
    if let window, window.attachedSheet == nil {
      panel.beginSheetModal(for: window, completionHandler: finish)
    } else {
      finish(panel.runModal())
    }
  }
}

extension NSAlert {
  /// Builds an alert with an optional destructive button index in `buttons`.
  convenience init(
    _ title: String, _ message: String, style: NSAlert.Style = .warning,
    buttons: [String] = [], destructive: Int? = nil
  ) {
    self.init()
    alertStyle = style
    messageText = title
    informativeText = message
    for (i, label) in buttons.enumerated() {
      let button = addButton(withTitle: label)
      if i == destructive { button.hasDestructiveAction = true }
    }
  }

  /// A sheet on `window` when it can take one, else modal. `handle` gets the answer either way.
  @MainActor func run(on window: NSWindow?, _ handle: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
    if let window, window.attachedSheet == nil {
      beginSheetModal(for: window, completionHandler: handle)
    } else {
      handle(runModal())
    }
  }
}
