import AppKit
import SwiftUI
import WalrusCore

/// Clicks and types on the code map in an invisible window (part of
/// `WALRUS_SNAPSHOT_ONLY=CodeMap`). Prints `code map input: ok` or a `FAIL` line per problem.
@MainActor
enum CodeMapInputChecks {
  static func run(_ app: AppModel, project: Project, map: CodeMap, function: CodeMapPlace) {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    var size = CGSize(width: 1000, height: 380)
    let characters: [UInt16: String] = [
      36: "\r", 53: "\u{1b}", 123: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
      124: String(UnicodeScalar(NSRightArrowFunctionKey)!), 126: String(UnicodeScalar(NSUpArrowFunctionKey)!), 125: String(UnicodeScalar(NSDownArrowFunctionKey)!),
    ]
    let enter: UInt16 = 36, esc: UInt16 = 53, left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
    func press(_ code: UInt16, in window: NSWindow) {
      guard let e = Snapshots.keyDown(characters[code] ?? "", code: code, [], in: window) else { return }
      window.sendEvent(e)
      Snapshots.spin(0.1)
    }
    func click(_ p: CGPoint, times: Int, in window: NSWindow) {
      for n in 1...times {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          guard let e = NSEvent.mouseEvent(
            with: type, location: CGPoint(x: p.x, y: size.height - p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)
          else { continue }
          window.sendEvent(e)
          Snapshots.spin(0.03)
        }
      }
      Snapshots.spin(0.2)
    }
    func mounted(_ model: CodeMapModel, _ body: (NSWindow) -> Void) {
      app.gitGraphProject = project.id
      app.graphShowsCode = true
      let window = Snapshots.hiddenWindow(NSHostingView(rootView: CodeMapView(project: project, model: model).environment(app)), size: size)
      Snapshots.spin(0.3)
      body(window)
      window.contentView = nil
      window.close()
      app.closeGitGraph()
    }

    // Keys work from the start, and at every level.
    let keys = CodeMapModel(cwd: project.path, map: map)
    mounted(keys) { w in
      press(right, in: w)
      expect(keys.selected != nil, "an arrow didn't select a box")
      press(right, in: w)
      press(enter, in: w)
      expect(keys.place != .root, "Return didn't go in")
      press(esc, in: w)
      expect(keys.place == .root && keys.selected != nil, "Esc didn't come out to the box it went in by")
      keys.go(to: function)
      Snapshots.spin(0.2)
      let outside = keys.trail.dropLast().last
      press(esc, in: w)
      expect(keys.shown.focus == nil && keys.place == outside, "Esc didn't leave a function for where it is")

      // Typing, picking the second match, and the keyboard back on the map.
      if let field = field(in: w.contentView) {
        w.makeFirstResponder(field)
        field.currentEditor()?.insertText("GitGraph")
        Snapshots.spin(0.2)
        expect(keys.matches.count > 1, "the search found nothing")
        let second = keys.matches.dropFirst().first?.place
        press(down, in: w)
        press(enter, in: w)
        expect(keys.place == second, "Return didn't open the chosen match")
        press(esc, in: w)
        expect(keys.place != second, "Esc after a search didn't go out")
      } else {
        expect(false, "no search field")
      }
      for _ in 0..<12 where app.gitGraphProject != nil { press(esc, in: w) }
      expect(app.gitGraphProject == nil, "Esc didn't close the map")
    }

    // A click selects. A double click goes in, and leaves nothing of the old screen selected.
    let mouse = CodeMapModel(cwd: project.path, map: map)
    mouse.zoom = 1
    mounted(mouse) { w in
      let spots = mouse.layout.spots
      guard let first = spots.filter({ $0.value.column == 0 }).min(by: { $0.value.row < $1.value.row }), first.value.row < 5 else {
        return expect(false, "no box to click")
      }
      let place = mouse.scope.nodes[first.key].place
      let at = CodeMapCanvas(model: mouse) {}.center(first.key, in: CGSize(width: size.width - 291, height: size.height - 43 - 29))
      let p = CGPoint(x: at.x, y: at.y + 43)
      click(p, times: 1, in: w)
      expect(mouse.selected == first.key, "a click didn't select the box")
      Snapshots.spin(NSEvent.doubleClickInterval + 0.2)  // or this would be clicks two and three
      click(p, times: 2, in: w)
      expect(mouse.place == place, "a double click didn't go in")
      expect(mouse.selected == nil, "a double click left something selected inside")
      press(enter, in: w)
      expect(mouse.place == place, "Return with nothing selected went somewhere")
    }

    // Narrow, with no room for the details: the columns are narrower, and a click still finds the
    // box drawn there, in every column. The arrows go through them in the same order.
    let narrow = CodeMapModel(cwd: project.path, map: map, at: .file("Sources/WalrusCore/Session/ThreadSession.swift"))
    size = CGSize(width: 680, height: 700)
    mounted(narrow) { w in
      for column in 0..<narrow.layout.columns {
        guard let id = narrow.layout.spots.filter({ $0.value.column == column }).min(by: { $0.value.row < $1.value.row })?.key else { continue }
        let at = CodeMapCanvas(model: narrow) {}.center(id, in: CGSize(width: size.width, height: size.height - 43 - 29))
        expect(at.x < size.width, "column \(column) of a five-column map is off a narrow window")
        Snapshots.spin(NSEvent.doubleClickInterval + 0.1)
        click(CGPoint(x: at.x, y: at.y + 43), times: 1, in: w)
        expect(narrow.selected == id, "a click missed column \(column) of a narrow map")
      }
      narrow.selected = nil
      var passed: [Int] = []
      for _ in 0..<narrow.layout.columns {
        press(right, in: w)
        if let column = narrow.selected.flatMap({ narrow.layout.spots[$0]?.column }) { passed.append(column) }
      }
      expect(passed == Array(0..<narrow.layout.columns), "the right arrow went through columns \(passed)")
    }

    // Too tall and too wide for its window: the box the keyboard chooses is scrolled to, no
    // further than needed, and the pointer never moves the map.
    let file = CodeMapPlace.file("Sources/WalrusCore/Git/GitActions.swift")
    let large = CodeMapModel(cwd: project.path, map: map, at: file)
    size = CGSize(width: 560, height: 380)
    mounted(large) { w in
      @MainActor func scroll() -> NSScrollView? {
        w.contentView?.descendants(of: NSScrollView.self).max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
      }
      @MainActor func visible() -> CGRect { scroll()?.documentVisibleRect ?? .zero }
      @MainActor func rect(_ id: Int) -> CGRect { CodeMapCanvas(model: large) {}.rect(id, in: scroll()?.bounds.size ?? .zero) }
      @MainActor func isInside(_ id: Int?) -> Bool { id.map { visible().insetBy(dx: -0.5, dy: -0.5).contains(rect($0)) } ?? false }
      let whole = scroll()?.documentView?.bounds.size ?? .zero
      expect(whole.width > visible().width + 20 && whole.height > visible().height + 20, "the map to scroll fits its window")

      for (key, name) in [(right, "right"), (down, "down"), (left, "left"), (up, "up")] {
        var scrolled = 0, still = 0
        for _ in 0..<20 {
          let from = visible().origin, was = large.selected
          // What could be seen before the press must not move the map.
          let seen = Set(large.layout.spots.keys.filter { isInside($0) })
          press(key, in: w)
          guard let now = large.selected, now != was else { break }
          expect(isInside(now), "the \(name) arrow left its box out of sight: \(rect(now)) in \(visible())")
          if visible().origin != from { scrolled += 1 } else { still += 1 }
          if seen.contains(now) { expect(visible().origin == from, "the \(name) arrow scrolled to a box in sight") }
        }
        // Right starts at the left edge, and each of the others where the last one ended.
        expect(scrolled > 0, "the \(name) arrow never had to scroll (\(still) steps)")
        if key == down || key == up { expect(still > 0, "the \(name) arrow scrolled at every step") }
        // The next direction needs somewhere to go: the longest column, before going down it.
        if key == right, let id = large.layout.spots.filter({ $0.value.row == 0 }).max(by: { $0.value.column < $1.value.column })?.key { large.selected = id }
      }

      // Scrolled away from the chosen box, and hovering another: nothing calls the map back.
      let edge = large.layout.spots.keys.filter { !isInside($0) && rect($0).intersection(visible()).width > 20 && rect($0).intersection(visible()).height > 8 }.min()
      if let edge, let scroll = scroll(), let content = scroll.documentView {
        let from = visible().origin, part = rect(edge).intersection(visible())
        large.hovered = edge
        Snapshots.spin(0.2)
        expect(visible().origin == from, "hovering scrolled the map")
        let p = content.convert(CGPoint(x: part.midX, y: part.midY), to: nil)
        Snapshots.spin(NSEvent.doubleClickInterval + 0.1)
        click(CGPoint(x: p.x, y: size.height - p.y), times: 1, in: w)
        expect(large.selected == edge, "a click missed a box at the edge")
        expect(visible().origin == from, "a click scrolled the map")
      } else {
        expect(false, "no box at the edge to click")
      }

      // Out of a box far down to the right, by Esc and by Back.
      let far = large.scope.nodes.filter { $0.side == .inside && large.layout.spots[$0.id] != nil }
        .max { rect($0.id).maxX + rect($0.id).maxY < rect($1.id).maxX + rect($1.id).maxY }
      if let far {
        for (name, out) in [("Esc", { press(esc, in: w) }), ("Back", { large.back(); Snapshots.spin(0.1) })] {
          large.go(to: far.place)
          Snapshots.spin(0.4)
          out()
          Snapshots.spin(0.4)
          expect(large.place == file && large.selectedNode?.place == far.place, "\(name) didn't come out to the box")
          expect(visible().origin != .zero && isInside(large.selected), "\(name) left the box it came out to out of sight")
        }
      }
      let settled = visible().origin
      Snapshots.spin(0.5)
      expect(visible().origin == settled, "the map went on scrolling")
    }

    // Switching to the branches and back stays in the same checkout.
    app.gitGraphProject = project.id
    app.gitGraphCWD = "/tmp/worktree"
    app.openGitGraph(project)
    expect(app.gitGraphCWD == "/tmp/worktree", "switching views left the worktree")
    app.closeGitGraph()

    if failures.isEmpty { return print("code map input: ok") }
    for f in failures {
      print("FAIL code map input: \(f)")
      Snapshots.record("code map input: \(f)")
    }
  }

  private static func field(in view: NSView?) -> NSTextField? {
    guard let view else { return nil }
    if let f = view as? NSTextField, f.isEditable { return f }
    return view.subviews.lazy.compactMap { field(in: $0) }.first
  }
}
