import CoreGraphics
import Foundation
import WalrusCore

/// The markdown panel's placement over the workspace, and names for new documents.
func markdownDockTests(_ t: T) throws {
  placementTests(t)
  namingTests(t)
  lineLocationTests(t)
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

  // One session: the panel sits beside it, taking the smaller share.
  let single = place(.pane(A))
  t.eq(single.mode, .push)
  t.eq(single.width, 456)
  t.eq(single.workspaceWidth(in: 1200), 744)

  // Left/right pair: covers most of the right session.
  let pair = place(split(.horizontal, 0.5, .pane(A), .pane(B)))
  t.eq(pair.mode, .cover)
  t.eq(pair.width, 456)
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
  // Dragged to under half of the column, the pane counts as in view again.
  let wideRight = split(.horizontal, 0.3, .pane(A), .pane(B))
  t.eq(covered(wideRight, place(wideRight, fraction: 0.3)), [])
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
  t.eq(place(.pane(A), fraction: .nan).width, 456)

  // Expanded, or a window too narrow for both: the panel covers everything.
  t.eq(place(.pane(A), expanded: true), G.Placement(mode: .cover, width: 1200))
  t.eq(place(.pane(A), width: 600), G.Placement(mode: .cover, width: 600))

  // Dragging the leading edge sets the width.
  t.eq(G.fraction(width: 720, viewport: 1200), 0.6)
  t.eq(G.fraction(width: -400, viewport: 1200), Double(G.minimumWidth / 1200))
  t.eq(G.fraction(width: 600, viewport: 0), G.defaultFraction)

  // The inspector opens narrow, keeps a dragged width and leaves the sessions room.
  typealias I = InspectorGeometry
  t.eq(I.width(stored: 0, wide: false, viewport: 1200), I.defaultWidth)
  t.eq(I.width(stored: .nan, wide: false, viewport: 1200), I.defaultWidth)
  t.eq(I.width(stored: 500, wide: false, viewport: 1200), 500)
  t.eq(I.width(stored: 0, wide: true, viewport: 1200), I.wideWidth)
  t.eq(I.width(stored: 2000, wide: false, viewport: 1200), 1200 - I.minimumWorkspace)
  t.eq(I.width(stored: 100, wide: false, viewport: 1200), I.minimumWidth)
  t.eq(I.width(stored: 500, wide: false, viewport: 400), I.minimumWidth)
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

private func lineLocationTests(_ t: T) {
  typealias L = MarkdownLineLocation
  func range(_ line: Int, in text: String) -> [Int]? {
    L.utf16Range(ofLine: line, in: text).map { [$0.location, $0.length] }
  }
  t.eq(range(1, in: ""), nil)
  t.eq(range(1, in: "hello"), [0, 5])
  t.eq(range(0, in: "hello"), [0, 5])
  t.eq(range(99, in: "hello"), [0, 5])

  let multi = "one\n\nthree\nfour"
  t.eq(range(1, in: multi), [0, 3])
  t.eq(range(2, in: multi), [4, 0])
  t.eq(range(3, in: multi), [5, 5])
  t.eq(range(4, in: multi), [11, 4])
  t.eq(range(50, in: multi), [11, 4])

  // CRLF strips the carriage return.
  t.eq(range(1, in: "ab\r\ncd\r\n"), [0, 2])
  t.eq(range(2, in: "ab\r\ncd\r\n"), [4, 2])
  t.eq(range(3, in: "ab\r\ncd\r\n"), [8, 0])

  // Source links from the CSV grid count CR, LF and CRLF as one physical break each.
  let mixed = "ab\r😀\r\n\rxy\n"
  t.eq(range(1, in: mixed), [0, 2])
  t.eq(range(2, in: mixed), [3, 2])
  t.eq(range(3, in: mixed), [7, 0])
  t.eq(range(4, in: mixed), [8, 2])
  t.eq(range(5, in: mixed), [11, 0])
  t.eq(range(9, in: "\r"), [1, 0])

  // UTF-16 code units: emoji counts as 2 units, matching NSString / NSTextView.
  t.eq(range(1, in: "😀\nok"), [0, 2])
  t.eq(range(2, in: "😀\nok"), [3, 2])
}

func markdownLinkTests(_ t: T) {
  markdownLinkDestinationTests(t)
  markdownLineCacheTests(t)
}

/// The marked line's range is read once per text revision, and found again after a change.
private func markdownLineCacheTests(_ t: T) {
  var cache = MarkdownLineCache()
  var reads = 0
  func range(_ line: Int, _ revision: Int, _ text: String) -> [Int]? {
    cache.range(ofLine: line, revision: revision) {
      reads += 1
      return text
    }.map { [$0.location, $0.length] }
  }
  t.eq(range(2, 0, "one\ntwo\n"), [4, 3])
  for _ in 0..<5 { t.eq(range(2, 0, "one\ntwo\n"), [4, 3]) }
  t.eq(reads, 1)  // redraws reuse the range
  t.eq(range(2, 1, "zero\none\ntwo\n"), [5, 3])  // lines inserted above
  t.eq(range(3, 1, "zero\none\ntwo\n"), [9, 3])  // another line
  t.eq(reads, 3)
  t.eq(range(1, 2, ""), nil)
  t.eq(range(1, 2, ""), nil)
  t.eq(reads, 4)  // an empty text's answer is kept too
}

/// `[open](notes.md:120)` parses with the URL scheme `notes.md`; it is still a local file.
private func markdownLinkDestinationTests(_ t: T) {
  let local = MarkdownLinkDestination.isLocalLineReference
  t.expect(URL(string: "notes.md:120")?.scheme != nil)  // why this check exists
  t.expect(local("notes.md:120"))
  t.expect(local("docs/notes.md:120:4"))
  t.expect(local("Sources/App.swift#L12"))
  t.expect(!local("notes.md"), "no line: an ordinary relative link already works")
  t.expect(!local("https://example.com:8080"))
  t.expect(!local("mailto:123"))
  t.expect(!local("tel:123"), "a bare name needs an extension")
  t.expect(!local("file:notes.md:3"), "file URLs go through their own path")
  t.expect(!local("x-man-page:12"))
}
