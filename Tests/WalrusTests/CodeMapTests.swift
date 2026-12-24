import Foundation
import WalrusCore

/// `Store.save → Disk.write calls`, for the links from one symbol, or to it.
private func links(_ map: CodeMap, from name: String) -> Set<String> {
  Set(map.links.filter { map.title($0.from) == name }.map { "\($0.role.rawValue) \(map.title($0.to))\($0.certain ? "" : "?")" })
}

func codeMapLexerTests(_ t: T) throws {
  // Each of these holds a brace or quote that would end the scope around it if misread, and
  // `after` would be lost or put inside `before`.
  let swift = ##"""
    func before() {
      let a = "}\(list.map { "\($0)}" })}"
      let b = #"\n"}\#(a)"#
      let c = """
        } "quoted" \(a)
        """
      /* } /* } */ } */
    }
    func after() {}
    """##
  let one = CodeMap.read(sources: ["A.swift": swift])
  t.eq(one.symbols.map(\.name), ["A.swift", "before", "after"])
  t.eq(one.symbols.map(\.line), [1, 1, 9])

  let script = #"""
    export function before(x: number) {
      const a = `}${x > 1 ? `{${x}` : "}"}`
      const b = /[/}"]\/}/.test(a) || x / 2 > 1
      return <p title="}">Don't {b && <b>it's `{"}"}</b>} {/* } */}</p>
    }
    const generic = <T,>(value: T) => value
    export const after = () => <><Icon /></>
    function Icon() { return null }
    """#
  let two = CodeMap.read(sources: ["a.tsx": script])
  t.eq(two.symbols.map(\.name), ["a.tsx", "before", "generic", "after", "Icon"])
  t.eq(links(two, from: "after"), ["calls Icon"])
}

func codeMapSwiftTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Store.swift": """
    protocol Saving { func save(_ note: Note) }
    struct Note { var title: String; var tags: [Tag] }
    struct Tag { let name: String; func normalized() -> Tag { self } }
    final class Store: Saving {
      private let disk = Disk()
      var notes: [Note] = []
      func save(_ note: Note) { disk.write(note); touch() }
      func save(all: Bool) { for note in notes { save(note) } }
      func find(_ title: String) -> Note? { notes.first { $0.title == title } }
      private func touch() {}
    }
    """,
    "Disk.swift": """
    class Disk {
      func write(_ note: Note) { log("write") }
      func unusualName() {}
    }
    extension Store {
      var isEmpty: Bool { notes.isEmpty }
      func tidy() {
        if let note = find("a") { for tag in note.tags { _ = tag.normalized() } }
        let made = Note(title: "b", tags: [])
        save(made)
        save(all: true)
      }
    }
    func log(_ text: String) {}
    """,
    "View.swift": """
    struct NoteView {
      @Environment(Store.self) private var store
      let log = 1
      var body: Int { store.tidy(); mystery.unusualName(); items.append(1); return 0 }
    }
    """,
  ])
  // A property with a known type is followed; a call on `self` finds the type's own.
  t.eq(links(map, from: "Store.save"), ["takes Note", "calls Disk.write", "calls Store.touch", "calls Store.save", "uses Store.disk", "uses Store.notes"])
  // An extension's members are the type's, across files, and types follow a loop's list.
  t.eq(links(map, from: "Store.tidy"), ["calls Store.find", "calls Tag.normalized", "makes Note", "calls Store.save", "uses Note.tags"])
  t.eq(links(map, from: "Store"), ["inherits Saving"])
  t.eq(links(map, from: "Store.find"), ["returns Note", "uses Store.notes"])
  // Only a rare name is linked when what it is asked of isn't known, and it says so.
  t.eq(links(map, from: "NoteView.body"), ["calls Store.tidy", "uses NoteView.store", "calls Disk.unusualName?"])
  // Overloads are told apart by their first label.
  let saves = map.symbols.indices.filter { map.symbols[$0].name == "save" && map.title($0) == "Store.save" }
  let tidy = map.symbols.firstIndex { $0.name == "tidy" }!
  t.eq(Set(map.outgoing[tidy].map { map.links[$0].to }).intersection(saves).count, 2)
}

func codeMapScopeTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Sources/App/main.swift": "let shared = Page()\nshared.show()\nfunc usage() {}",
    "Sources/App/Page.swift": "struct Page { func show() { draw() }\n func draw() { helper(\"a\".shout()) } }",
    "Sources/Kit/Kit.swift": "func helper(_ s: String) { usage() }\nextension String { func shout() -> String { self } }\nstruct Unused {}",
    "Tests/KitTests/KitTests.swift": "func kitTests() { helper(\"\") }",
  ])
  // The system's `String` isn't the extension of it, but what the extension adds is.
  t.expect(!map.links.contains { map.symbols[$0.to].kind == .extension })
  t.expect(links(map, from: "Page.draw").contains("calls helper"))
  // Nothing outside a program can mean a name in its main.swift.
  t.eq(links(map, from: "helper"), [])

  let root = map.scope(.root, tests: false)
  t.eq(Set(root.nodes.map(\.title)), ["main.swift", "Page.swift", "Kit.swift"])
  t.eq(map.scope(.root, tests: true).nodes.count, 4)
  let layout = CodeMapLayout(root)
  func column(_ title: String) -> Int { root.nodes.first { $0.title == title }.flatMap { layout.spots[$0.id]?.column } ?? -1 }
  t.expect(column("main.swift") < column("Page.swift") && column("Page.swift") < column("Kit.swift"), "users are left of what they use")

  // In a file, callers outside are before it and what it uses is after.
  let page = map.scope(.file("Sources/App/Page.swift"), tests: false)
  t.eq(page.nodes.filter { $0.side == .before }.map(\.title), ["main.swift"])
  t.eq(page.nodes.filter { $0.side == .after }.map(\.title), ["Kit.swift"])
  t.eq(page.nodes.filter { $0.side == .inside }.map(\.title), ["Page", "show", "draw"])

  // A folder with too many parts keeps a box for the rest, which opens as the rest and nothing else.
  var many: [String: String] = [:]
  for folder in 0..<12 { for file in 0..<5 { many["src/f\(folder)/a\(file).ts"] = "export const x = 1" } }
  for file in 0..<40 { many["lib/deep/in/b\(file).ts"] = "import { x } from '../../../src/f1/a1'\nexport const y = x" }
  let wide = CodeMap.read(sources: many)
  let first = wide.scope(.root, tests: false)
  t.eq(first.nodes.map(\.size).reduce(0, +), 100)
  let rest = first.nodes.first { $0.word == "rest" }!
  t.eq(wide.summary(rest.place, tests: false).files, rest.size)
  t.eq(wide.trail(to: rest.place, tests: false), [.root, rest.place])
  // From any file the way back up passes only through boxes that hold it.
  for file in wide.files {
    let trail = wide.trail(to: .file(file.path), tests: false)
    t.expect(trail.first == .root && trail.last == .file(file.path) && trail.count >= 3, "\(file.path): \(trail)")
    for (outer, inner) in zip(trail, trail.dropFirst()) {
      t.expect(wide.scope(outer, tests: false, all: true).nodes.contains { $0.side == .inside && $0.place == inner }, "\(inner) is a box in \(outer)")
    }
  }
  // Tests are left out, except where there is nothing else.
  t.expect(!map.scope(.file("Tests/KitTests/KitTests.swift"), tests: false).nodes.isEmpty)
  t.eq(CodeMap.read(sources: ["a.test.ts": "const a = 1"]).scope(.root, tests: false).nodes.count, 1)
  t.eq(map.name(of: map.placeOfTopLevel(map.files[map.file(at: "Sources/App/main.swift")!].symbols.lowerBound)), "Top-level code")
  // The second of two with one name, gone: not the first instead.
  t.expect(map.symbol(at: .symbol(file: "Sources/App/Page.swift", title: "Page.draw", number: 1)) == nil)

  // Two that use each other still get a place each, and always the same one.
  let ring = CodeMap.read(sources: ["a.ts": "import { b } from './b'\nexport const a = () => b()", "b.ts": "import { a } from './a'\nexport const b = () => a()"])
  let scope = ring.scope(.root, tests: false)
  t.eq(CodeMapLayout(scope).spots.count, 2)
  t.eq(CodeMapLayout(scope).spots, CodeMapLayout(scope).spots)

  // A place survives the file being read again, by name.
  let draw = map.symbols.firstIndex { $0.name == "draw" }!
  t.eq(map.symbol(at: map.place(of: draw)), draw)
  t.expect(!map.has(.file("gone.swift")))
  t.eq(map.matches("draw").first?.title, "Page.draw")
}

func codeMapScriptTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "tsconfig.json": "{ // comments are allowed\n \"compilerOptions\": { \"paths\": { \"@/*\": [\"./src/*\"], }, }, }",
    "packages/db/package.json": "{\"name\": \"@acme/db\", \"exports\": {\".\": \"./dist/index.js\"}}",
    "packages/db/src/index.ts": """
    export * from "./client.js"
    export type { Row as DbRow } from "./types"
    """,
    "packages/db/src/client.ts": """
    import type { Row } from "./types"
    export class Client {
      constructor(private rows: Row[]) {}
      insert(row: Row): void { this.check(row) }
      check(row: Row) {}
    }
    export const connect = (): Client => new Client([])
    """,
    "packages/db/src/types.ts": "export interface Row { id: string }",
    "src/lib/save.ts": """
    import { connect, type DbRow } from "@acme/db"
    import * as format from "./format"
    const client = connect()
    export async function save(row: DbRow): Promise<DbRow> {
      client.insert(row)
      const format2 = format.pretty(row)
      return row
    }
    export default function reset() { const save = 1; return save }
    """,
    "src/lib/format.ts": "export const pretty = (x: unknown) => String(x)",
    "src/App.tsx": """
    import reset, { save } from "@/lib/save"
    import { Button as Press } from "./Button"
    export function App() {
      const { pretty } = await import("./lib/format")
      const onPress = () => save({ id: "save" })
      return <Press onClick={reset} save={pretty(1)}>Don't</Press>
    }
    """,
    "src/Button.tsx": "export const Button = memo(({ onClick }: Props) => <button onClick={onClick} />)\ntype Props = { onClick: () => void }",
  ])
  t.eq(links(map, from: "App"), ["calls save", "uses reset", "calls Button", "calls pretty"])
  t.eq(links(map, from: "save"), ["takes Row", "returns Row", "uses client", "calls Client.insert", "calls pretty"])
  // Its own `save` hides the module's.
  t.eq(links(map, from: "reset"), [])
  t.eq(links(map, from: "Client.insert"), ["takes Row", "calls Client.check"])
  t.eq(links(map, from: "connect"), ["returns Client", "makes Client"])
  t.eq(links(map, from: "Button"), ["takes Props"])
}

/// Half-written and hostile files: agents write while the map reads, and one bad file must not
/// take the rest, or the app, with it.
func codeMapBrokenTests(_ t: T) throws {
  let script = """
    import a, { b as c, type D } from "./b"
    export { x, y as z } from "./c"
    export * from "./a"
    @Dec({ a: [B] }) export class A<T> extends B implements C { constructor(private x: Foo[], y = {}) { super() }
      @Column() name: Map<string, Foo>
      static async get<T>(this: Foo, { a, b: { c } }: P): Promise<T> { return this.x[0].go<T>(`a${b}`) } }
    const { q, r: s } = await import("./b"), t = require("./c")
    module.exports = { q, r: s }
    const f = memo(function g(a: X): void { return <Select<Option> a="b" {...c}>it's {d}</Select> })
    export default async (a: A): Promise<B> => { for (const x of y) { x.b?.c() } }
    type U = { a: string } | Array<Foo>
    interface I extends J { k(l: M): N }
    """
  let swift = """
    @main struct A<T: B>: C, D where T: E { @Environment(F.self) private var f
      let g: [String: [H?]] = [:], h = { (a: I, b) -> J in a.k(b) }
      init?(_ l: M...) throws { guard let n = l.first?.o else { return nil } }
      func p<Q>(q r: @escaping (S) -> T = { _ in }) async throws -> (U, V)? { "\\(r("\\(1)"))" }
      subscript(w: X) -> Y { get { z[w] } } }
    extension A.B: C { case d(E), f; static func == (a: Self, b: Self) -> Bool { for (a, b) in c { a.d { $0 } } } }
    """
  // Cut off anywhere, and with any piece of it missing.
  for (name, text) in [("a.tsx", script), ("a.ts", script), ("a.svelte", "<script>\n\(script)\n</script>\n<A b={c}/>"), ("A.swift", swift)] {
    let bytes = Array(text.utf8)
    for n in 0...bytes.count {
      let cut = String(decoding: bytes[..<n], as: UTF8.self)
      let holed = String(decoding: bytes[..<n] + bytes[min(bytes.count, n + 9)...], as: UTF8.self)
      for text in [cut, holed] {
        let map = CodeMap.read(sources: [name: text])
        if map.symbols.contains(where: { $0.line < 1 || $0.endLine < $0.line }) { t.fail("\(name) cut at \(n) ends before it starts") }
      }
    }
  }

  // Deep and long enough to have overflowed the stack or taken minutes.
  let start = Date()
  func many(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }
  for (name, text) in [
    ("A.swift", "let x: " + many("[", 30_000)), ("A.swift", many("(", 60_000)), ("A.swift", "let a = b" + many(".c()", 20_000)),
    ("a.ts", "function f(" + many("{a:", 20_000)), ("a.ts", many("(", 60_000)), ("a.ts", "const a = b" + many(".c()", 20_000)),
    ("a.tsx", "const a = " + many("<a>", 5_000)), ("a.tsx", many("const a = <b>{", 300)),
  ] { _ = CodeMap.read(sources: [name: text]) }
  // Files that pass on everything from each other.
  var ring: [String: String] = ["use.ts": "import { gone, there } from './r0'\nexport const x = () => gone() + there()", "end.ts": "export const there = () => 1"]
  for n in 0..<30 { ring["r\(n).ts"] = (0..<30).map { "export * from './r\($0)'" }.joined(separator: "\n") + "\nexport * from './end'" }
  t.eq(links(CodeMap.read(sources: ring), from: "x"), ["calls there"])
  t.expect(Date().timeIntervalSince(start) < 30, "took \(Date().timeIntervalSince(start)) s")

  // Things that once hid every declaration after them.
  let after = CodeMap.read(sources: [
    "a.tsx": """
      const cache: Map<string, Foo>
      export function one() {}
      type P = Array<Foo>
      const list = [] as Array<string>
      function two() { return <div
        // don't
        id="x" /> }
      function three() { return <Select<Option> value={1} /> }
      const four = <const T,>(x: T) => x
      function five(s) { if (s) /["']/.test(s) }
      class Six { @Column() name: string; @Input() go() {} }
      """,
    "B.swift": "enum B { static func one() { let r = /[{\"]/ }\n static func two() {} }",
  ])
  t.eq(after.symbols.filter { $0.kind == .function }.map(\.name), ["one", "two", "one", "two", "three", "four", "five", "go"])
  t.eq(after.symbols.filter { $0.name == "name" }.map(\.word), ["property"])
}

/// What is read from disk, and what isn't.
func codeMapFilesTests(_ t: T) throws {
  let fm = FileManager.default
  let folder = fm.temporaryDirectory.appendingPathComponent("walrus-codemap-\(UUID().uuidString)")
  let outside = fm.temporaryDirectory.appendingPathComponent("walrus-codemap-out-\(UUID().uuidString).ts")
  defer {
    try? fm.removeItem(at: folder)
    try? fm.removeItem(at: outside)
  }
  try fm.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
  func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
  try Data("export const secret = () => 1".utf8).write(to: outside)
  try write("src/a.ts", "export const a = () => 1\r\nexport const b = () => a()\r\n")
  try write("src/big.ts", "// " + String(repeating: "x", count: 2_000_000))
  try fm.createSymbolicLink(at: folder.appendingPathComponent("src/link.ts"), withDestinationURL: outside)
  try fm.createSymbolicLink(at: folder.appendingPathComponent("src/same.ts"), withDestinationURL: folder.appendingPathComponent("src/a.ts"))
  let map = CodeMap.read(cwd: folder.path)
  t.eq(map?.files.map(\.path), ["src/a.ts", "src/same.ts"])
  t.eq(map?.skipped, 2)
  t.expect(CodeMap.contents("src/link.ts", in: folder.path) == nil, "a link out of the folder is not followed")
  t.expect(CodeMap.read(cwd: folder.path, cancelled: { true }) == nil)
}

/// `WALRUS_CODEMAP=/some/repo swift run walrus-tests codemap.live` reads a real checkout, and
/// writes what it found to `WALRUS_CODEMAP_OUT` for comparing with a compiler.
func codeMapLiveTests(_ t: T) throws {
  let env = ProcessInfo.processInfo.environment
  guard let cwd = env["WALRUS_CODEMAP"] else { return }
  let start = Date()
  guard let map = CodeMap.read(cwd: cwd) else { return t.fail("cancelled") }
  let time = Date().timeIntervalSince(start)
  print("  read in \(Int(time * 1000)) ms: \(map.files.count) files, \(map.files.map(\.lines).reduce(0, +)) lines, \(map.symbols.count) symbols, \(map.links.count) links (\(map.links.filter { !$0.certain }.count) by name only)")
  print("  not read: \(map.unread)")
  t.expect(map.error == nil, map.error ?? "")
  let begun = Date()
  let scope = map.scope(.root, tests: false), layout = CodeMapLayout(scope)
  print("  laid out in \(Int(Date().timeIntervalSince(begun) * 1000)) ms: \(scope.nodes.count) boxes, \(scope.edges.count) lines, \(layout.apart.count) apart")
  for c in 0..<layout.columns {
    let column = scope.nodes.filter { layout.spots[$0.id]?.column == c }.sorted { layout.spots[$0.id]!.row < layout.spots[$1.id]!.row }
    print("    " + column.map { "\($0.title) (\($0.size))" }.joined(separator: "  |  "))
  }
  guard let out = env["WALRUS_CODEMAP_OUT"] else { return }
  let rows = map.links.flatMap { link in
    link.lines.map { line -> [String: Any] in
      let a = map.symbols[link.from], b = map.symbols[link.to]
      return [
        "file": map.files[a.file].path, "line": line, "from": map.title(link.from), "to": b.name, "toFile": map.files[b.file].path,
        "toLine": b.line, "toEnd": b.endLine, "toKind": b.kind.rawValue, "role": link.role.rawValue, "certain": link.certain,
      ]
    }
  }
  let symbols = map.symbols.indices.map { n -> [String: Any] in
    let s = map.symbols[n]
    return ["name": s.name, "title": map.title(n), "kind": s.kind.rawValue, "file": map.files[s.file].path, "line": s.line, "end": s.endLine]
  }
  try JSONSerialization.data(withJSONObject: ["links": rows, "symbols": symbols]).write(to: URL(fileURLWithPath: out))
}
