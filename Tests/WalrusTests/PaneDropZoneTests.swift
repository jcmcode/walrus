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
