import CoreGraphics
import Foundation
import WalrusCore

/// The markdown panel's placement over the workspace, and names for new documents.
func markdownDockTests(_ t: T) throws {
  placementTests(t)
  namingTests(t)
}

private let A = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
private let B = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
private let C = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
private let D = UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!

private func split(_ axis: SplitAxis, _ fraction: Double, _ a: WorkspaceNode, _ b: WorkspaceNode) -> WorkspaceNode {
  .split(id: UUID(), axis: axis, fraction: fraction, first: a, second: b)
}

private func placementTests(_ t: T) {
  typealias G = MarkdownDockGeometry
  let viewport = CGSize(width: 1200, height: 800)
  func place(_ root: WorkspaceNode?, zoomed: Bool = false, expanded: Bool = false, fraction: Double? = nil,
             width: CGFloat = 1200) -> G.Placement {
    G.placement(root: root, viewport: CGSize(width: width, height: 800), zoomed: zoomed, expanded: expanded,
                widthFraction: fraction)
  }

  // One session: the panel sits beside it, half and half.
  let single = place(.pane(A))
  t.eq(single.mode, .push)
  t.eq(single.width, 600)
  t.eq(single.workspaceWidth(in: 1200), 600)

  // Left/right pair: covers exactly the right session (after the 5pt divider).
  let pair = place(split(.horizontal, 0.5, .pane(A), .pane(B)))
  t.eq(pair.mode, .cover)
  t.eq(pair.width, 1200 - (598 + 5))  // first = round(1195 * 0.5) = 598
  t.eq(pair.workspaceWidth(in: 1200), 1200)

  // What the panel hides (so a chat under it doesn't count as being watched): the right
  // column of a pair, nothing when it sits beside a single session, everything when expanded.
  func covered(_ root: WorkspaceNode, _ placement: G.Placement) -> Set<UUID> {
    G.coveredPanes(root: root, viewport: viewport, placement: placement)
  }
  let pairRoot = split(.horizontal, 0.5, .pane(A), .pane(B))
  t.eq(covered(pairRoot, place(pairRoot)), [B])
  t.eq(covered(.pane(A), single), [])
  t.eq(covered(pairRoot, place(pairRoot, expanded: true)), [A, B])
  let grid = split(.horizontal, 0.5, split(.vertical, 0.5, .pane(A), .pane(C)), split(.vertical, 0.5, .pane(B), .pane(D)))
  t.eq(covered(grid, place(grid)), [B, D])
  // Dragged narrower than the column, it no longer hides the pane it only overlaps.
  t.eq(covered(pairRoot, place(pairRoot, fraction: 0.35)), [])
  t.eq(G.coveredPanes(root: nil, viewport: viewport, placement: pair), [])

  // Quartet (two columns of two rows): covers the right column.
  let quartet = place(split(.horizontal, 0.5, split(.vertical, 0.5, .pane(A), .pane(C)),
                            split(.vertical, 0.5, .pane(B), .pane(D))))
  t.eq(quartet.mode, .cover)
  t.eq(quartet.width, pair.width)

  // An uneven split follows its divider, but never gets narrower than the minimum.
  let narrowRight = place(split(.horizontal, 0.8, .pane(A), .pane(B)))
  t.eq(narrowRight.mode, .cover)
  t.eq(narrowRight.width, G.minimumWidth)

  // Top/bottom split has no right column: push.
  t.eq(place(split(.vertical, 0.5, .pane(A), .pane(B))).mode, .push)
  // A zoomed pane fills the workspace: push beside it.
  t.eq(place(split(.horizontal, 0.5, .pane(A), .pane(B)), zoomed: true).mode, .push)
  // No sessions at all: push (beside the empty state).
  t.eq(place(nil).mode, .push)

  // A layout wider than the viewport scrolls, so there's no fixed column to line up with.
  let four = split(.horizontal, 0.25, .pane(A), split(.horizontal, 0.33, .pane(B), split(.horizontal, 0.5, .pane(C), .pane(D))))
  t.eq(place(four, width: 900).mode, .push)

  // The user's own width wins, in either mode, clamped.
  let dragged = place(split(.horizontal, 0.5, .pane(A), .pane(B)), fraction: 0.7)
  t.eq(dragged.mode, .cover)
  t.eq(dragged.width, 840)
  t.eq(place(.pane(A), fraction: 0.95).width, 1200 - G.minimumWorkspace)  // sessions keep room
  t.eq(place(.pane(A), fraction: 0.01).width, G.minimumWidth)
  t.eq(place(.pane(A), fraction: .nan).width, 600)

  // Expanded, or a window too narrow for both: the panel covers everything.
  t.eq(place(.pane(A), expanded: true), G.Placement(mode: .cover, width: 1200))
  t.eq(place(.pane(A), width: 600), G.Placement(mode: .cover, width: 600))

  // Dragging the leading edge left widens it.
  t.eq(G.fraction(dragging: 600, by: -120, viewport: 1200), 0.6)
  t.eq(G.fraction(dragging: 600, by: 1000, viewport: 1200), Double(G.minimumWidth / 1200))
  t.eq(G.fraction(dragging: 600, by: 0, viewport: 0), G.defaultFraction)
  _ = viewport
}

private func namingTests(_ t: T) {
  typealias N = MarkdownNaming
  t.eq(N.untitledTitle(taken: []), "Untitled")
  t.eq(N.untitledTitle(taken: ["Untitled"]), "Untitled 2")
  t.eq(N.untitledTitle(taken: ["Untitled", "Untitled 2", "notes.md"]), "Untitled 3")

  t.eq(N.fileName(for: "Untitled"), "Untitled.md")
  t.eq(N.fileName(for: "plan.md"), "plan.md")
  t.eq(N.fileName(for: "Notes.MARKDOWN"), "Notes.MARKDOWN")
  t.eq(N.fileName(for: "a/b: c"), "a-b- c.md")
  t.eq(N.fileName(for: "  "), "Untitled.md")
  t.eq(N.fileName(for: ".hidden"), "Untitled.hidden.md")

  t.eq(N.headingTitle("# Release plan\n\nBody"), "Release plan")
  t.eq(N.headingTitle("\n\n## Spaced  \n"), "Spaced")
  t.eq(N.headingTitle("Body first\n# Heading"), nil)
  t.eq(N.headingTitle("#\nText"), nil)
  t.eq(N.headingTitle(""), nil)
}
