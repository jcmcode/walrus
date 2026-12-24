import CoreGraphics
import Foundation
import WalrusCore

/// How the editor and a chat share the window, and names for new documents.
func markdownDockTests(_ t: T) throws {
  placementTests(t)
  columnTests(t)
  namingTests(t)
  lineLocationTests(t)
}

private func placementTests(_ t: T) {
  typealias G = MarkdownDockGeometry
  func place(_ width: CGFloat = 1200, alone: Bool = false, fraction: Double? = nil, prose: Bool = false) -> G.Placement {
    G.placement(viewport: width, alone: alone, widthFraction: fraction, prose: prose)
  }
  // Code gets what the chat beside it doesn't need; documents get half.
  t.eq(place(), G.Placement(mode: .push, width: 1200 - G.chatWidth))
  t.eq(place().workspaceWidth(in: 1200), G.chatWidth)
  t.eq(place(prose: true).width, 600)
  t.eq(place(700).width, 350)  // a small window is shared evenly
  t.eq(place(630).width, 630 - G.minimumWorkspace)  // but the chat keeps its minimum
  // A dragged width is kept, and both sides keep their room.
  t.eq(place(fraction: 0.6).width, 720)
  t.eq(place(fraction: 0.95).width, 1200 - G.minimumWorkspace)
  t.eq(place(fraction: 0.01).width, G.minimumWidth)
  t.eq(place(fraction: .nan), place())
  // Only the user hides the chat. With no room for both it is the editor that yields.
  t.eq(place(alone: true), G.Placement(mode: .cover, width: 1200))
  t.eq(place(600), G.Placement(mode: .push, width: 600 - G.minimumWorkspace))
  t.eq(place(200), G.Placement(mode: .push, width: 0))
  t.eq(place(600, alone: true).workspaceWidth(in: 600), 600)

  t.eq(G.fraction(width: 720, viewport: 1200), 0.6)
  t.eq(G.fraction(width: -400, viewport: 1200), Double(G.minimumWidth / 1200))
  t.eq(G.fraction(width: 600, viewport: 0), 0.5)

  // The inspector opens narrow, keeps a dragged width and leaves the sessions room.
  typealias I = InspectorGeometry
  t.eq(I.width(stored: 0, wide: false, viewport: 1200), I.defaultWidth)
  t.eq(I.width(stored: .nan, wide: false, viewport: 1200), I.defaultWidth)
  t.eq(I.width(stored: 500, wide: false, viewport: 1200), 500)
  t.eq(I.width(stored: 0, wide: true, viewport: 1200), I.wideWidth)
  t.eq(I.width(stored: 2000, wide: false, viewport: 1200), 1200 - I.minimumWorkspace)
  t.eq(I.width(stored: 100, wide: false, viewport: 1200), I.minimumWidth)
  t.eq(I.width(stored: 500, wide: false, viewport: 400), I.minimumWidth)
}

/// The left column gives way to the code and its chat, never the other way round.
private func columnTests(_ t: T) {
  typealias C = LeftColumnGeometry
  func fits(_ window: CGFloat, code: Bool = true, chat: Bool = true) -> Bool {
    C.fits(window: window, width: 256, rail: 60, code: code, chat: chat)
  }
  t.expect(fits(1440), "a laptop's window has room for files, code and chat")
  t.expect(!fits(1000), "a small one doesn't")
  t.expect(fits(1000, chat: false), "it does with the chat hidden")
  t.expect(fits(880, code: false), "the agents never lose it")
  t.expect(fits(256 + 60 + C.comfortableEditor + MarkdownDockGeometry.minimumWorkspace), "at the limit")
  let widest = C.widest(window: 1200, rail: 60, code: true, chat: true)
  t.expect(C.fits(window: 1200, width: widest, rail: 60, code: true, chat: true), "the widest drag still fits")
  t.expect(!C.fits(window: 1200, width: widest + 1, rail: 60, code: true, chat: true), "a point more doesn't")
  // Files on the right take their width from what the column may have, and give way after it.
  func room(_ window: CGFloat, column: CGFloat, chat: Bool = true) -> CGFloat {
    C.widestFiles(window: window, rail: 60, chat: chat, column: column)
  }
  t.expect(room(1440, column: 256) >= 256, "a laptop's window has room for both")
  t.expect(room(1200, column: 256) < 256 && room(1200, column: 48) >= 256, "a smaller one for the files and the strip")
  t.expect(room(1000, column: 48) < 200, "a small one for neither")
  t.expect(room(1000, column: 48, chat: false) >= 256, "unless the chat is hidden")
  t.eq(C.widest(window: 1440, rail: 60, code: true, chat: true, files: room(1440, column: 256)), 256)
  t.eq(C.widest(window: 900, rail: 60, code: false, chat: true, files: 256), .greatestFiniteMagnitude)
  // The window's own minimum, with the strip: the chat always fits beside the code.
  t.eq(MarkdownDockGeometry.placement(viewport: 880 - 48 - 60, alone: false, widthFraction: nil, prose: false).mode, .push)

  t.eq(C.place(wanted: true, fits: true, maximized: false), .docked)
  t.eq(C.place(wanted: true, fits: false, maximized: false), .strip)
  t.eq(C.place(wanted: false, fits: true, maximized: false), .strip)
  t.eq(C.place(wanted: true, fits: true, maximized: true), .hidden)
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
