import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Drives session drops through a mounted sidebar and workspace (part of
/// `WALRUS_SNAPSHOT_ONLY=Workspace`): the drag goes to whichever view AppKit would pick under
/// the pointer, exactly as a real drag would, and each drop must leave the layout it aims for
/// (the zones themselves are checked in `workspace.drop-zone` and `workspace.drop-outer`).
/// Prints `pane drag: ok` or one `FAIL` line per problem. Runs in a hidden window; the user's
/// pointer and focus are never touched.
@MainActor
enum PaneDragChecks {
  /// A drag in flight as AppKit describes it to a destination.
  final class FakeDrag: NSObject, NSDraggingInfo {
    let window: NSWindow
    var location: NSPoint
    let pasteboard: NSPasteboard
    let source: AnyObject?
    init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard, source: AnyObject?) {
      self.window = window
      self.location = location
      self.pasteboard = pasteboard
      self.source = source
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.move, .copy, .generic] }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 4242 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    func enumerateDraggingItems(
      options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
      searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
      using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
  }

  /// The view AppKit sends a drag over `point` (window coordinates) to: the frontmost view
  /// under it registered for a type the pasteboard's types conform to, searched like a hit test
  /// (later siblings first, deepest first) but over drag registrations rather than `hitTest`,
  /// since SwiftUI's drop destinations are layered views that never take clicks.
  static func destination(at point: NSPoint, in window: NSWindow, types: [NSPasteboard.PasteboardType]) -> NSView? {
    let offered = types.compactMap { UTType($0.rawValue) }
    func takes(_ view: NSView) -> Bool {
      let registered = view.registeredDraggedTypes.compactMap { UTType($0.rawValue) }
      return offered.contains { o in registered.contains { o.conforms(to: $0) } }
    }
    func search(_ view: NSView) -> NSView? {
      guard !view.isHidden, view.alphaValue > 0 else { return nil }
      let local = view.convert(point, from: nil)
      guard view.bounds.contains(local) || view.subviews.isEmpty == false else { return nil }
      for sub in view.subviews.reversed() {
        if let hit = search(sub) { return hit }
      }
      return view.bounds.contains(local) && takes(view) ? view : nil
    }
    return window.contentView.flatMap(search)
  }

  static func run(_ r: Snapshots.Renderer) {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }

    // What a real drag carries: only the session type. Anything text- or file-like would be
    // taken by the composer or a terminal (AppKit views registered for those) before the pane.
    let provider = NSItemProvider()
    provider.register(SessionDrag(id: UUID()))
    let carried = provider.registeredTypeIdentifiers.compactMap(UTType.init)
    expect(carried.map(\.identifier) == [UTType.walrusSession.identifier],
           "a session drag carries \(carried.map(\.identifier)), not just the session type")
    expect(!carried.contains { $0.conforms(to: .text) || $0.conforms(to: .url) || $0.conforms(to: .image) },
           "a session drag carries a type the composer or a terminal takes")

    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let threads = ["Left chat", "Right chat", "Third chat", "Fourth chat", "Fifth chat", "Sixth chat"].enumerated().map { i, title in
      var t = ThreadInfo(projectID: project.id, agent: "claude", title: title, cwd: project.path, branch: "main")
      t.updated = Date().addingTimeInterval(TimeInterval(-60 * i))
      return t
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-drag-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = Snapshots.scratchModel(in: tmp)
    m.projects = [project]
    m.threads = threads
    m.selection = threads[0].id
    for t in threads { _ = m.session(for: t) }
    let a = threads[0].id, b = threads[1].id, c = threads[2].id, d = threads[3].id, e = threads[4].id
    let f = threads[5].id
    m.placeThread(b, beside: a, edge: .trailing)

    let sidebarWidth: CGFloat = 260
    let size = CGSize(width: 1460, height: 800)
    let workspace = CGSize(width: size.width - sidebarWidth, height: size.height)
    let host = NSHostingView(rootView:
      HStack(spacing: 0) {
        SidebarView().frame(width: sidebarWidth)
        WorkspaceHost()
      }
      .environment(m)
      .frame(width: size.width, height: size.height)
    )
    let window = Snapshots.hiddenWindow(host, size: size)
    let scratch = ScratchStore.shared
    let scratchBefore = Set(scratch.entries.map(\.id))
    defer {
      window.contentView = nil
      window.close()
      for entry in scratch.entries where !scratchBefore.contains(entry.id) { scratch.remove(entry.id) }
    }
    Snapshots.spin(0.4)
    host.layoutSubtreeIfNeeded()

    // Nothing has been dragged yet, so nothing may claim to be the drag's source.
    expect(SessionDrag.source == nil, "a drag source was recorded before any drag")

    let pasteboard = NSPasteboard(name: .init("walrus-drag-check-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let types = [NSPasteboard.PasteboardType(UTType.walrusSession.identifier)]

    /// Where pane `id` is in the workspace, as `WorkspaceView` lays it out.
    func frame(of id: UUID) -> CGRect {
      guard let root = m.workspace.root else { return .zero }
      let layout = WorkspaceGeometry(root: root, viewport: workspace) { pane in
        m.terminalThreads.contains(pane) ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
      }
      return layout.panes.first { $0.id == id }?.frame ?? .zero
    }

    /// Drags `id` to `point` (in pane `over`, top-left origin) and drops it there; returns
    /// whether the drop was taken.
    @discardableResult
    func drop(_ id: UUID, over pane: UUID, at point: CGPoint, _ what: String, refused: Bool = false) -> Bool {
      let paneFrame = frame(of: pane)
      let inRoot = CGPoint(x: sidebarWidth + paneFrame.minX + point.x, y: paneFrame.minY + point.y)
      pasteboard.clearContents()
      pasteboard.declareTypes(types, owner: nil)
      pasteboard.setData(try! JSONEncoder().encode(SessionDrag(id: id)), forType: types[0])
      SessionDrag.source = id
      defer { SessionDrag.source = nil }
      let inWindow = NSPoint(x: inRoot.x, y: size.height - inRoot.y)
      guard let target = destination(at: inWindow, in: window, types: types) else {
        failures.append("\(what): nothing under the pointer takes a session drag")
        return false
      }
      let info = FakeDrag(window: window, location: inWindow, pasteboard: pasteboard, source: host)
      _ = target.draggingEntered(info)
      Snapshots.spin(0.05)
      let operation = target.draggingUpdated(info)
      Snapshots.spin(0.05)
      guard !operation.isEmpty else {
        target.draggingExited(info)
        if !refused { failures.append("\(what): \(type(of: target)) refused the drag") }
        return false
      }
      if refused { failures.append("\(what): offered as a drop target") }
      let performed = target.prepareForDragOperation(info) && target.performDragOperation(info)
      target.concludeDragOperation(info)
      target.draggingEnded(info)
      Snapshots.spin(0.3)
      host.layoutSubtreeIfNeeded()
      if !performed { failures.append("\(what): \(type(of: target)) did not take the drop") }
      return performed
    }
    func panes() -> [UUID] { m.workspace.threadIDs }

    // 0. Moving from the chat body up onto the pane's header goes from the chat's attachment
    //    zone to the pane's own destination, two AppKit destinations sharing one preview. AppKit
    //    exits the old one before entering the new, but the preview must survive either order
    //    (a late exit used to wipe what the header had just shown). The calls are synchronous,
    //    so nothing spins: the preview's watchdog would clear it with no mouse button held.
    do {
      let pane = frame(of: a)
      func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: sidebarWidth + pane.minX + x, y: size.height - (pane.minY + y))
      }
      let body = point(pane.width * 0.15, 300), header = point(pane.width / 2, 12)  // inside the 29 pt header
      pasteboard.clearContents()
      pasteboard.declareTypes(types, owner: nil)
      pasteboard.setData(try! JSONEncoder().encode(SessionDrag(id: c)), forType: types[0])
      SessionDrag.source = c
      if let inner = destination(at: body, in: window, types: types),
         let outer = destination(at: header, in: window, types: types), inner !== outer {
        let inBody = FakeDrag(window: window, location: body, pasteboard: pasteboard, source: host)
        let onHeader = FakeDrag(window: window, location: header, pasteboard: pasteboard, source: host)
        func shown() -> DragPreview<PaneDropZone>.Target? { PaneDropTarget.lastUsed?.preview?.target }
        _ = inner.draggingEntered(inBody)
        _ = inner.draggingUpdated(inBody)
        expect(shown()?.zone == .edge(.leading), "the chat body's left side previews \(String(describing: shown()))")
        // AppKit's order: the body exits, then the header enters.
        inner.draggingExited(inBody)
        _ = outer.draggingEntered(onHeader)
        _ = outer.draggingUpdated(onHeader)
        expect(shown() == .init(id: a, zone: .center), "body exit then header entry left \(String(describing: shown()))")
        // The other order: back to the body, then the header enters before the body exits.
        outer.draggingExited(onHeader)
        _ = inner.draggingEntered(inBody)
        _ = inner.draggingUpdated(inBody)
        _ = outer.draggingEntered(onHeader)
        _ = outer.draggingUpdated(onHeader)
        inner.draggingExited(inBody)
        expect(shown() == .init(id: a, zone: .center), "a late body exit wiped the header's preview (\(String(describing: shown())))")
        // The destination that showed the preview still clears it when the drag leaves.
        outer.draggingExited(onHeader)
        expect(shown() == nil, "leaving the header kept \(String(describing: shown()))")
      } else {
        failures.append("the chat body and the pane header aren't separate drop destinations")
      }
      PaneDropTarget.lastUsed?.preview?.clear()
      SessionDrag.source = nil
    }

    // 1. A sidebar thread dropped on the transcript near the left pane's right side splits it
    //    there (the chat's attachment drop zone sits over the transcript and must pass it on).
    let left = frame(of: a)
    drop(c, over: a, at: CGPoint(x: left.width - 50, y: 300), "sidebar thread onto the left chat's right side")
    expect(panes() == [a, c, b], "a split right of the left chat gave \(panes().map(name))")

    // 2. A pane dropped onto itself is refused.
    drop(b, over: b, at: CGPoint(x: 40, y: 300), "a pane onto itself", refused: true)
    expect(panes() == [a, c, b], "a pane dropped on itself moved")

    // 3. Over the composer at the bottom of a pane, the outermost strip docks a full-width row.
    let mid = frame(of: c)
    drop(d, over: c, at: CGPoint(x: mid.width / 2, y: mid.height - 6), "sidebar thread onto the workspace's bottom strip")
    if case .split(_, .vertical, _, let top, .pane(d)) = m.workspace.root {
      expect(top.threadIDs == [a, c, b], "the row below left \(top.threadIDs.map(name)) above it")
    } else {
      failures.append("dropping on the bottom strip gave \(describe(m.workspace.root)), not a full-width row")
    }

    // 4. A shown pane dragged to the far right becomes a full-height column there.
    let right = frame(of: b)
    drop(a, over: b, at: CGPoint(x: right.width - 4, y: 200), "a pane onto the workspace's right strip")
    if case .split(_, .horizontal, _, let rest, .pane(a)) = m.workspace.root {
      expect(Set(rest.threadIDs) == [b, c, d], "the column right left \(rest.threadIDs.map(name)) beside it")
    } else {
      failures.append("dropping on the right strip gave \(describe(m.workspace.root)), not a full-height column")
    }

    // 4b. A pane's own outer strip: refused where it already runs that whole side (the drop
    //     would only resize it), taken where it shares the side and the drop moves it.
    let before = m.workspace.root
    let column = frame(of: a)
    drop(a, over: a, at: CGPoint(x: column.width - 4, y: 200), "a full-height column onto its own right strip", refused: true)
    expect(m.workspace.root == before, "a column dropped on its own right strip changed the layout")
    let corner = frame(of: d)
    drop(d, over: d, at: CGPoint(x: corner.width / 2, y: corner.height - 6), "a pane onto its own bottom strip")
    if case .split(_, .vertical, _, let rest, .pane(d)) = m.workspace.root {
      expect(Set(rest.threadIDs) == [a, b, c], "the row below left \(rest.threadIDs.map(name)) above it")
    } else {
      failures.append("a pane dropped on its own bottom strip gave \(describe(m.workspace.root)), not a full-width row")
    }

    // 5. Over a terminal beside a chat a session splits the terminal's pane. Snapshot runs
    //    draw a placeholder instead of the Ghostty view, which registers only file, URL,
    //    string and image types (none of which a session drag carries, checked above).
    m.selection = c
    m.openTerminal(beside: threads[2])
    Snapshots.spin(0.4)
    host.layoutSubtreeIfNeeded()
    if let terminal = panes().first(where: { scratch.entry($0)?.item.isTerminal == true }) {
      let t = frame(of: terminal)
      drop(e, over: terminal, at: CGPoint(x: t.width / 2, y: t.height * 0.75), "sidebar thread onto a terminal's lower half")
      expect(panes().contains(e), "a drop on a terminal's lower half didn't split it")
    } else {
      failures.append("no terminal pane opened beside the chat")
    }

    // 6. Over a browser page a session splits the browser's pane, both inside the page and on
    //    the workspace's edge strip. The live WKWebView is mounted here (no preview image): it
    //    registers its own pasteboard types for files, links, text and images, none of which a
    //    session's type conforms to, so the drag must fall through it to the workspace's target.
    m.config.browserEnabled = true
    m.config.browserAutoOpen = true
    m.selection = d
    m.toggleBrowser()
    defer { m.browsers.closeAll() }
    Snapshots.spin(0.4)
    host.layoutSubtreeIfNeeded()
    if let page = m.browsers.page(thread: d), panes().contains(page.id) {
      let registered = page.webView.registeredDraggedTypes.compactMap { UTType($0.rawValue) }
      expect(!registered.isEmpty, "the browser's web view registers no drag types (was it mounted?)")
      expect(!registered.contains { UTType.walrusSession.conforms(to: $0) },
             "the browser's web view registers \(registered.filter { UTType.walrusSession.conforms(to: $0) }), which a session drag conforms to")
      let p = frame(of: page.id)
      drop(f, over: page.id, at: CGPoint(x: p.width * 0.15, y: p.height * 0.6), "sidebar thread onto a browser page's left side")
      let order = panes()
      if let i = order.firstIndex(of: page.id), i > 0 {
        expect(order[i - 1] == f, "a split left of the browser gave \(order.map(name))")
      } else {
        failures.append("a drop on a browser page's left side gave \(order.map(name))")
      }
      // The browser docks in the bottom row (beside the fourth chat), so its bottom side is the workspace's.
      let q = frame(of: page.id)
      if q.maxY >= workspace.height - 1 {
        drop(a, over: page.id, at: CGPoint(x: q.width / 2, y: q.height - 6), "a pane onto a browser's bottom strip")
        if case .split(_, .vertical, _, let top, .pane(a)) = m.workspace.root {
          expect(top.threadIDs.contains(page.id), "the row below left the browser out of the workspace")
        } else {
          failures.append("dropping on a browser's bottom strip gave \(describe(m.workspace.root)), not a full-width row")
        }
      } else {
        failures.append("the browser pane isn't on the workspace's bottom side (\(q))")
      }
    } else {
      failures.append("no browser pane docked beside the fourth chat")
    }

    func name(_ id: UUID) -> String { threads.first { $0.id == id }?.title ?? "pane" }
    func describe(_ node: WorkspaceNode?) -> String {
      switch node {
      case nil: return "nothing"
      case .pane(let id): return name(id)
      case .split(_, let axis, _, let first, let second):
        return "(\(describe(first)) \(axis == .horizontal ? "|" : "/") \(describe(second)))"
      }
    }

    if failures.isEmpty {
      print("pane drag: ok")
    } else {
      for f in failures { print("FAIL pane drag: \(f)") }
    }
  }

  /// The workspace as `RootView` mounts it: its root read from the model so drops re-render it.
  private struct WorkspaceHost: View {
    @Environment(AppModel.self) private var model
    var body: some View {
      if let root = model.workspace.root { WorkspaceView(root: root) } else { Color.clear }
    }
  }
}
