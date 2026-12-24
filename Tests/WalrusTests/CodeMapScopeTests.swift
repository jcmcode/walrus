import Foundation
import WalrusCore

/// How a file too big for one screen is arranged (`CodeMapOutline`).
func codeMapOutlineTests(_ t: T) throws {
  func functions(_ names: String, _ range: Range<Int>, calling: String? = nil) -> String {
    range.map { "  func \(names)\($0)() { \(calling.map { "\($0)()" } ?? "") }" }.joined(separator: "\n") + "\n"
  }
  let small = "struct Small {\n" + functions("s", 0..<20) + "  // MARK: - Later\n" + functions("t", 0..<5) + "}\n"
  let big = """
    protocol Host { func host() }
    final class Engine {
      var speed = 1
      init() { start0() }
      func reset() { speed = 0 }
    \(functions("own", 0..<4))
      // MARK: - Starting
    \(functions("start", 0..<12, calling: "help0"))
      // MARK: Helpers
    \(functions("help", 0..<14))
      // MARK: Helpers
    \(functions("more", 0..<3))
      // MARK: - Odd
      func lonely() { more0() }
    }
    extension Engine: Host {
      func host() { start1() }
      func other() {}
      func third() {}
    }

    """
  let user = "func drive() { Engine().start3() }\n"
  let sources = ["App/Small.swift": small, "App/Engine.swift": big, "Use/Drive.swift": user]
  let map = CodeMap.read(sources: sources)
  let outline = CodeMapOutline(map) { sources[$0] }
  let file = CodeMapPlace.file("App/Engine.swift")

  func inside(_ place: CodeMapPlace) -> [String] { map.scope(place, outline, tests: false).nodes.filter { $0.side == .inside }.map(\.title) }
  // A small file is untouched, sections or not.
  t.eq(inside(.file("App/Small.swift")).count, 26)
  // The class alone would be one box, so its sections are; the odd one out stays a function, and
  // what comes before the first section goes by the class's name.
  t.eq(inside(file), ["Host", "Engine", "Starting", "Helpers", "Helpers", "lonely", "Engine: Host"])
  let whole = map.scope(file, outline, tests: false)
  t.eq(whole.hiddenInside, 0)
  func node(_ title: String) -> CodeMapScope.Node { whole.nodes.first { $0.title == title }! }
  t.eq(node("Starting").subtitle, "12 functions")
  t.expect(whole.edges.contains { $0.from == node("Starting").id && $0.to == node("Helpers").id && $0.weight == 12 }, "calls between sections add up")
  let layout = CodeMapLayout(whole)
  t.expect(layout.spots[node("Starting").id]!.column < layout.spots[node("Helpers").id]!.column, "users are left of what they use")

  // Inside a section: its functions, with the rest of the file and other files around them.
  let starting = map.scope(node("Starting").place, outline, tests: false)
  t.eq(starting.nodes.filter { $0.side == .inside }.map(\.title), (0..<12).map { "start\($0)" })
  t.eq(Set(starting.nodes.filter { $0.side == .before }.map(\.title)), ["Engine", "Engine: Host", "Drive.swift"])
  t.eq(starting.nodes.filter { $0.side == .after }.map(\.title), ["Helpers"])

  // Every function is in one box, and the way up from it passes through that box.
  let symbols = map.files[map.file(at: "App/Engine.swift")!].symbols.filter { map.symbols[$0].kind == .function }
  for n in symbols {
    let trail = map.trail(to: map.place(of: n), outline, tests: false)
    t.expect(trail.last == map.place(of: n) && trail.contains(file), "\(map.title(n)): \(trail)")
    for (outer, inner) in zip(trail, trail.dropFirst()) {
      t.expect(map.scope(outer, outline, tests: false, all: true).nodes.contains { $0.side == .inside && $0.place == inner }, "\(inner) is a box in \(outer)")
    }
  }
  // Two sections of one name are two places, kept by name when the file is read again.
  let helpers = whole.nodes.filter { $0.title == "Helpers" }.map(\.place)
  t.eq(Set(helpers).count, 2)
  t.eq(helpers.map { map.symbols(at: $0, outline).count }, [14, 3])
  let edited = CodeMap.read(sources: ["App/Engine.swift": "// new\n" + big, "Use/Drive.swift": user])
  let again = CodeMapOutline(edited) { _ in "// new\n" + big }
  t.expect(helpers.allSatisfy { edited.has($0, again) })
  // Shrunk to a small file, its sections are gone, and so is a place in one.
  let shrunk = CodeMap.read(sources: ["App/Engine.swift": small])
  t.expect(!shrunk.has(helpers[0], CodeMapOutline(shrunk) { _ in small }))
  t.eq(CodeMapLayout(map.scope(file, outline, tests: false)).spots, layout.spots)

  // With no sections, a function has those only it uses with it, however deep, even in a ring.
  var script = ""
  for n in 0..<8 {
    script += "export function job\(n)() { a\(n)(); b\(n)(); common() }\nfunction a\(n)() { c\(n)() }\nfunction b\(n)() {}\nfunction c\(n)() { a\(n)() }\n"
  }
  script += "function common() {}\nfunction left() { right() }\nfunction right() { last() }\nfunction last() { left() }\n"
  let jobs = CodeMap.read(sources: ["jobs.ts": script])
  let grouped = CodeMapOutline(jobs) { _ in script }
  let boxes = jobs.scope(.file("jobs.ts"), grouped, tests: false).nodes
  t.eq(boxes.filter { $0.word == "helpers" }.map(\.title).filter { $0.hasPrefix("job") }.count, 8)
  t.expect(boxes.contains { $0.title == "common" && $0.word != "helpers" })
  t.eq(Set(boxes.flatMap { jobs.symbols(at: $0.place, grouped) + [jobs.symbol(at: $0.place)].compactMap { $0 } }).count, 36)
}

/// Little room narrows the columns before it zooms out, and plenty changes nothing.
func codeMapWidthsTests(_ t: T) throws {
  for columns in 1...8 {
    let wide = CodeMapWidths(columns: columns, viewport: 1080)
    t.expect(wide.box == 200 && wide.gap == 50 && wide.margin == 26, "\(columns) columns with room are as wide as ever")
    var last = CodeMapWidths(columns: columns, viewport: 300)
    for viewport in stride(from: 301.0, through: 1600, by: 1) {
      let w = CodeMapWidths(columns: columns, viewport: viewport)
      t.expect(w.box >= 144 && w.box <= 200 && w.fit >= CodeMapWidths.smallest && w.fit <= 1)
      t.expect(w.box >= last.box && w.box - last.box < 2 && abs(w.fit - last.fit) < 0.02, "\(columns) columns jump at \(viewport)")
      // Only what can't be squeezed any more is zoomed out below 1080, and only for lack of room.
      if w.box < 200 { t.expect(w.content * w.fit > viewport - 4, "\(columns) columns leave room unused at \(viewport)") }
      last = w
    }
  }
  // Five columns fit in the smallest window, and beside the details in the next.
  for viewport in [572.0, 680, 770] {
    let w = CodeMapWidths(columns: 5, viewport: viewport)
    t.expect(w.content * w.fit <= viewport, "five columns don't fit in \(viewport)")
  }
}
