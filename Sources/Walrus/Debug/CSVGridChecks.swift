import AppKit
import SwiftUI
import WalrusCore

/// Mount the document preview so mouse and keyboard input exercise the same native table
/// that presents cells in the Files inspector and the document panel.
@MainActor
enum CSVGridChecks {
  static func run() {
    let size = CGSize(width: 440, height: 220)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-csv-grid-\(UUID())")
    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    catch { fail("could not create a scratch project: \(error)") }
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "Market", path: dir.path)
    let chat = ThreadInfo(projectID: project.id, agent: "codex", title: "Inspect the order", cwd: dir.path)
    model.projects = [project]
    model.threads = [chat]
    model.selection = chat.id
    let session = model.session(for: chat, cachedItems: [])
    let draft = "I have a question about this order."
    model.drafts[chat.id] = draft
    func preview(_ text: String, revision: Int = 0, withChat: Bool = true) -> some View {
      CSVDocumentPreview(text: text, revision: revision, path: "sample.csv", project: withChat ? project : nil,
                         threadID: withChat ? chat.id : nil)
        .environment(model)
        .frame(width: size.width, height: size.height)
    }
    let host = NSHostingView(rootView: preview("item,qty,group\npear,2,fruit\nbean,3,veg"))
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = host
    window.orderBack(nil)
    defer { window.contentView = nil; window.close() }

    func findGrid(_ view: NSView) -> CSVGridView? {
      if let grid = view as? CSVGridView { return grid }
      for child in view.subviews {
        if let found = findGrid(child) { return found }
      }
      return nil
    }
    func mountedGrid(where ready: (CSVGridView) -> Bool) -> CSVGridView? {
      let end = Date().addingTimeInterval(3)
      repeat {
        host.layoutSubtreeIfNeeded()
        if let grid = findGrid(host), ready(grid) { return grid }
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
      } while Date() < end
      return nil
    }
    func fail(_ label: String) -> Never {
      print("FAIL CSV grid \(label)")
      exit(EXIT_FAILURE)
    }
    guard let grid = mountedGrid(where: { $0.numberOfRows == 3 && $0.headerView?.window === window }) else {
      fail("did not mount table and column headers")
    }
    func expect(_ address: String) {
      guard grid.selection?.address == address else {
        fail("expected \(address), got \(grid.selection?.address ?? "no selection")")
      }
    }
    var mouseTarget: NSView?
    func hit(_ grid: CSVGridView, _ type: NSEvent.EventType, _ column: Int, _ row: Int, shift: Bool = false)
      -> (NSEvent, NSView)
    {
      let cell = grid.frameOfCell(atColumn: column, row: row)
      let location = grid.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
      guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: shift ? .shift : [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1)
      else { fail("could not create mouse event") }
      guard let parent = grid.superview, let target = grid.hitTest(parent.convert(location, from: nil))
      else { fail("cell did not receive the mouse hit") }
      return (event, target)
    }
    func mouse(_ type: NSEvent.EventType, _ column: Int, _ row: Int, shift: Bool = false) {
      let (event, target) = hit(grid, type, column, row, shift: shift)
      if type == .leftMouseDragged { mouseTarget?.mouseDragged(with: event) }
      else { mouseTarget = target; target.mouseDown(with: event) }
    }
    func menu(_ grid: CSVGridView, _ column: Int, _ row: Int) -> NSMenu {
      let (event, target) = hit(grid, .rightMouseDown, column, row)
      guard let menu = target.menu(for: event) else { fail("cell had no context menu") }
      return menu
    }
    func arrow(code: UInt16, character: Int, shift: Bool = false) {
      let characters = String(UnicodeScalar(character)!)
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
      else { fail("could not create key event") }
      grid.keyDown(with: event)
    }
    mouse(.leftMouseDown, 1, 0)
    expect("A1")
    mouse(.leftMouseDragged, 2, 1)
    expect("A1:B2")
    let inside = menu(grid, 1, 1)
    expect("A1:B2")
    guard inside.item(withTitle: "Copy") != nil, inside.item(withTitle: "Explain Selection") != nil,
      let check = inside.item(withTitle: "Check Selection for Issues")
    else { fail("missing selection menu actions") }
    inside.performActionForItem(at: inside.index(of: check))
    let expected = CSVTable.parse("item,qty,group\npear,2,fruit\nbean,3,veg").prompt(
      for: CSVSelection(rowRange: 0...1, columnRange: 0...1), path: "sample.csv", intent: .checkIssues)
    guard model.drafts[chat.id] == ComposerInsertion.merged(draft: draft, inserting: expected),
      session.items.isEmpty, !session.hasPendingPrompts, !session.isConnected
    else { fail("context action did not append the selected range to the unsent draft") }
    _ = menu(grid, 3, 2)
    expect("C3")
    mouse(.leftMouseDown, 1, 0)
    mouse(.leftMouseDown, 3, 2, shift: true)
    expect("A1:C3")
    arrow(code: 126, character: NSUpArrowFunctionKey, shift: true)
    expect("A1:C2")
    arrow(code: 123, character: NSLeftArrowFunctionKey)
    expect("B2")
    grid.showColumnLabels(true)
    guard grid.tableColumns[2].title == "B · qty", grid.numberOfRows == 3 else { fail("first-row labels") }
    expect("B2")
    grid.showColumnLabels(false)
    guard grid.tableColumns[2].title == "B" else { fail("restoring column letters") }
    mouse(.leftMouseDown, 0, 2)
    expect("A3:C3")

    host.rootView = preview("new,table\ncaf\u{e9},row", revision: 1, withChat: false)
    guard let replacement = mountedGrid(where: { $0.numberOfRows == 2 }), replacement !== grid,
      replacement.selection == nil
    else { fail("file reload kept the previous selection") }
    guard menu(replacement, 1, 0).items.map(\.title) == ["Copy"] else { fail("unexpected action without a chat") }
    host.rootView = preview("new,table\ncafe\u{301},row", revision: 2, withChat: false)
    guard let normalized = mountedGrid(where: { $0 !== replacement && $0.numberOfRows == 2 }),
      normalized.csv.rows[1].cells[0].utf8.elementsEqual("cafe\u{301}".utf8), normalized.selection == nil
    else { fail("normalization-only reload retained prior bytes or selection") }
    print("PASS CSV grid mouse and keyboard selection, context menu to draft, column labels and reload")
  }
}
