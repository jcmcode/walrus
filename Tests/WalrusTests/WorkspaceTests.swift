import CoreGraphics
import Foundation
import WalrusCore

func workspaceTests(_ t: T) throws {
  let a = UUID(), b = UUID(), c = UUID(), d = UUID()
  var layout = WorkspaceLayout()
  layout.open(a)
  t.expect(!layout.place(b, beside: c, edge: .top))
  t.expect(!layout.place(a, beside: a, edge: .trailing))
  t.expect(layout.place(b, beside: a, edge: .trailing))
  t.expect(layout.place(c, beside: a, edge: .bottom))
  t.eq(layout.threadIDs, [a, c, b])
  layout.open(a)
  t.eq(layout.active, a)
  layout.open(d)
  t.eq(layout.threadIDs, [d, c, b])
  t.expect(layout.place(c, beside: b, edge: nil))
  t.eq(layout.threadIDs, [d, b, c])
  t.expect(layout.place(a, beside: d, edge: nil))
  t.eq(layout.threadIDs, [a, b, c])
  t.expect(layout.place(c, beside: a, edge: .leading))
  t.eq(layout.threadIDs, [c, a, b])
  t.expect(layout.place(b, beside: c, edge: .top))
  t.eq(layout.threadIDs, [b, c, a])

  func geometry(width: CGFloat = 1000, height: CGFloat = 600) -> WorkspaceGeometry {
    WorkspaceGeometry(root: layout.root!, viewport: CGSize(width: width, height: height)) { _ in
      CGSize(width: 300, height: 200)
    }
  }
  let initial = geometry()
  let xSplit = initial.dividers.first { $0.axis == .horizontal }!
  let ySplit = initial.dividers.first { $0.axis == .vertical }!
  let fraction = xSplit.fraction(after: CGSize(width: 100, height: 0))
  // A live divider drag previews the same tree the committed resize produces.
  let preview = layout.root!.resizing(xSplit.id, fraction: fraction)
  t.eq(layout.root!.resizing(xSplit.id, fraction: .nan), layout.root!)
  layout.resize(xSplit.id, fraction: fraction)
  t.eq(preview, layout.root!)
  t.eq(geometry().dividers.first { $0.id == xSplit.id }!.frame.minX, xSplit.frame.minX + 100)
  layout.resize(ySplit.id, fraction: ySplit.fraction(after: CGSize(width: 0, height: -1000)))
  t.eq(geometry().panes.first { $0.id == b }!.frame.height, 200)
  let small = geometry(width: 100, height: 100)
  t.eq(small.size, CGSize(width: 600 + WorkspaceGeometry.dividerWidth, height: 400 + WorkspaceGeometry.dividerWidth))
  t.expect(small.panes.allSatisfy { $0.frame.width >= 300 && $0.frame.height >= 200 })
  for (i, pane) in small.panes.enumerated() {
    t.expect(small.panes.dropFirst(i + 1).allSatisfy { !pane.frame.intersects($0.frame) })
  }

  let data = try JSONEncoder().encode(layout)
  t.eq(try JSONDecoder().decode(WorkspaceLayout.self, from: data), layout)
  let legacy = try JSONDecoder().decode(AppState.self, from: Data(#"{"projects":[],"threads":[]}"#.utf8))
  t.eq(legacy.workspace, nil)
  layout.restore(available: [a, c], fallback: a)
  t.eq(layout.threadIDs, [c, a])
  t.eq(layout.active, c)
  layout.remove(a)
  t.eq(layout.root, .pane(c))
  layout.remove(c)
  t.eq(layout.active, nil)
  layout.restore(available: [d], fallback: d)
  t.eq(layout.root, .pane(d))

  workspaceNavigationTests(t)
  workspacePaneFocusTests(t)
}

/// Closing, zooming and fitting typical layouts.
func workspaceNavigationTests(_ t: T) {
  let a = UUID(), b = UUID(), c = UUID(), d = UUID()
  // a | (c over b): closing c hands focus to its sibling b, not to the next leaf.
  var layout = WorkspaceLayout()
  layout.open(a)
  layout.place(b, beside: a, edge: .trailing)
  layout.place(c, beside: b, edge: .top)
  t.eq(layout.threadIDs, [a, c, b])
  t.eq(layout.active, c)
  layout.remove(c)
  t.eq(layout.active, b)
  // Closing the first child of a split selects the adjacent leaf of the other side.
  layout.place(d, beside: b, edge: .trailing)
  layout.focus(a)
  t.eq(layout.active, a)
  layout.remove(a)
  t.eq(layout.active, b)
  // Closing an inactive pane leaves the active pane alone.
  layout.remove(d)
  t.eq(layout.active, b)
  layout.focus(UUID())
  t.eq(layout.active, b)

  // Zoom: a no-op for a single pane, cleared by navigation, close and restore.
  var z = WorkspaceLayout()
  z.open(a)
  z.toggleZoom(a)
  t.eq(z.zoomed, nil)
  z.place(b, beside: a, edge: .bottom)
  z.toggleZoom(a)
  t.eq(z.zoomed, a)
  t.eq(z.active, a)
  z.toggleZoom(a)
  t.eq(z.zoomed, nil)
  z.toggleZoom(b)
  z.open(c)  // replaces the zoomed active pane and keeps it zoomed
  t.eq(z.zoomed, c)
  t.eq(z.threadIDs, [a, c])
  z.open(a)  // focusing another visible pane shows the split again
  t.eq(z.zoomed, nil)
  z.toggleZoom(c)
  z.remove(c)
  t.eq(z.zoomed, nil)
  z.place(c, beside: a, edge: .trailing)
  z.toggleZoom(c)
  let data = try! JSONEncoder().encode(z)
  let decoded = try! JSONDecoder().decode(WorkspaceLayout.self, from: data)
  t.eq(decoded.zoomed, nil)  // zoom is transient
  t.eq(decoded.threadIDs, z.threadIDs)
  z.restore(available: [a, c], fallback: nil)
  t.eq(z.zoomed, nil)

  // Typical 2-4 pane layouts fit a 1590x890 window (sidebar + toolbar removed)
  // without the outer scroll view.
  let viewport = CGSize(width: 1590 - 265, height: 890 - 52)
  func fits(_ build: (inout WorkspaceLayout) -> Void, terminal: Set<UUID> = []) -> Bool {
    var l = WorkspaceLayout()
    l.open(a)
    build(&l)
    let g = WorkspaceGeometry(root: l.root!, viewport: viewport) {
      terminal.contains($0) ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
    }
    return g.size == viewport
  }
  t.expect(fits { $0.place(b, beside: a, edge: .trailing) })
  t.expect(fits { $0.place(b, beside: a, edge: .trailing); $0.place(c, beside: a, edge: .bottom) })
  t.expect(fits {
    $0.place(b, beside: a, edge: .trailing); $0.place(c, beside: b, edge: .trailing); $0.place(d, beside: c, edge: .trailing)
  })
  t.expect(fits {
    $0.place(b, beside: a, edge: .bottom); $0.place(c, beside: b, edge: .bottom); $0.place(d, beside: c, edge: .bottom)
  })
  t.expect(fits({
    $0.place(b, beside: a, edge: .trailing); $0.place(c, beside: a, edge: .bottom); $0.place(d, beside: b, edge: .bottom)
  }, terminal: [a, b]))
}
