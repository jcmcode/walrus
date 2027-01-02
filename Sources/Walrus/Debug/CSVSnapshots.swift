import SwiftUI
import WalrusCore

/// A CSV opened by one chat may come from outside its checkout. Exercise that route, the
/// inspector, and the draft that survives an agent's subsequent rewrite of the source.
@MainActor
enum CSVSnapshots: SnapshotArea {
  static func render(_ renderer: Snapshots.Renderer) {
    let dir = Snapshots.tempDirectory("csv")
    let checkout = dir.appendingPathComponent("project")
    let csv = dir.appendingPathComponent("inventory.CSV")
    let text = """
      Item,Location,Available,Notes
      Spring latch,East,24,"Batch 3, inspected"
      Rail bracket,North,8,"Inspect the finish
      before dispatch"
      Pivot arm,West,12
      Hinge plate,South,6,Reserved
      """
    do {
      try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
      try checkFileSaves(in: dir)
      try checkInitialRead(in: dir)
      try text.write(to: csv, atomically: true, encoding: .utf8)
      let model = Snapshots.scratchModel(in: dir)
      let project = Project(name: "Inventory", path: checkout.path)
      let chat = ThreadInfo(projectID: project.id, agent: "codex", title: "Review inventory", cwd: checkout.path)
      let other = ThreadInfo(projectID: project.id, agent: "claude", title: "Release notes", cwd: checkout.path)
      model.stage([project], [chat, other], select: false)
      model.selection = other.id
      model.openInCode(csv.path, in: chat.id)
      guard let dock = model.markdownDock, let doc = dock.selected, doc.isCSV, doc.text == text,
        doc.discussionThread == chat.id, doc.mode == .preview, dock.isShown else { fail("opening from chat") }
      defer { doc.close() }
      let r = Snapshots.Renderer(dir: renderer.dir, model: model)
      r.shot("csv-panel", CGSize(width: 640, height: 360)) {
        MarkdownPanel(dock: dock, mode: .push, width: 640, viewport: 1180, liveFraction: .constant(nil))
      }
      r.shot("csv-standalone", CGSize(width: 500, height: 300)) {
        ScratchEditorView(id: UUID(), path: csv.path, context: .pane(active: true, multiple: false, zoomed: false))
      }

      model.openInCode(csv.path + ":4", in: chat.id)
      guard dock.docs.count == 1, doc.lineJump?.line == 4, doc.mode == .edit else { fail("source line link") }
      model.drafts[chat.id] = "Review this delivery."
      let table = CSVTable.parse(doc.text)
      let selection = CSVSelection(rowRange: 2...2, columnRange: 2...3)
      let prompt = table.prompt(for: selection, path: csv.path, intent: .explain)
      model.insertCSVSelection(prompt, in: chat.id)
      guard let draft = model.drafts[chat.id], draft.hasPrefix("Review this delivery."), draft.contains("C3:D3"),
        draft.contains("source lines 3–4"), model.selection == chat.id, model.composerFocus?.thread == chat.id,
        model.drafts[other.id] == nil, model.existingSession(chat.id)?.items.isEmpty != false
      else { fail("adding to the originating thread's unsent draft") }

      try Data([0xff]).write(to: csv, options: .atomic)
      wait("hiding a stale grid after an unreadable replacement") { doc.loadError != nil }
      try text.write(to: csv, atomically: true, encoding: .utf8)
      wait("recovering the same text after an unreadable replacement") { doc.loaded && doc.loadError == nil }
      try "Item,Count\nPin,3".write(to: csv, atomically: true, encoding: .utf8)
      wait("following an agent's atomic rewrite") { doc.text == "Item,Count\nPin,3" }
      guard model.drafts[chat.id] == draft else { fail("a file rewrite changed the draft") }
      try checkUnicode(doc, file: csv, dock: dock, model: model)

      let new = model.startCSVChat(prompt, path: csv.path, in: project, agent: "codex")
      guard model.selection == new.id, model.drafts[new.id] == prompt,
        model.existingSession(new.id)?.items.isEmpty != false else { fail("starting a chat with an unsent draft") }
      print("PASS CSV file links, draft routing, new chat and live reload")
    } catch { fail(error.localizedDescription) }
    CSVGridChecks.run()
    CSVChatChecks.run()
  }

  /// Simulate a busy watcher queue. No event can report a replacement that
  /// happened before registration, even though the editor saw the old file.
  private static func checkInitialRead(in dir: URL) throws {
    let file = dir.appendingPathComponent("opening.csv")
    try Data("item\npin".utf8).write(to: file)
    var initial = stat()
    guard stat(file.path, &initial) == 0 else { fail("opening the watched file") }
    try Data("item\nnut".utf8).write(to: file, options: .atomic)
    var changed = false
    let watcher = FileWatcher(path: file.path) { changed = true }
    defer { watcher.cancel() }
    watcher.verifyInitialRead(initial)
    wait("catching a write between reading and watching") { changed }
    print("PASS CSV replacement before watcher registration")
  }

  /// The same visible accent can be two different identifiers. Follow an agent's rewrite
  /// into both halves of Split, then reverse it through the native editor and save it.
  private static func checkUnicode(_ doc: MarkdownDocument, file: URL, dock: MarkdownDock, model: AppModel) throws {
    let composed = "item\ncaf\u{e9}", decomposed = "item\ncafe\u{301}"
    let standalone = ScratchDocument(id: UUID(), path: file.path)
    standalone.load()
    defer { standalone.closed() }
    doc.mode = .split
    let size = NSSize(width: 720, height: 350)
    let host = NSHostingView(rootView: MarkdownPanel(dock: dock, mode: .push, width: size.width,
      viewport: 1180, liveFraction: .constant(nil)).environment(model).frame(width: size.width, height: size.height))
    let window = LayoutSoakSnapshots.soakWindow(size: size, styleMask: .borderless)
    window.contentView = host
    window.orderBack(nil)
    defer { window.discard() }
    func shows(_ spelling: String) -> Bool {
      host.layoutSubtreeIfNeeded()
      guard let editor = host.firstDescendant(of: ScratchTextView.self),
        let grid = host.firstDescendant(of: CSVGridView.self), let value = grid.csv.rows.last?.cells.first
      else { return false }
      return editor.string.utf8.elementsEqual(spelling.utf8) && ("item\n" + value).utf8.elementsEqual(spelling.utf8)
    }
    for spelling in [composed, decomposed] {
      try Data(spelling.utf8).write(to: file, options: .atomic)
      wait("reloading the exact CSV spelling in Source, Preview and standalone") {
        shows(spelling) && standalone.text.utf8.elementsEqual(spelling.utf8)
      }
    }
    guard let editor = host.firstDescendant(of: ScratchTextView.self) else { fail("source editor disappeared") }
    editor.insertText(composed, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    wait("normalization-only source edit to reach the grid") { doc.isDirty && shows(composed) }
    guard doc.write(), try Data(contentsOf: file) == Data(composed.utf8) else { fail("saving exact editor bytes") }
    wait("standalone to accept the source editor save") { standalone.text.utf8.elementsEqual(composed.utf8) }
    standalone.text = decomposed
    guard standalone.isDirty else { fail("standalone marked a normalization-only change as saved") }
    wait("standalone to autosave exact bytes") { !standalone.isDirty && (try? Data(contentsOf: file)) == Data(decomposed.utf8) }
    print("PASS CSV normalization-only rewrites, native source edit, grid refresh and standalone autosave")
  }

  /// CSV aliases can have a different extension from their target. Both editors must keep
  /// the file's original UTF-8 signature and leave the link in place after a save.
  private static func checkFileSaves(in dir: URL) throws {
    let fm = FileManager.default
    let link = dir.appendingPathComponent("linked.csv")
    let file = dir.appendingPathComponent("original.data")
    let other = dir.appendingPathComponent("other.data")
    let source = "\u{feff}name,quantity\r\n"
    try Data(source.utf8).write(to: file)
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: file.lastPathComponent)
    let doc = MarkdownDocument(url: link)
    doc.load()
    defer { doc.close() }
    guard doc.text.utf8.elementsEqual(source.utf8) else { fail("reading the UTF-8 signature") }
    doc.text += "screw,2\r\n"
    guard doc.write(), try Data(contentsOf: file) == Data(doc.text.utf8),
      try fm.destinationOfSymbolicLink(atPath: link.path) == file.lastPathComponent
    else { fail("saving a linked CSV in the document panel") }
    let scratch = ScratchDocument(id: UUID(), path: link.path)
    scratch.load()
    scratch.text += "nut,3\r\n"
    scratch.save(wait: true)
    let saved = try Data(contentsOf: file)
    guard scratch.error == nil, saved == Data((source + "screw,2\r\nnut,3\r\n").utf8),
      try fm.destinationOfSymbolicLink(atPath: link.path) == file.lastPathComponent
    else { fail("saving a linked CSV in the standalone editor") }
    scratch.closed()
    // The new target has identical content, so comparing just its text would miss this.
    try saved.write(to: other)
    doc.text += "bolt,1\r\n"
    try fm.removeItem(at: link)
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: other.lastPathComponent)
    guard !doc.write(), try Data(contentsOf: file) == saved, try Data(contentsOf: other) == saved
    else { fail("saving a CSV whose link was retargeted") }
    try fm.removeItem(at: other)
    guard (try? ScratchFile.write("unrelated", to: link)) == nil,
      try fm.destinationOfSymbolicLink(atPath: link.path) == other.lastPathComponent
    else { fail("saving through a dangling link") }
    print("PASS CSV byte-order mark and symbolic-link saves")
  }

  private static func wait(_ label: String, until ready: () -> Bool) {
    if !Snapshots.wait(upTo: 3, step: 0.03, until: ready) { fail(label) }
  }

  private static func fail(_ label: String) -> Never { Snapshots.fail("CSV \(label)") }
}
