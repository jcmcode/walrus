import CoreGraphics
import Foundation
import WalrusCore

func paneDropZoneTests(_ t: T) throws {
  let size = CGSize(width: 800, height: 600)
  func zone(_ x: CGFloat, _ y: CGFloat, header: CGFloat = 0, in size: CGSize = size) -> PaneDropZone? {
    PaneDropZone.zone(at: CGPoint(x: x, y: y), in: size, header: header)
  }

  // The outer 30% of each side splits toward it; the middle opens here.
  t.eq(zone(400, 300), .center)
  t.eq(zone(250, 300), .center)
  t.eq(zone(230, 300), .edge(.leading))
  t.eq(zone(600, 300), .edge(.trailing))
  t.eq(zone(400, 150), .edge(.top))
  t.eq(zone(400, 450), .edge(.bottom))
  // The very edge of the workspace splits (no refused rim): people push all the way over.
  t.eq(zone(0, 300), .edge(.leading))
  t.eq(zone(800, 300), .edge(.trailing))
  t.eq(zone(400, 600), .edge(.bottom))
  // A point just outside the pane (a drag reported on its border) still maps to the nearest side.
  t.eq(zone(-3, 300), .edge(.leading))
  t.eq(zone(803, 300), .edge(.trailing))

  // A corner of a wide pane splits it side by side, however close to the top or bottom.
  t.eq(zone(10, 70), .edge(.leading))
  t.eq(zone(70, 10), .edge(.leading))
  t.eq(zone(780, 590), .edge(.trailing))
  // A tall right pane (two side by side): its bottom-right corner gives the bottom-right
  // quarter of the window, not a third column. Its middle right still splits right.
  let column = CGSize(width: 400, height: 900)
  t.eq(zone(200, 800, in: column), .edge(.bottom))
  t.eq(zone(380, 800, in: column), .edge(.bottom))
  t.eq(zone(390, 890, in: column), .edge(.bottom))
  t.eq(zone(380, 450, in: column), .edge(.trailing))
  // A roughly square pane's corner goes to the proportionally closer side.
  let square = CGSize(width: 600, height: 580)
  t.eq(zone(590, 500, in: square), .edge(.trailing))
  t.eq(zone(500, 570, in: square), .edge(.bottom))
  t.eq(PaneDropZone.edge(.bottom).highlight(in: column), CGRect(x: 0, y: 450, width: 400, height: 450))

  // Bands scale with the pane: a small pane still has usable sides.
  let small = CGSize(width: 200, height: 150)
  t.eq(zone(180, 75, in: small), .edge(.trailing))
  t.eq(zone(100, 75, in: small), .center)

  // The header strip opens/swaps rather than splitting above; the top band starts below it.
  t.eq(zone(400, 10, header: 29), .center)
  t.eq(zone(10, 10, header: 29), .center)
  t.eq(zone(400, 40, header: 29), .edge(.top))
  t.eq(zone(400, 29 + 0.3 * 571 + 5, header: 29), .center)
  t.eq(zone(10, 200, header: 29), .edge(.leading))
  // A header taller than the pane can't divide by zero.
  t.eq(zone(400, 10, header: 900), .center)
  t.expect(zone(400, 599, header: 600) != nil, "pane shorter than its header still answers")

  // Degenerate sizes refuse rather than divide by zero.
  t.eq(PaneDropZone.zone(at: .zero, in: .zero), nil)

  // Highlights show the half the new pane will take.
  t.eq(PaneDropZone.edge(.leading).highlight(in: size), CGRect(x: 0, y: 0, width: 400, height: 600))
  t.eq(PaneDropZone.edge(.bottom).highlight(in: size), CGRect(x: 0, y: 300, width: 800, height: 300))
  t.eq(PaneDropZone.center.highlight(in: size), CGRect(origin: .zero, size: size))

  // Labels say what will happen.
  t.eq(PaneDropZone.center.title(moving: false), "Open Here")
  t.eq(PaneDropZone.center.title(moving: true), "Swap Panes")
  t.eq(PaneDropZone.edge(.trailing).title(moving: false), "Split Right")
  t.eq(PaneDropZone.edge(.bottom).title(moving: true), "Move Below")
  // A sidebar drop onto a chat's group names everything it replaces.
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login"), "Replace ‘Fix login’")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 1), "Replace ‘Fix login’ and its terminal")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 2), "Replace ‘Fix login’ and its terminals")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", others: 1), "Replace ‘Fix login’ and its pane")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 1, others: 1), "Replace ‘Fix login’ and its panes")
  t.eq(PaneDropZone.replaceTitle(chat: String(repeating: "a", count: 60)).count, "Replace ‘’".count + 40)
}

func paneDropOuterTests(_ t: T) throws {
  // Two side-by-side panes in a 1200x800 workspace, each with a 29pt header.
  let workspace = CGSize(width: 1200, height: 800)
  let left = CGRect(x: 0, y: 0, width: 599, height: 800), right = CGRect(x: 601, y: 0, width: 599, height: 800)
  func zone(_ x: CGFloat, _ y: CGFloat, in frame: CGRect, panes: Int = 2) -> PaneDropZone? {
    PaneDropZone.zone(at: CGPoint(x: x, y: y), in: frame.size, header: 29, frame: frame, workspace: workspace, panes: panes)
  }

  // The outermost strip of a side on the workspace's own side docks along all of it.
  t.eq(zone(5, 400, in: left), .outer(.leading))
  t.eq(zone(594, 400, in: right), .outer(.trailing))
  t.eq(zone(300, 795, in: left), .outer(.bottom))
  t.eq(zone(300, 35, in: left), .outer(.top))  // just below the header
  t.eq(zone(-3, 400, in: left), .outer(.leading))  // a point reported on the border
  // Deeper in the side band it splits the pane, as before.
  t.eq(zone(60, 400, in: left), .edge(.leading))
  t.eq(zone(540, 400, in: right), .edge(.trailing))
  // A side shared with another pane has no outer strip: the left pane's right side splits it.
  t.eq(zone(594, 400, in: left), .edge(.trailing))
  t.eq(zone(5, 400, in: right), .edge(.leading))
  // The header still opens here, and the middle is untouched.
  t.eq(zone(5, 10, in: left), .center)
  t.eq(zone(300, 400, in: left), .center)
  // One pane: an outer dock would be the same split, so there is none.
  let whole = CGRect(origin: .zero, size: workspace)
  t.eq(zone(5, 400, in: whole, panes: 1), .edge(.leading))
  // A small pane keeps most of its side band for splitting.
  let small = CGRect(x: 0, y: 700, width: 120, height: 100)
  t.eq(zone(10, 50, in: small), .outer(.leading))
  t.eq(zone(30, 50, in: small), .edge(.leading))
  t.eq(PaneDropZone.outer(.trailing).title(moving: true), "Full Height, Right")
  t.eq(PaneDropZone.outer(.bottom).highlight(in: CGSize(width: 900, height: 600), share: 1.0 / 3),
       CGRect(x: 0, y: 400, width: 900, height: 200))

  // Docking along a side wraps the whole tree.
  let a = UUID(), b = UUID(), c = UUID()
  var layout = WorkspaceLayout()
  layout.open(a)
  layout.place(b, beside: a, edge: .trailing)
  t.expect(layout.placeAtEdge(c, edge: .bottom), "docks a new thread")
  guard case .split(_, .vertical, let fraction, let top, .pane(let bottom)) = layout.root else {
    t.expect(false, "expected a full-width row below: \(String(describing: layout.root))")
    return
  }
  t.eq(bottom, c)
  t.eq(top.threadIDs, [a, b])
  t.eq(fraction, 0.5)  // half beside a split the other way
  t.eq(layout.active, c)

  // Moving a pane already shown to the far right: a third column, a third wide.
  t.expect(layout.placeAtEdge(a, edge: .trailing), "moves a shown pane")
  t.eq(layout.threadIDs.count, 3)
  t.eq(layout.threadIDs.last, a)
  if case .split(_, .horizontal, let f, _, .pane(a)) = layout.root {
    t.eq(f, 0.5)  // beside one (vertical) segment, half
  } else {
    t.expect(false, "expected a full-height column at the right")
  }
  t.eq(WorkspaceLayout.outerShare(.trailing, beside: layout.root!), 1.0 / 3)
  t.eq(WorkspaceLayout.outerShare(.bottom, beside: layout.root!), 0.5)
  // The only pane can't be docked beside nothing.
  var single = WorkspaceLayout()
  single.open(a)
  t.expect(!single.placeAtEdge(a, edge: .leading), "a lone pane stays")
  t.eq(single.root, .pane(a))
}

func paneDropOuterShareTests(_ t: T) throws {
  let a = UUID(), b = UUID(), c = UUID()
  let two = WorkspaceNode.split(id: UUID(), axis: .horizontal, fraction: 0.5, first: .pane(a), second: .pane(b))
  // Dragging b to the far left of a|b leaves one pane beside it: half, not a third.
  t.eq(WorkspaceLayout.outerShare(.leading, beside: two, moving: b), 0.5)
  t.eq(WorkspaceLayout.outerShare(.leading, beside: two, moving: c), 1.0 / 3)
  t.eq(WorkspaceLayout.outerShare(.leading, beside: two), 1.0 / 3)
  var layout = WorkspaceLayout()
  layout.open(a)
  layout.place(b, beside: a, edge: .trailing)
  layout.placeAtEdge(b, edge: .leading)
  if case .split(_, .horizontal, let f, .pane(b), .pane(a)) = layout.root { t.eq(f, 0.5) } else {
    t.expect(false, "expected b|a")
  }
}

func paneDropOuterSelfTests(_ t: T) throws {
  let a = UUID(), b = UUID(), c = UUID(), hidden = UUID()
  /// A layout built the way drops build it, `steps` placing each pane beside one already shown.
  func layout(_ first: UUID, _ steps: [(UUID, UUID, PaneEdge)] = []) -> WorkspaceLayout {
    var layout = WorkspaceLayout()
    layout.open(first)
    for (id, target, edge) in steps { layout.place(id, beside: target, edge: edge) }
    return layout
  }
  // (a over b) | c: a shares the leading side with b, so its own strip docks it full height.
  let stacked = layout(a, [(c, a, .trailing), (b, a, .bottom)])
  t.expect(stacked.edgeDockMoves(a, edge: .leading), "a beside b on the left moves to a full column")
  t.expect(stacked.edgeDockMoves(a, edge: .top), "a shares the top with c")
  t.expect(!stacked.edgeDockMoves(c, edge: .trailing), "c already runs the right side")
  t.expect(stacked.edgeDockMoves(hidden, edge: .trailing), "a thread not on screen always lands")
  var moved = stacked
  moved.placeAtEdge(a, edge: .leading)
  if case .split(_, .horizontal, _, .pane(a), let rest) = moved.root {
    t.eq(rest.threadIDs, [b, c])
  } else {
    t.expect(false, "expected a full-height column at the left")
  }
  // a over (b | c): a spans the top, but b shares the left side.
  let row = layout(a, [(b, a, .bottom), (c, b, .trailing)])
  t.expect(!row.edgeDockMoves(a, edge: .top), "a full-width row on top is already there")
  t.expect(row.edgeDockMoves(a, edge: .leading), "a can become a left column beside b and c")
  t.expect(row.edgeDockMoves(c, edge: .bottom), "c shares the bottom with b")
  // A column nested in columns still runs the whole side: docking it would only resize it.
  let columns = layout(b, [(c, b, .trailing), (a, b, .leading)])
  t.expect(!columns.edgeDockMoves(a, edge: .leading), "a is already the left column")
  t.expect(columns.edgeDockMoves(a, edge: .bottom), "a can become a bottom row")
  t.expect(!columns.edgeDockMoves(c, edge: .trailing), "c is already the right column")
  // A lone pane has nothing to dock beside; an empty layout docks nothing.
  t.expect(!layout(a).edgeDockMoves(a, edge: .leading), "a lone pane stays")
  t.expect(!WorkspaceLayout().edgeDockMoves(a, edge: .leading), "nothing to dock in")
}
