import AppKit
import Foundation
import UniformTypeIdentifiers
import WalrusCore

/// 1-based. A new `id` for the same line scrolls again.
struct MarkdownLineJump: Equatable {
  let id = UUID()
  let line: Int
}

/// One file (or an unsaved new markdown one) open in the editor panel: markdown and CSV with a
/// preview, pictures and PDFs in a viewer (`MediaViewer`), other text in `CodeEditorView`.
///
/// Unlike notes, nothing is written until the user saves: an agent may still be writing its
/// artifact, and an autosave would race it. A clean document follows the file as the agent rewrites
/// it; one with unsaved edits keeps them and offers to reload.
@MainActor
@Observable
final class MarkdownDocument: Identifiable {
  let id = UUID()
  /// Nil until a new document is saved.
  private(set) var url: URL?
  /// Shown for a document without a file, and suggests its file name.
  private(set) var untitledTitle: String
  /// Where Save puts a new document by default.
  let defaultDirectory: URL?
  /// Any change to the text once on screen moves lines, so a line jump made before it would mark
  /// the wrong line when the editor is next made: it is dropped.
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
  /// Gone, too big, or not text; the editor isn't shown.
  private(set) var loadError: String?
  private(set) var saveError: String?
  /// The file changed on disk while there were unsaved edits here.
  private(set) var changedOnDisk = false
  /// Why a changed-on-disk replacement cannot be opened here (unreadable or too large).
  private(set) var diskError: String?
  /// Bumped whenever the text is replaced from disk (the editor drops its undo history).
  private(set) var reloads = 0
  /// Not written yet, or deleted. Checked while shown: the watcher gives up on a missing file.
  private(set) var missing = false
  /// The disk text the user kept their edits over ("Keep Mine"), so saving doesn't ask again.
  @ObservationIgnored private var overriddenDisk: String?
  /// The disk version the banner is about: "Keep Mine" answers for that one only.
  @ObservationIgnored private var flagged: (text: String, target: URL)?
  /// Bumped by every write, so a Keep Mine read started before it is dropped.
  @ObservationIgnored private var saveEpoch = 0
  @ObservationIgnored private var keepMineTask: Task<Void, Never>?
  /// Keep Mine reads in flight; `diskConflict` (blocking) must not judge before they land.
  @ObservationIgnored private var keepMineRunning = 0
  /// Callers of a save whose disk check (and any overwrite prompt) is pending. A second ⌘S joins
  /// it, so one document never has two saves or two alerts at once.
  @ObservationIgnored var saveWaiters: [(Bool) -> Void]?
  var mode: EditorMode
  /// A file link belongs to the chat that opened it, even if another split pane has focus.
  var discussionThread: UUID?
  /// From a `file.md:line` link, shown in Code and Split views.
  var lineJump: MarkdownLineJump? {
    didSet { if lineJump == nil { jumpAwaitsLoad = false } }
  }
  /// Asked for before the text was here, so the load that brings it keeps the jump.
  @ObservationIgnored private var jumpAwaitsLoad = false

  /// Shows 1-based `line` in the source editor, leaving Preview when needed.
  func jumpTo(line: Int) {
    if mode == .preview { mode = .edit }
    lineJump = MarkdownLineJump(line: max(1, line))
    // A read already on its way brings the text the link was made for.
    jumpAwaitsLoad = !loaded || loadError != nil || reading == readGeneration
  }

  @ObservationIgnored private var watcher: FileWatcher?
  @ObservationIgnored private var readGeneration = 0
  /// The generation of the read still on its way, if any.
  @ObservationIgnored private var reading: Int?

  /// The returned generation identifies the read.
  private func beginRead() -> Int {
    readGeneration += 1
    reading = readGeneration
    return readGeneration
  }

  /// Once a file's text is in, a waiting jump is settled, even when the text didn't change.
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
  /// Any saved file without a preview of its own. An unsaved document is markdown.
  var isCode: Bool { url.map(Self.isCode) ?? false }
  static func isCode(_ url: URL) -> Bool {
    !CSVTable.isCSV(url.path) && !FileReference.isMarkdown(url.path) && FileViewer.of(url.path) == nil
  }
  /// Shown, never edited or saved.
  var isMedia: Bool { url.map { FileViewer.of($0.path) != nil } ?? false }
  /// Code that is also a picture: it opens drawn, with its code one click away.
  var isSVG: Bool { url.map { FileViewer.isSVG($0.path) } ?? false }
  private(set) var media: MediaViewer?
  @ObservationIgnored private(set) lazy var drawing = MediaViewer(pdf: false)
  /// The SVG as it stands can't be drawn.
  var drawingFailed = false
  @ObservationIgnored private var mediaRead: Task<MediaRead, Never>?
  /// The viewer on screen, if that is what the tab shows.
  var shownViewer: MediaViewer? {
    guard loaded, loadError == nil else { return nil }
    return isMedia ? media : isSVG && mode == .preview && !drawingFailed ? drawing : nil
  }
  /// Not while it is read, when it can't be, or while showing a preview.
  var showsCodeEditor: Bool { !isMedia && loaded && loadError == nil && (isCode ? !(isSVG && mode == .preview) : mode != .preview) }
  /// Byte for byte: in code and data, another spelling of an accent is an edit to save.
  private var isExact: Bool { isCSV || isCode }
  var language: Language { url.map { Language.detect(path: $0.path) } ?? .markdown }

  /// The code editor's views, kept with the document so switching tabs keeps the caret, scroll
  /// position and undo history: one per pane showing the file, all on one text. They live as long
  /// as the document, because undo steps name the view they were typed in.
  @ObservationIgnored private(set) var editors: [CodeEditorHost] = []
  /// The one in use: its caret is `caret`, and menus and agent hand-offs act on it.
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

  /// `pane`'s own view of the text: the one it has, else one whose pane is gone (a moved tab brings
  /// its editor along), else another on the same text, at the same place.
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

  /// `panes` are the ones with a tab for this file. The editors of others are free.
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

  /// Makes its view now if not yet shown there. (The very first is made when the file is.)
  func use(_ pane: UUID) {
    usedPane = pane
    guard !isMedia, !editors.isEmpty else { return }
    let host = editor(in: pane)
    guard host !== usedEditor else { return }
    usedEditor = host
    host.caretMoved()
  }
  /// Set only when it changes, so moving along a line redraws nothing.
  var caret = EditorCaret()
  /// Marks against the committed version (`CodeEditorHost.refreshMarks`).
  var changes: [LineChange] = []
  /// Typing moves lines before the marks follow: a mark for other text must not be acted on.
  @ObservationIgnored var changesRevision = -1
  /// What the language server reports, top to bottom.
  var problems: [EditorProblem] = []
  var languageStatus = EditorLanguageStatus.none
  /// Restored and not shown yet: a file gone since is closed quietly, without an error.
  @ObservationIgnored var restored = false
  /// Where to put the caret once a restored file is first shown.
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
  /// Who the user picked there, while it is open. Nil goes to the chat in front.
  var askTarget: AppModel.EditorAskTarget?
  /// The pane it was opened in, whose selection the question is about.
  var askPane: UUID?
  /// Bumped to open it, or give it the keyboard when already open.
  var askRequests = 0 {
    didSet {
      askPane = usedEditor?.pane
      asking = true
    }
  }
  /// The last request served: a card coming back on screen mustn't take the keyboard.
  @ObservationIgnored var askServed = 0
  /// Typed there and not sent. On the document, so switching tabs keeps it.
  var askText = "" {
    didSet { if askText != oldValue, let url { onAskText?(url.path, askText) } }
  }
  /// It is being handed over, and why the last try failed. Here because the card can be closed
  /// meanwhile, and the question must be neither sent twice nor lost quietly.
  var askWorking = false
  var askError: String?
  @ObservationIgnored var onAskText: ((String, String) -> Void)?
  /// Why a file can't be written now (its worktree is missing or being removed). Saving would
  /// recreate the folder and leave it in the way of the real one.
  @ObservationIgnored var writeBlocker: ((URL) -> String?)?
  /// The text is the file's real content, so writing it can't blank one that failed to load.
  var canSave: Bool { isUntitled || (loaded && loadError == nil && !isMedia) }
  /// Asking an agent requires a saved file and an editable document.
  var canAsk: Bool { !readOnly && !isUntitled }
  /// A new document counts once it has any text.
  var isDirty: Bool { isUntitled ? !text.isEmpty : (loaded && loadError == nil && buffer.isDirty) }
  var title: String { url?.lastPathComponent ?? untitledTitle }
  var directory: URL? { url?.deletingLastPathComponent() ?? defaultDirectory }
  /// Relative links in the preview resolve from here.
  var baseDirectory: String { directory?.path ?? Paths.home }

  /// Off the main thread (snapshot runs read inline so the first frame has it).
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

  /// Stops watching (the tab closed).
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

  private static func diskErrorMessage(for result: ScratchDocument.DiskRead) -> String? {
    switch result {
    case .tooLarge:
      "This file changed on disk and is too large to open here (over \(ScratchDocument.maxBytes / 1_000_000) MB). Saving replaces it."
    case .unreadable:
      "This file changed on disk and isn't a UTF-8 text file. Saving replaces it."
    case .missing, .text:
      nil
    }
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
          self.diskError = Self.diskErrorMessage(for: result)
          self.changedOnDisk = true
        } else {
          self.accept(result)
        }
        return
      }
      self.missing = false
      self.diskError = nil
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

  /// Reads a picture or PDF, and again each time it is rewritten.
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
    diskError = nil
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
    diskError = nil
    flagged = nil
    overriddenDisk = nil
    if buffer.load(disk, csv: isExact) {
      if !jumpAwaitsLoad { lineJump = nil }
      reloads += 1
    }
    // The text a waiting jump was for is here; a later change drops it.
    jumpAwaitsLoad = false
  }

  /// Takes the file's current contents, dropping unsaved edits.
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
      // Typed while the file was being read: newer than the request to drop edits.
      if self.isDirty, self.textRevision != asked {
        self.endRead(result)
        self.flagged = if case .text(let disk, let target) = result { (disk, target) } else { nil }
        self.diskError = Self.diskErrorMessage(for: result)
        self.changedOnDisk = true
        return
      }
      self.accept(result)
      self.endRead(result)
      // The watcher may have given up while the file was missing or being replaced.
      if case .text = result { self.watch() }
    }
  }

  /// It came back: loads it if there's nothing to lose, else flags the change.
  func recheckMissing() {
    guard missing, let url, FileManager.default.fileExists(atPath: url.path) else { return }
    if loadError != nil || !isDirty {
      reloadFromDisk()
    } else {
      missing = false
      diskError = nil
      flagged = nil
      changedOnDisk = true
      watch()
    }
  }

  /// Keeps the edits on screen and stops offering the disk version (the next save replaces it). The
  /// banner goes at once; the file is read off the main thread, and a save that starts meanwhile
  /// waits for it (`diskConflictAsync`) so it can't ask about a version just kept.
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
      // A save in between made its own text the saved one; this read is older.
      guard let self, self.saveEpoch == epoch, self.url == url,
        case .text(let disk, let target) = result else { return }
      self.savedTarget = target
      self.overriddenDisk = disk
    }
  }

  /// The file holds something other than what this document last loaded or saved, and the user
  /// hasn't chosen to keep their edits over that version. Reads the file on the calling thread:
  /// only for quit, where the user already waits on a modal; ⌘S uses `diskConflictAsync`.
  func diskConflict() -> Bool {
    guard let url else { return false }
    let result = ScratchDocument.read(url)
    // Keep Mine's own read hasn't landed: this read stands in for it.
    if keepMineRunning > 0, case .text(let disk, let target) = result {
      savedTarget = target
      overriddenDisk = disk
    }
    return conflict(for: result)
  }

  /// `diskConflict` with the read off the main thread. Judges the file against the document's state
  /// when the read lands, so typing meanwhile isn't lost track of.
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

  /// Pre-flight checks that refuse a save before `tidy` touches the buffer or undo history.
  private func writeRefusal(for dest: URL) -> String? {
    if let blocked = writeBlocker?(dest) { return blocked }
    // It went with its worktree or branch: remade, it would be in the way of the checkout.
    guard FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path) else {
      return "Its folder no longer exists. Use Save As to keep your edits."
    }
    let expected = url == dest ? savedTarget : nil
    return ScratchFile.writeRefusal(to: dest, expectedTarget: expected)
  }

  /// False (with `saveError`) on failure. A new document goes through `MarkdownPanelActions.save`.
  @discardableResult
  func write(tidy: Bool = false) -> Bool {
    guard let url else { return false }
    return write(to: url, tidy: tidy)
  }

  /// Writes the text to `dest` and makes it this document's file.
  @discardableResult
  func write(to dest: URL, tidy: Bool = false) -> Bool {
    guard canSave else { return false }
    let dest = dest.standardizedFileURL
    if let refusal = writeRefusal(for: dest) {
      saveError = refusal
      return false
    }
    // Tidy only after pre-flight checks pass so those refusals leave text and undo untouched.
    if tidy { self.tidy(for: dest) }
    let snapshot = text
    // A read in flight is older than this save; don't let it land afterwards.
    readGeneration += 1
    saveEpoch += 1
    do {
      let expected = url == dest ? savedTarget : nil
      savedTarget = try ScratchFile.write(snapshot, to: dest, expectedTarget: expected)
    } catch {
      saveError = "Couldn't save: \(error.localizedDescription)"
      return false
    }
    saveError = nil
    changedOnDisk = false
    diskError = nil
    missing = false
    overriddenDisk = nil
    flagged = nil
    let moved = url != dest
    if moved { onMoved?(self) }
    let wasCode = isCode
    url = dest
    if wasCode, !isCode {
      // `close()` won't know it had an editor. What that shows holds the document, which holds it.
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

  /// As an edit ⌘Z takes back. Code only: trailing spaces are a line break in markdown and data in
  /// a CSV. `dest` counts too: Save As can turn one into the other.
  func tidy(for dest: URL? = nil) {
    // Not what is on screen: an SVG can be saved while it is drawn.
    if isCode, loaded, loadError == nil, dest.map(Self.isCode) != false { editor.tidy() }
  }

  /// A new document's first heading, else its title.
  var suggestedFileName: String {
    if let url { return url.lastPathComponent }
    return MarkdownNaming.fileName(for: MarkdownNaming.headingTitle(text) ?? untitledTitle)
  }
}

/// With the save panel when a document has no file yet.
@MainActor
enum MarkdownPanelActions {
  nonisolated static var contentTypes: [UTType] {
    [UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText, .plainText]
  }

  /// Saves in place, or asks where for a new document. `done` gets whether it was saved. Nothing is
  /// written for a document without edits (so ⌘S can't revert an agent's newer version), and
  /// overwriting a version the user hasn't seen asks first.
  ///
  /// The disk check runs off the main thread, so `done` can come later. `blocking` keeps it
  /// synchronous for quit and project removal, which need the answer before they return.
  ///
  /// `tidy` is for the user's own Save: a file written on the way to something else (handed to an
  /// agent) is written as it is.
  static func save(
    _ doc: MarkdownDocument, in window: NSWindow?, blocking: Bool = false, tidy: Bool = false,
    done: @escaping (Bool) -> Void = { _ in }
  ) {
    /// Settings > Editor's edits are made at the last moment, as part of what is written.
    func write() -> Bool {
      doc.write(tidy: tidy)
    }
    guard doc.canSave else { return done(false) }
    if doc.isUntitled { return saveAs(doc, in: window, done: done) }
    // Restore a deleted clean file only on the user's own save (`tidy`), never before asking an agent.
    guard doc.isDirty || (tidy && doc.missing) else { return done(true) }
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
      guard doc.isDirty || (tidy && doc.missing) else { return finish(true) }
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

  /// A sheet on the window when there is one, starting in the project folder.
  static func saveAs(_ doc: MarkdownDocument, in window: NSWindow?, done: @escaping (Bool) -> Void = { _ in }) {
    guard doc.canSave else { return done(false) }
    let panel = NSSavePanel()
    panel.title = doc.isUntitled ? "Save File" : "Save As"
    panel.nameFieldStringValue = doc.suggestedFileName
    panel.directoryURL = doc.directory
    panel.canCreateDirectories = true
    // A code file keeps whatever extension it is given.
    if !doc.isCode { panel.allowedContentTypes = doc.isCSV ? [.commaSeparatedText] : contentTypes }
    panel.allowsOtherFileTypes = true
    panel.isExtensionHidden = false
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK, let dest = panel.url else { return done(false) }
      done(doc.write(to: dest, tidy: true))
    }
    if let window, window.attachedSheet == nil {
      panel.beginSheetModal(for: window, completionHandler: finish)
    } else {
      finish(panel.runModal())
    }
  }
}

extension NSAlert {
  /// `buttons` can have a destructive button index.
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
