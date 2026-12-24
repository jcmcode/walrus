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
  try codeMapSwiftLocalsTests(t)
  try codeMapSwiftValuesTests(t)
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
  t.eq(links(map, from: "Store.tidy"), ["calls Store.find", "calls Tag.normalized", "makes Note", "calls Store.save", "uses Note.tags", "uses Note.title"])
  t.eq(links(map, from: "Store"), ["inherits Saving"])
  t.eq(links(map, from: "Store.find"), ["returns Note", "uses Store.notes", "uses Note.title"])
  // Only a rare name is linked when what it is asked of isn't known, and it says so.
  t.eq(links(map, from: "NoteView.body"), ["calls Store.tidy", "uses NoteView.store", "calls Disk.unusualName?"])
  // Overloads are told apart by their first label.
  let saves = map.symbols.indices.filter { map.symbols[$0].name == "save" && map.title($0) == "Store.save" }
  let tidy = map.symbols.firstIndex { $0.name == "tidy" }!
  t.eq(Set(map.outgoing[tidy].map { map.links[$0].to }).intersection(saves).count, 2)
}

/// One name is many things in one function: each mention is of the one visible there.
private func codeMapSwiftLocalsTests(_ t: T) throws {
  let types = """
    struct A { var a = 0; var next: B; func go() {} }
    struct B { var b = 0; func go() {} }
    struct C { var c = 0; var a: A?; var all: [B] = [] }
    """
  func uses(_ body: String, _ members: String = "") -> Set<String> {
    let map = CodeMap.read(sources: ["T.swift": types, "F.swift": "struct F {\n var x: A\n var list: [A]\n \(members)\n func f() {\n\(body)\n }\n}"])
    return links(map, from: "F.f").filter { !$0.hasPrefix("makes") && !$0.contains(" F.") }
  }
  // By order and by block.
  t.eq(uses("let s = C()\n _ = s.c\n do { let s = B()\n _ = s.b }\n _ = s.all"), ["uses C.c", "uses B.b", "uses C.all"])
  t.eq(uses("let s = A(next: B())\n s.go()\n let r = s.next\n r.go()"), ["calls A.go", "calls B.go", "uses A.next"])
  // The value is read before the name hides it.
  t.eq(uses("let x = x.next\n x.go()"), ["uses A.next", "calls B.go"])
  t.eq(uses("let c = C()\n if let c = c.a { c.go() } else { _ = c.all }\n _ = c.c"), ["uses C.a", "calls A.go", "uses C.all", "uses C.c"])
  t.eq(uses("let c = C()\n guard let a = c.a, a.a > 0, let b = Optional(a.next) else { return }\n a.go(); b.go()"),
    ["uses C.a", "uses A.a", "uses A.next", "calls A.go"])
  t.eq(uses("var y: C?\n guard let y else { return }\n _ = y.c"), ["uses C.c", "uses C"])
  t.eq(uses("let a = C(), b = B()\n _ = a.c; _ = b.b"), ["uses C.c", "uses B.b"])
  // Closures: what the function hands them, named or not.
  t.eq(uses("list.forEach { x in x.next.go() }\n x.go()"), ["uses A.next", "calls B.go", "calls A.go"])
  t.eq(uses("_ = list.map { $0.next }.filter { $0.b > 0 }"), ["uses A.next", "uses B.b"])
  t.eq(uses("_ = list.map(\\.next).first?.b"), ["uses A.next", "uses B.b"])
  t.eq(uses("for (n, x) in list.enumerated() { x.go() }"), ["calls A.go"])
  t.eq(uses("each { $0.go() }\n each { one in one.go() }", "func each(_ body: (B) -> Void) {}"), ["calls B.go"])
  t.eq(uses("onDone = { $0.go() }", "var onDone: (B) -> Void"), ["calls B.go"])
  t.eq(uses("_ = list.first.flatMap { found($0) }?.c", "func found(_ a: A) -> C? { nil }"), ["uses C.c"])
  t.eq(uses("_ = lock.withLock { x }.next.b", "let lock = NSLock()"), ["uses A.next", "uses B.b"])
  // A word that is only sometimes a keyword, a label that looks like a statement.
  t.eq(uses("let (one, two) = open()\n one.go(); _ = two.c", "func open() -> (A, C) { fatalError() }"), ["calls A.go", "uses C.c"])
  t.eq(uses("x.go(for: 1, in: 2)\n list[0].go()"), ["calls A.go"])
}

private func codeMapSwiftValuesTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Kit.swift": """
    enum Pick { case one(Item), two(left: Item, right: Box), none }
    struct Item { var id = 0 }
    struct Box { var item: Item; var size = 0; static let shared = Box(item: Item()); static func make(_ n: Int) -> Box { .init(item: Item()) } }
    struct Fail: Error { var why = "" }
    enum Work {
      static func box(named: String) -> Result<Box, Fail> { fatalError() }
      static func show(_ box: Box) {}
      static func show(_ item: Item) {}
      static func show(all: [Item], limit: Int = Self.most()) {}
      static func most() -> Int { 1 }
      static func git(_ args: String...) {}
    }
    struct Table2 { subscript(row: Int) -> Item { Item() } }
    extension Result { var isOK: Bool { true } }
    extension View { func card(_ n: Int) -> some View { self } }
    struct Shell { struct Result { var text = "" } }
    """,
    "Use.swift": """
    func patterns(_ pick: Pick) {
      switch pick {
      case .one(let x): _ = x.id
      case .two(_, let x) where x.size > 0: _ = x.item
      default: break
      }
      if case .success(let x) = Work.box(named: "a") { _ = x.size } else { }
      guard case .failure(let e) = Work.box(named: "a") else { return }
      _ = e.why
    }
    func overloads(box: Box, item: Item) { Work.show(item) }
    func more() { Work.git("a", "b", "c"); _ = Work.box(named: "").isOK }
    func implicit() { let b: Box = .shared; Work.show(.make(1)); _ = b.size }
    func decoded(d: Decoder2) throws { let b = try d.decode(Box.self, from: 1); _ = b.size }
    func alias() { typealias W = Work; _ = W.most() }
    func table(t: Table2) { _ = t[row: 1].id }
    func views() { _ = Text("a").card(1); _ = "a".card(1) }
    func cast(x: Any) { _ = (x as? Box)?.item.id }
    func wrap() { _ = Task.detached { Work.most() }; other.isOK() }
    """,
  ])
  t.eq(links(map, from: "patterns").subtracting(["takes Pick"]),
    ["uses Item.id", "uses Box.size", "uses Box.item", "calls Work.box", "uses Fail.why", "uses Work"])
  let show = map.symbols.indices.filter { map.title($0) == "Work.show" }
  let from = map.symbols.firstIndex { $0.name == "overloads" }!
  t.eq(map.outgoing[from].map { map.links[$0].to }.filter(show.contains), [show[1]])
  t.eq(links(map, from: "more"), ["calls Work.git", "calls Work.box", "uses Result.isOK", "uses Work"])
  t.expect(links(map, from: "implicit").isSuperset(of: ["uses Box.shared", "uses Box.size"]), "\(links(map, from: "implicit"))")
  t.expect(links(map, from: "decoded").contains("uses Box.size"))
  t.expect(links(map, from: "alias").contains("calls Work.most"))
  t.eq(links(map, from: "table"), ["takes Table2", "calls Table2.subscript", "uses Item.id"])
  // Nothing is a view but a view, and a name alone says so.
  t.eq(links(map, from: "views"), ["calls View.card?"])
  t.expect(links(map, from: "cast").isSuperset(of: ["uses Box.item", "uses Item.id"]))
  // A property isn't what is called.
  t.eq(links(map, from: "wrap"), ["calls Work.most", "uses Work"])
  // What a default mentions is the function's.
  t.eq(links(map, from: "Work.show"), ["takes Box", "takes Item", "calls Work.most"])
  // A struct's own `init` is its properties.
  t.expect(links(map, from: "Box.make").contains("uses Box.item"))
}

/// `$0.1.isBusy`: the values of a tuple by their numbers.
func codeMapTupleTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "a.swift": """
    struct Job { func stop() {}
      func start() {} }
    struct Other { func stop() {} }
    struct Board {
      let rows: [(Int, Job)]
      let deep: [(Int, (Other, Job))]
      func plain() { rows.forEach { $0.1.stop() } }
      func named() { for row in rows { row.1.stop() } }
      func nested() { deep.forEach { $0.1.0.stop() } }
      func number() { rows.forEach { $0.0.stop() } }
      func unknown() { elsewhere().1.stop() }
      func literal() { let x = 1.5; x.stop() }
    }
    """
  ])
  t.expect(links(map, from: "Board.plain").contains("calls Job.stop"), "\(links(map, from: "Board.plain"))")
  t.expect(links(map, from: "Board.named").contains("calls Job.stop"), "\(links(map, from: "Board.named"))")
  t.expect(links(map, from: "Board.nested").contains("calls Other.stop"), "\(links(map, from: "Board.nested"))")
  // What isn't one of ours, or isn't known, is left out.
  for name in ["number", "unknown", "literal"] {
    t.expect(!links(map, from: "Board.\(name)").contains { $0.hasSuffix(".stop") }, "\(name): \(links(map, from: "Board.\(name)"))")
  }
}

/// Values that went through one of the system's functions or types on the way.
func codeMapSystemTests(_ t: T) throws {
  let all = CodeMap.read(sources: [
    "Kit.swift": """
    struct Job { var id = 0; var rank = 0; func halt() {} }
    struct Decoy { func halt() {}
      func sync() {} }
    struct Drawer { struct Key { var a = 0 } }
    struct Plan { var jobs: [Job]; var lead: Job; static let blank = Plan(jobs: [], lead: Job()) }
    enum Shade { case dark, light
      func paint() {} }
    enum Kinds: CaseIterable { case one
      func label() {} }
    struct Marks: PreferenceKey { static let defaultValue: Plan = Plan(jobs: [], lead: Job()); static func reduce() {} }
    extension EnvironmentValues { var plan: Plan { get { .blank } set {} } }
    extension UTType { static let job = UTType(exportedAs: "a") }
    extension NSAttributedString.Key { static let quoted = NSAttributedString.Key("q") }
    extension NSView { func tidy() {}
      func parts<T: NSView>(of type: T.Type) -> [T] { [] } }
    """,
    "Use.swift": """
    func dictionaries(jobs: [Job]) {
      let one = Dictionary(uniqueKeysWithValues: jobs.map { ($0.rank, $0) })
      one[1]?.halt()
      for (n, all) in Dictionary(grouping: jobs, by: { $0.rank }) { all.first?.halt(); n.halt() }
    }
    func uniqued(jobs: [Job], shades: [Shade]) {
      _ = Dictionary(zip(shades, jobs), uniquingKeysWith: { a, b in a.halt(); a.paint(); return b })
    }
    func pairs(jobs: [Job], plans: [Plan]) {
      for (job, plan) in zip(jobs, plans) { job.halt(); _ = plan.lead }
    }
    func nested(all: [[Job]]) { all.joined().forEach { $0.halt() } }
    func decoded(data: Data) throws { for job in try JSONDecoder().decode([Job].self, from: data) { job.halt() } }
    func caught() { let made = Result { Job() }; if case .success(let job) = made { job.halt() } }
    func waited(task: Task<Job, Never>) async { await task.value.halt() }
    func kinds() { Kinds.allCases.forEach { $0.label() } }
    func bound(plan: Binding<Plan>) { plan.wrappedValue.lead.halt() }
    final class Memo {
      static let kept = NSCache<NSString, Job>()
      func recall() { Memo.kept.object(forKey: "a")?.halt() }
    }
    struct Screen: View {
      @State private var picked: Job?
      @State private var ask: Plan?
      @Environment(\\.plan) private var plan
      var other = 0
      init(_ job: Job) { _picked = State(initialValue: job) }
      func missing() { _nothing = 1; _picked(1) }
      func surroundings() { plan.lead.halt() }
      func sheets() -> some View {
        Text("a").sheet(item: $picked) { job in Text("\\(job.halt())") }
          .alert("b", isPresented: x, presenting: ask) { plan in Text("\\(plan.lead)") } message: { plan in Text("\\(plan.jobs)") }
      }
      func moves() { Text("a").onChange(of: picked) { old, new in new?.halt() } }
      func marks() { Text("a").onPreferenceChange(Marks.self) { found in found.lead.halt() } }
      func drops(info: DropInfo) { _ = info.hasItemsConforming(to: [.job]) }
    }
    func styled(text: NSMutableAttributedString) {
      text.addAttribute(.quoted, value: 1, range: r)
      _ = NSAttributedString(string: "a", attributes: [.quoted: 1])
    }
    struct Field: NSViewRepresentable {
      final class Coordinator { var last: Job?; func sync() {} }
      func makeCoordinator() -> Coordinator { Coordinator() }
      func updateNSView(_ view: NSView, context: Context) { context.coordinator.sync(); _ = context.environment.plan }
    }
    final class Page: NSTextView { var shownText = ""
      func fix() { tidy() } }
    func pages() { _ = NSHostingView(rootView: Text("a")).parts(of: Page.self).map(\\.shownText) }
    func labels() { _ = NSTextFieldCell().parts(of: Page.self).map(\\.shownText) }
    private extension Optional where Wrapped == Job { func orStop() {} }
    func optional(job: Job?, shade: Shade?) { job.orStop(); shade.orStop() }
    extension View { fileprivate func boxed() -> some View { self } }
    func boxes() { _ = Text("a").boxed() }
    """,
    "Far.swift": "func far(job: Job?) { _ = Text(\"a\").boxed() }",
  ])
  let own = CodeMap.read(sources: [
    "Own.swift": """
    // The same names, but the repository's own.
    struct Job { func halt() {} }
    struct Decoy { func halt() {}
      func sync() {} }
    enum Shade { case dark
      func paint() {} }
    extension NSAttributedString.Key { static let quoted = NSAttributedString.Key("q") }
    struct Bench {
      func zip(_ a: [Job], _ b: [Job]) -> Shade { .dark }
      func use(jobs: [Job]) { for (a, _) in zip(jobs, jobs) { a.halt() } }
      func sheet(item: Job, _ then: (Shade) -> Void) {}
      func show(job: Job) { sheet(item: job) { x in x.halt(); x.paint() } }
      func other(context: Context, loose: Set<Int>) { context.coordinator.sync(); loose.first?.halt() }
      func text(names: [String]) { names.joined().halt(); _ = attribute([.quoted].count) }
      func attribute(_ n: Int) {}
    }
    """
  ])
  func has(_ from: String, in map: CodeMap? = nil, _ wanted: String...) {
    let found = links(map ?? all, from: from)
    for one in wanted { t.expect(found.contains(one), "\(from): \(one) not in \(found)") }
  }
  func hasNot(_ from: String, in map: CodeMap? = nil, _ unwanted: String...) {
    let found = links(map ?? all, from: from)
    for one in unwanted { t.expect(!found.contains { $0.contains(one) }, "\(from): \(one) in \(found)") }
  }
  for name in ["dictionaries", "pairs", "nested", "decoded", "caught", "uniqued", "waited", "bound", "Memo.recall", "Screen.moves", "Screen.sheets"] {
    has(name, "calls Job.halt")
  }
  has("pairs", "uses Plan.lead")
  has("kinds", "calls Kinds.label")
  has("Screen.init", "uses Screen.picked")
  has("Screen.surroundings", "uses Plan.lead", "calls Job.halt")
  has("Screen.sheets", "uses Plan.lead", "uses Plan.jobs")
  has("Screen.marks", "uses Plan.lead", "calls Job.halt")
  has("Screen.drops", "uses UTType.job")
  has("styled", "uses Key.quoted")
  has("Field.updateNSView", "calls Coordinator.sync", "uses EnvironmentValues.plan")
  has("Page.fix", "calls NSView.tidy")
  has("pages", "calls NSView.parts", "uses Page.shownText")
  hasNot("labels", "shownText")
  has("boxes", "calls View.boxed?")
  // An optional's own, of that type only.
  has("optional", "calls Optional.orStop")
  t.eq(all.links.filter { all.title($0.to) == "Optional.orStop" }.flatMap(\.lines).count, 1)
  // `_name` is only ever around a property there is, and isn't called.
  hasNot("uniqued", "paint")
  hasNot("Screen.missing", "picked", "other")
  // What the repository declares itself isn't the system's.
  hasNot("Bench.use", in: own, "halt")
  has("Bench.show", in: own, "calls Shade.paint")
  hasNot("Bench.show", in: own, "halt")
  hasNot("Bench.other", in: own, "sync", "halt")
  hasNot("far", "boxed")
  hasNot("Bench.text", in: own, "halt", "quoted")
}

/// Values that come through another name of `Result`, out of a holder of the system's, and out of
/// a list that can be none.
func codeMapWrappedTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Kit.swift": """
    struct Row { var name = "", size = 0; func open() -> Bool { true } }
    struct Decoy { var name = "", size = 0; func open() -> Bool { true } }
    struct Disk {
      func read() throws -> Row { Row() }
      func read(_ a: Int) throws -> Decoy { Decoy() }
      var rows: [Row]?, all: [Row] = [], groups: [String: [Row]] = [:], lists: [[Row]] = []
      func found(_ a: Int) -> [Row]? { nil }
      func found() -> [Row] { [] }
      func loaded() -> Opened<Row> { fatalError() }
    }
    typealias Opened<T> = Swift.Result<T, Error>
    extension Array { func tail() -> Int { 0 } }
    """,
    "Store.swift": """
    struct Store {
      struct Result { var name = ""; init(_ a: () -> Row) {} }
      let disk: Disk
      func named() async { let a = await Task.detached(priority: .utility) { Loaded(catching: disk.read) }.value
        switch a { case .success(let row): _ = row.name
        case .failure: break } }
      func trailing() async { let a = await Task.detached { Loaded { try disk.read() } }.value
        if case .success(let row) = a { row.open() } }
      func written() { if case .success(let row) = disk.loaded() { row.open() } }
      func own() { let a = Result { Row() }; _ = a.name }
      func mine() { if case .success(let row) = Mine { Row() } { row.open() } }
      func job() { if case .success(let row) = Fixed { Row() } { row.open() } }
    }
    private typealias Loaded<T> = Swift.Result<T, any Error>
    extension Store { typealias Mine<T> = Result<T, Error>
      typealias Fixed<T> = Swift.Result<Decoy, Error> }
    """,
    "Holders.swift": """
    final class Events { func change() {}
      static let marks = NSHashTable<Mark>.weakObjects()
      static func fired(_ p: UnsafeRawPointer) { Unmanaged<Events>.fromOpaque(p).takeUnretainedValue().change() }
      func kept(_ p: UnsafeRawPointer) { let one = Unmanaged<Events>.fromOpaque(p).takeRetainedValue(); one.change() }
      func opaque(_ p: UnsafeRawPointer) { Unmanaged<Events>.fromOpaque(p).change() }
      func seen() -> Bool { Events.marks.allObjects.contains { mark in mark.shown } }
      func table() { Events.marks.shown; Events.marks.allObjects.shown }
      func compared(a: Int, b: Int) -> Bool { a < b }
    }
    final class Mark: NSView { var shown = true }
    """,
    "Lists.swift": """
    func whole(_ disk: Disk) { _ = disk.rows.map { rows in rows.last?.open() } }
    func numbered(_ disk: Disk) { _ = disk.rows.map { $0.tail() } }
    func after(_ disk: Disk) { disk.rows.map { rows in rows[0] }?.open() }
    func given(_ rows: [Row]?) { _ = rows.map { all in all.first?.open() } }
    func local() { let rows: [Row]? = nil; _ = rows.flatMap { all in all.first?.open() } }
    func returned(_ disk: Disk) { _ = disk.found(1).map { all in all.first?.open() } }
    func keyed(_ disk: Disk) { _ = disk.groups["a"].map { all in all.first?.open() } }
    func first(_ disk: Disk) { _ = disk.lists.first.map { all in all.first?.open() } }
    func each(_ disk: Disk) { _ = disk.rows?.map { row in row.open() } }
    func forced(_ disk: Disk) { _ = disk.rows!.map { row in row.open() } }
    func plain(_ disk: Disk) { _ = disk.all.map { row in row.open() } }
    func overload(_ disk: Disk) { _ = disk.found().map { row in row.open() } }
    func bound(_ rows: [Row]?) { guard let rows else { return }; _ = rows.map { row in row.open() } }
    func chained(_ disk: Disk?) { _ = disk?.all.map { row in row.open() } }
    func compact(_ disk: Disk) { _ = disk.all.map { $0 }.map { row in row.open() } }
    func notOne(_ disk: Disk) { _ = disk.rows.map { row in row.name } }
    func notAll(_ disk: Disk) { _ = disk.all.map { rows in rows.tail() } }
    """,
  ])
  let own = CodeMap.read(sources: [
    "Own.swift": """
    // The same names, but the repository's own.
    struct Row { func open() {} }
    enum Result<T, E> { case success(Int)
      init(_ a: () -> T) { self = .success(1) } }
    typealias Loaded<T> = Result<T, Error>
    func alias() { if case .success(let row) = Loaded { Row() } { row.open() } }
    struct Unmanaged<T> { static func fromOpaque(_ a: Int) -> Unmanaged { fatalError() }
      func takeUnretainedValue() -> Int { 0 } }
    func taken() { Unmanaged<Row>.fromOpaque(1).takeUnretainedValue().open() }
    """
  ])
  func has(_ from: String, _ wanted: String) {
    t.expect(links(map, from: from).contains(wanted), "\(from): \(wanted) not in \(links(map, from: from))")
  }
  func hasNot(_ from: String, in other: CodeMap? = nil, _ unwanted: String...) {
    let found = links(other ?? map, from: from)
    for one in unwanted { t.expect(!found.contains { $0.contains(one) }, "\(from): \(one) in \(found)") }
  }
  // Called with nothing, so it is the `read` that takes nothing.
  has("Store.named", "uses Row.name")
  hasNot("Store.named", "Decoy")
  for name in ["Store.trailing", "Store.written"] { has(name, "calls Row.open") }
  // The store's own `Result`, by its name and by another.
  has("Store.own", "uses Result.name")
  hasNot("Store.own", "Row.name")
  for name in ["Store.mine", "Store.job"] { hasNot(name, "Row.open") }
  hasNot("alias", in: own, "open")
  hasNot("taken", in: own, "open")

  has("Events.fired", "calls Events.change")
  has("Events.kept", "calls Events.change")
  has("Events.seen", "uses Mark.shown")
  hasNot("Events.opaque", "change")
  hasNot("Events.table", "shown")

  // A condition for the compiler doesn't make a file a program, whose names nobody else sees.
  let conditions = CodeMap.read(sources: [
    "Gate.swift": "#if canImport(UIKit) && !os(watchOS)\nimport UIKit\n#elseif canImport(AppKit)\nimport AppKit\n#endif\nstruct Gate { func claim() {} }",
    "Use.swift": "func use(gate: Gate) { gate.claim() }\nfunc given(_ p: UnsafeRawPointer) {\n#if DEBUG\nUnmanaged<Gate>.fromOpaque(p)\n.takeUnretainedValue().claim()\n#endif\n}",
  ])
  for name in ["use", "given"] { t.expect(links(conditions, from: name).contains("calls Gate.claim"), "\(name): \(links(conditions, from: name))") }

  // What a generic function of the repository's returns, by a generic type given to it.
  let decoded = CodeMap.read(sources: ["Read.swift": """
    struct Box<T> { var item: T }
    struct Root { var name = "" }
    struct Reader { func decode<T>(_ type: T.Type, from text: String) -> T { fatalError() } }
    func read() { let box = Reader().decode(Box<Root>.self, from: "a"); _ = box.item.name }
    """])
  for one in ["uses Box.item", "uses Root.name"] { t.expect(links(decoded, from: "read").contains(one), "\(one): \(links(decoded, from: "read"))") }

  // The closure gets the whole list, and what it returns isn't in one.
  for name in ["whole", "after", "given", "local", "returned", "keyed", "first"] { has(name, "calls Row.open") }
  has("numbered", "calls Array.tail")
  for name in ["each", "forced", "plain", "overload", "bound", "chained", "compact"] { has(name, "calls Row.open") }
  hasNot("notOne", "Row.name", "Decoy")
  hasNot("notAll", "tail")
}

/// What a `catch` is given, and which of several of one name a call is of.
func codeMapCallsTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Kit.swift": """
    struct Fail: Error { var why = ""; func tell() {} }
    struct Other: Error { var why = ""; func tell() {} }
    struct Place { var path = "" }
    struct Disk { var path = "" }
    struct Home {
      var remote: Disk?
      static func remote(on device: Int, folder: String = "") -> Place { Place() }
      var types: Set<Int> = []
      func types(_ all: Int) {}
      var result: Result<Int, Error>?
      func result() -> Place { Place() }
      var act: (Int) -> Void
      func act(_ n: Int, twice: Bool) {}
      func find(_ name: String) -> Disk { Disk() }
      func find(_ name: String, path: String) -> Place { Place() }
      func ask(_ name: String, wait: Int = 1, all: [Int] = []) -> Disk { Disk() }
      func ask(_ name: String, wait: Int = 1, all: [Int] = [], then: (Int) -> Int) -> Place { Place() }
      func open(_ name: String, from: Int) -> Disk { Disk() }
      func open(_ name: String, sized: Int = 1, tall: Int = 2) -> Place { Place() }
      func same(_ name: String, in cwd: String) {}
      func same(_ name: String, in id: Int) {}
    }
    """,
    "Use.swift": """
    func caught() { do { try a() } catch let e as Fail where e.why == "" { e.tell() } }
    func nested() { do { try a() } catch let error as Outer.Fail { error.tell() } }
    func after() { do { try a() } catch let e as Fail { print(1) }
      e.tell() }
    func both() { do { try a() } catch let e as Fail { print(1) } catch let e as Other { e.tell() } }
    func bare() { do { try a() } catch let e { e.tell() } }
    func untyped() { do { try a() } catch { error.tell() } }
    func typed() { do throws(Fail) { try a() } catch { error.tell() } }
    func named() { do throws(Fail) { try a() } catch let e { e.tell() } }
    func beside() { do throws(Fail) { try a() } catch { print(1) }
      do { try a() } catch { error.tell() } }
    func inside() { do throws(Fail) { do { try a() } catch { error.tell() } } catch { print(1) } }
    func labels() { _ = Home.remote(on: 1).path }
    func property(home: Home) { _ = home.remote?.path }
    func bracketed(home: Home) { home.types(1) }
    func empty(home: Home) { _ = home.result().path }
    func closure(home: Home) { home.act(1) }
    func told(home: Home) { home.act(1, twice: true) }
    func full(home: Home) { let f = home.find(_:path:) }
    func trailing(home: Home) { _ = home.ask("a", wait: 2) { $0 }.path }
    func without(home: Home) { _ = home.ask("a", wait: 2).path }
    func condition(home: Home) { if home.ask("a").path == "" { print(1) } }
    func needed(home: Home) { _ = home.open("a").path }
    """,
  ])
  func to(_ from: String, _ name: String) -> [Int] {
    let from = map.symbols.firstIndex { $0.name == from }!
    return map.outgoing[from].map { map.links[$0] }.filter { map.symbols[$0.to].name == name }.map { map.symbols[$0.to].line }
  }
  func has(_ from: String, _ wanted: String) { t.expect(links(map, from: from).contains(wanted), "\(from): \(links(map, from: from))") }
  for name in ["caught", "typed", "named"] { has(name, "calls Fail.tell") }
  has("caught", "uses Fail.why")
  has("both", "calls Other.tell")
  // Only in its own body, and only where the type is said.
  for name in ["after", "bare", "untyped", "beside", "inside", "nested"] { t.expect(to(name, "tell").isEmpty, name) }
  t.expect(!links(map, from: "both").contains("calls Fail.tell"))
  has("labels", "uses Place.path")
  t.eq(to("labels", "remote"), [7])
  t.eq(to("property", "remote"), [6])
  has("property", "uses Disk.path")
  t.eq(to("bracketed", "types"), [9])
  t.eq(to("empty", "result"), [11])
  // A property that holds a closure can be called, but without labels.
  t.eq(to("closure", "act"), [12])
  t.eq(to("told", "act"), [13])
  t.eq(to("full", "find"), [15])
  t.eq(to("trailing", "ask"), [17])
  has("trailing", "uses Place.path")
  for name in ["without", "condition"] {
    t.expect(to(name, "ask") == [16], "\(name): \(to(name, "ask"))")
    has(name, "uses Disk.path")
  }
  t.eq(to("needed", "open"), [19])
}

/// Whose property a key path names, by what it is given to.
func codeMapKeyPathTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "a.swift": codeMapKeyPathSource,
    "b.swift": """
    struct Other { struct Entry { var digest = 1 } }
    struct Files { struct Entry { var data = 1 }
      var entries = [String: Entry]()
      func summed() { entries.mapValues(\\.digest) } }
    extension Files.Entry { var digest: Int { 1 } }
    """,
  ])
  func uses(_ name: String, _ wanted: Set<String>, line: UInt = #line) {
    let found = links(map, from: name)
    t.expect(wanted.isSubset(of: found), "\(name): \(found)", line: line)
  }
  func usesNone(_ name: String, line: UInt = #line) {
    let found = links(map, from: name).filter { $0.hasSuffix(".name") || $0.hasSuffix(".size") || $0.hasSuffix(".first") }
    t.expect(found.isEmpty, "\(name): \(found)", line: line)
  }
  for name in [
    "sum", "sums", "joined", "grouped", "paired", "decoded", "every", "generic", "genericLater", "genericElement", "local", "localLabel",
    "comparator", "comparators", "asked", "typed", "typedList", "returned", "standard", "handed", "observed", "registrar",
  ] { uses("Board.\(name)", ["uses Row.name"]) }
  uses("Board.changed", ["uses Board.rows"])
  uses("Board.apart", ["uses Row.name", "uses Tag.size"])
  // The other `Entry` has no `digest` of its own to be mistaken for.
  uses("Files.summed", ["uses Entry.digest"])
  for name in [
    "foreign", "foreignSum", "notOurs", "wrongLabel", "overloaded", "unbound", "plainType", "ownObserve", "elsewhereComparator", "text", "notHanded", "shadowed",
  ] { usesNone("Board.\(name)") }
}

private let codeMapKeyPathSource = """
struct Row { var name = ""; var size = 1 }
struct Tag { var name = ""; var size = 1 }
enum Side: CaseIterable { case left, right
  var name: String { "" } }
class State { var rows: [Row] = [] }
func best<T>(_ list: [T], by: KeyPath<T, String>) {}
func later<T>(by: (T) -> String, in list: [T]) {}
func each<S: Sequence>(_ list: S, by: KeyPath<S.Element, String>) {}
func nothing<T>(_ n: Int, by: KeyPath<T, String>) {}
func shadow<Tag>(_ n: Int, by: KeyPath<Tag, String>) {}
func plain(_ view: SystemView, by: KeyPath<SystemView, String>) {}
func locked<T>(_ body: (State) throws -> T) rethrows -> T { fatalError() }
func busy<T>(_ value: T, _ body: (State) -> Void) -> T { value }
class Watcher { func observe(_ path: KeyPath<Tag, Int>) {} }
class Board {
  var rows: [Row] = []
  var more: [Row] = []
  var tags: [Tag] = []
  var byID: [String: [Row]] = [:]
  let registrarOf = ObservationRegistrar()
  let row = Row()
  func sum() { (rows + more).map(\\.name) }
  func sums() { let all = (elsewhere() ?? []) + rows + more; all.map(\\.name) }
  func joined() { byID.values.joined().map(\\.name) }
  func grouped() { let g = Dictionary(grouping: rows, by: { $0 }); g["a"]?.map(\\.name) }
  func paired() { let p = Dictionary(uniqueKeysWithValues: rows.map { ("", $0) }); p.values.map(\\.name) }
  func decoded() { let c = system(); ((try? c.decode([Row].self, forKey: .rows)) ?? []).map(\\.name) }
  func every() { rows.allSatisfy(\\.name.isEmpty) }
  func generic() { best(rows, by: \\.name) }
  func genericLater() { later(by: \\.name, in: rows) }
  func genericElement() { each(rows, by: \\.name) }
  func local() { func pick(_ n: Int, _ of: (Row) -> String) {}; pick(1, \\.name) }
  func localLabel() { func pick(of: (Row) -> String, or: (Tag) -> Int) {}; pick(of: \\.name, or: { _ in 1 }) }
  func apart() { func pick(of: (Row) -> String, or: (Tag) -> Int) {}; pick(of: \\.name, or: \\.size) }
  func comparator() { rows.sorted(using: KeyPathComparator(\\.name)) }
  func comparators() { rows.sorted(using: [KeyPathComparator(\\.name), KeyPathComparator(\\.size)]) }
  func asked() { row[keyPath: \\.name] }
  func typed() { let path: KeyPath<Row, String> = \\.name }
  func typedList() { let paths: [KeyPath<Row, String>] = [\\.name, \\.name] }
  func returned() -> KeyPath<Row, String> { return \\.name }
  func standard(_ of: (Row) -> String = \\.name) {}
  func handed() { let s = locked { state in state.rows.isEmpty; return state }; s.rows.map(\\.name) }
  func observed() { let one = Seen(); one.observe(\\.row.name) }
  func registrar() { registrarOf.access(row, keyPath: \\.name) }
  func changed() { withMutation(keyPath: \\.rows) {} }

  func foreign() { elsewhere().map(\\.name) }
  func foreignSum() { (elsewhere() + somewhere()).map(\\.name) }
  func notOurs() { 5.map(\\.name) }
  func wrongLabel() { func pick(of: (Row) -> String) {}; pick(or: \\.name) }
  func overloaded() { func pick(_ of: (Row) -> String) {}; func pick(_ of: (Tag) -> String) {}; pick(\\.name) }
  func unbound() { nothing(1, by: \\.name) }
  func shadowed() { shadow(1, by: \\.name) }
  func plainType() { plain(elsewhere(), by: \\.name) }
  func ownObserve() { Watcher().observe(\\.first) }
  func elsewhereComparator() { store(rows, KeyPathComparator(\\.name)) }
  func text() { (rows.count + more.count).map(\\.name) }
  func notHanded() { let s = busy(1) { state in return state }; s.rows.map(\\.name) }
}
class Seen { var row = Row(); var first = 1 }
"""

/// A property read as a value is never the function of the same name.
func codeMapValueOrCallTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "a.swift": """
    class Grid: SystemGrid { func numberOfRows(in view: Int) -> Int { 1 }
      func total(_ n: Int) -> Int { n }
      var total: Int { 2 } }
    struct Page { let grid: Grid
      func compares() { grid.numberOfRows == 3 }
      func both() { grid.total == 3 }
      func hands() { use(grid.numberOfRows) }
      func calls() { grid.numberOfRows(in: 1) == 3 } }
    """
  ])
  t.expect(!links(map, from: "Page.compares").contains("uses Grid.numberOfRows"))
  t.expect(links(map, from: "Page.both").contains("uses Grid.total"), "\(links(map, from: "Page.both"))")
  t.expect(links(map, from: "Page.hands").contains("uses Grid.numberOfRows"), "\(links(map, from: "Page.hands"))")
  t.expect(links(map, from: "Page.calls").contains("calls Grid.numberOfRows"), "\(links(map, from: "Page.calls"))")
}

/// What the source settles by itself, one step further away than where the name is.
func codeMapSettledTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Kit.swift": """
    struct Reply { var sent = 0; func isSent() -> Bool { true }; static func error(_ s: String) -> Reply { Reply() }; static let none = Reply() }
    struct Wrong { var sent = 0; static func error(_ s: String) -> Wrong { Wrong() }; static let none = Wrong() }
    enum Outer {
      struct Middle { struct Inner { var deep = 0 } }
      enum Fault: Error { case lost }
    }
    struct Inner { var deep = 0 }
    struct Options { var chats = 0; var name = "" }
    enum Fix { case go(to: Reply, Wrong), plain }
    enum Value {
      case text(String), list([Value])
      var text: String? { nil }
      var short: Int { 0 }
    }
    struct Mark { static let frame = 1; var isWide = false }
    struct Store {
      func key(_ url: String) -> Wrong { Wrong() }
      static func key(_ url: String) -> Reply { Reply() }
      func open(_ path: String, in cwd: String) {}
      func open(_ path: String, in id: UUID) {}
      func change<T>(_ body: (Reply) -> (Bool, T)) -> Wrong? { nil }
      func change(_ body: (Reply) -> Bool) -> Reply? { nil }
      func run(_ body: (Reply) -> Void, done: ((Wrong) -> Void)? = nil) {}
      var note: Reply?
      func note(in place: String) -> Reply? { note }
      let first, second: Reply
      private var one = Reply(), two = Wrong()
      func pair() { one.sent = 1; two.sent = 2 }
      static let most = 1
      func cut(most: Int = most) {}
      func inner() { key("a").sent = 1 }
      static func outer() { key("a").sent = 1 }
    }
    extension Store { func node(_ a: String) {} }
    extension NSView { func fill(with other: Int) {} }
    """,
    "Use.swift": """
    func deep(_ a: Outer.Middle.Inner) { _ = a.deep }
    func fault(_ e: Error) { switch e { case let e as Outer.Fault: print(e)
      default: break } }
    func tried() throws -> Reply { return try .error("a") }
    func either(_ a: Int) -> Reply { return a == 1 && a != 2 ? .none : .error("a") }
    func set(_ a: Int) { let b: Reply = a == 1 ? .none : .error("a") }
    func given(_ a: Int) { take(1, a == 1 ? .none : .error("a")) }
    func take(_ a: Int, _ b: Reply) {}
    func instead(_ a: Reply?) { let b = a ?? .none }
    func boxed(_ a: Reply) { if a == (.none) { } }
    func guarded(_ a: Int) -> Reply { guard a == 1 else { return .error("a") }; do { return .none } }
    func said() { let a = { () -> Reply in return .none } }
    func local() -> Wrong { func b() -> Reply { return .none }; return .error("a") }
    func choice(_ a: Int) { let b = (a == 1 ? Reply() : nil) ?? Reply(); b.sent = 1 }
    func filled() { func shot(_ a: String, height: Int, width: Int = 1, _ o: Options) {}
      shot("a", height: 1, .init(chats: 1)) }
    func carried() { let a = Fix.go(to: .none, .error("a")) }
    func made() { _ = Value.text("a").short }
    func asked(_ v: Value) { _ = v.text }
    func mark() { Mark().frame(width: 1) }
    func typeKey() { Store.key("a").sent = 1 }
    func valueKey(_ s: Store) { s.key("a").sent = 1 }
    func opened(_ s: Store, _ u: URL) { s.open("a", in: u.appendingPathComponent("b").path) }
    func ident(_ s: Store, _ u: UUID) { s.open("a", in: u) }
    func plainly(_ s: Store) { s.change { $0.isSent() }?.sent = 1 }
    func paired(_ s: Store) { s.change { ($0.sent == 1, 1) }?.sent = 1 }
    func ran(_ s: Store) { s.run { $0.sent = 1 } }
    func noted(_ s: Store) { _ = s.note }
    func notedIn(_ s: Store) { _ = s.note(in: "a") }
    func listed(_ s: Store) { s.first.sent = 1; s.second.sent = 2 }
    func closed(_ s: [Store]) { s.forEach { mark in mark.pair() } }
    func keyed() { let mark = 1; let a = [mark: 2] }
    func entry() { let a = [mark: 2] }
    func mine(_ s: Store) { s.node("a") }
    private extension Store { func node(_ a: String) {} }
    """,
    "Not.swift": """
    func unknown(_ a: Int) { let b = a == 1 ? .none : .error("a") }
    func shadow(_ a: Int) { let b: Int = who(a == 1 ? .none : .none) }
    func apart(_ a: Int) -> Reply { let b = if a == 1 { .none } else { .none }
      return Reply() }
    func tuple(_ a: Int) { let b: Reply = who((.none, 1)) }
    func before(_ a: Int) -> Reply { let c = 1
      a == 1 ? .none : .none
      return Reply() }
    func guess(_ a: Foo) { a.fill() }
    func theirs(_ s: Store) { s.node("a") }
    """,
  ])
  func to(_ from: String, _ name: String, file: String = "Use.swift") -> [Int] {
    let from = map.symbols.firstIndex { $0.name == from && map.files[$0.file].path == file && $0.parent != nil }!
    return map.outgoing[from].map { map.links[$0] }.filter { map.symbols[$0.to].name == name }.map { map.symbols[$0.to].line }.sorted()
  }
  func has(_ from: String, _ wanted: String...) {
    for one in wanted { t.expect(links(map, from: from).contains(one), "\(from) \(one): \(links(map, from: from))") }
  }
  // `A.B.C` is the last, and each of the others.
  t.eq(to("deep", "Inner"), [4])
  t.eq(to("deep", "deep"), [4])
  has("deep", "uses Outer", "uses Outer.Middle")
  has("fault", "uses Outer.Fault")
  // `.x` behind `try`, in a ternary, after `??`, in brackets, and in blocks that are no closures.
  for name in ["either", "set", "given", "guarded"] { t.expect(to(name, "none") + to(name, "error") == [1, 1], name) }
  for name in ["instead", "boxed", "said"] { t.expect(to(name, "none") == [1], name) }
  t.eq(to("tried", "error"), [1])
  t.eq(to("local", "none") + to("local", "error"), [1, 2])
  t.eq(to("choice", "sent"), [1])
  // `.init(…)`, and what a case carries.
  has("filled", "uses Options.chats")
  t.eq(to("carried", "none") + to("carried", "error"), [1, 2])
  // A case, not the property of its name. A constant of the type is nothing a value has.
  t.expect(to("made", "text").isEmpty)
  t.eq(to("made", "short"), [13])
  t.eq(to("asked", "text"), [12])
  t.expect(to("mark", "frame").isEmpty)
  // Of the type or of a value.
  t.eq(to("typeKey", "key") + to("typeKey", "sent"), [18, 1])
  t.eq(to("valueKey", "key") + to("valueKey", "sent"), [17, 2])
  t.eq(to("inner", "key", file: "Kit.swift") + to("inner", "sent", file: "Kit.swift"), [17, 2])
  t.eq(to("outer", "key", file: "Kit.swift") + to("outer", "sent", file: "Kit.swift"), [18, 1])
  // By a later argument, or by what the closure returns.
  t.eq(to("opened", "open"), [19])
  t.eq(to("ident", "open"), [20])
  t.eq(to("plainly", "change"), [22])
  t.eq(to("paired", "change"), [21])
  t.eq(to("paired", "sent"), [1, 2])
  t.eq(to("ran", "sent"), [1])
  t.eq(to("noted", "note"), [24])
  t.eq(to("notedIn", "note"), [25])
  // Every name of one `let`, and a default, which is outside the parameters.
  t.eq(to("listed", "first") + to("listed", "second") + to("listed", "sent"), [26, 26, 1])
  t.eq(to("pair", "one", file: "Kit.swift") + to("pair", "two", file: "Kit.swift") + to("pair", "sent", file: "Kit.swift"), [27, 27, 1, 2])
  t.eq(to("cut", "most", file: "Kit.swift"), [29])
  // What a closure is given is its own name. A dictionary's key is a value.
  t.expect(to("closed", "mark").isEmpty)
  t.eq(to("closed", "pair"), [28])
  t.expect(to("keyed", "mark").isEmpty)
  t.eq(to("entry", "mark"), [20])
  // What a file keeps to itself comes first there, and is nobody else's.
  t.eq(to("mine", "node"), [35])
  t.eq(to("theirs", "node", file: "Not.swift"), [34])
  // Nothing says what these are.
  for name in ["unknown", "shadow", "apart", "tuple", "before"] {
    t.expect(to(name, "none", file: "Not.swift").isEmpty && to(name, "error", file: "Not.swift").isEmpty, name)
  }
  t.expect(to("guess", "fill", file: "Not.swift").isEmpty)
}

/// What a call's own arguments, and the code around a closure, say of types nobody wrote down.
func codeMapInferredTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "Kit.swift": """
    struct Row { var name = "", size = 0; func open() -> Bool { true } }
    struct Decoy { var name = "", size = 0; func open() -> Bool { true } }
    class Pet { var age = 0 }
    final class Cat: Pet { var lives = 9 }
    struct Fault: Error { var why = "" }
    struct Other: Error { var why = "" }
    enum Place { case far
      static let home = Place.far, none = Place.far
    }
    struct Box<Item> {
      struct Lid { var item: Item }
      var item: Item, lid: Lid?
      func all() -> [Item] { [] }
    }
    func need<V>(_ t: Int, _ value: V?, file: String = "") throws -> V { value! }
    func same<V>(_ a: @autoclosure () throws -> V, _ b: @autoclosure () throws -> V) {}
    func either<V>(_ a: V, _ b: V) -> V { a }
    func best<V>(_ all: [V], limit: Int, by rank: (V) -> Int) -> [V] { all }
    func run<R>(_ work: () throws -> R) -> Result<R, Error> { fatalError() }
    func ask<R>(_ name: String, decode: (Row) throws -> R, done: (Result<R, Error>) -> Void) {}
    func blank<Row>(_ a: Int) -> Row { fatalError() }
    func hand(_ given: (Row) -> Place) {}
    func risky() throws(Fault) -> Row { Row() }
    func risky2() throws(Other) -> Row { Row() }
    func loose() throws {}
    struct Store {
      func change<V>(_ body: (inout Row) -> (Bool, V)) -> (Row, V)? { nil }
      func change(_ body: (inout Row) -> Bool) -> Decoy? { nil }
      func run(_ decoy: Decoy) -> Decoy { decoy }
      func run(_ text: String) -> Row { Row() }
      func update<V>(_ body: (Row) -> (Bool, V), done: (V) -> Void) {}
    }
    enum Paint {
      static func tint(_ name: String) -> Row { Row() }
      static func tint(_ row: Row) -> Decoy { Decoy() }
    }
    extension JSON: ExpressibleByDictionaryLiteral {
      init(dictionaryLiteral elements: (String, JSON)...) {}
      static func pack(_ n: Int) -> JSON { fatalError() }
    }
    struct JSON { init(_ n: Int) {} }
    extension KeyedDecodingContainer { func decode(_ type: Row.Type, forKey key: Key) throws -> Row { Row() } }
    extension NSView {
      func firstPart<V: NSView>(of type: V.Type) -> V? { nil }
    }
    final class Panel: NSView { static var window: Int { 1 }
      static var open: Int { 1 }
      override func layoutAll() {} }
    extension View { func rowed(_ body: (Row) -> Void) -> some View { self } }
    """,
    "Use.swift": """
    func needed(r: Row?) throws { let a = try need(1, r); a.size = 1 }
    func picked(r: [Row]) { best(r, limit: 1, by: { $0.size }).first?.open() }
    func mixed(c: Cat, p: Pet) { either(c, p).age = 1 }
    func ran() { switch run({ Row() }) { case .success(let a): a.open()
      default: break } }
    func asked() { ask("a", decode: { $0.name }) { got in _ = got }
      ask("a", decode: { $0 }) { got in if case .success(let row) = got { row.open() } } }
    func compared(p: Place) { same(p, .home) }
    func inside() throws {
      func own<V>(_ a: Int, _ type: V.Type) -> V { fatalError() }
      own(1, Row.self).open() }
    func updated(s: Store) { s.update { row in (true, row) } done: { got in got.open() } }
    func boxed(b: Box<Row>) { b.item.open(); b.lid?.item.size = 1; b.all().first?.name = "" }
    func bare(b: Box<Int>) { b.item.open() }
    func shadowed() { let a = blank(1); a.open() }
    func plain(s: Store) { let a = s.change { $0.open() }; a?.size = 1 }
    func paired(s: Store) { let a = s.change { ($0.open(), 1) }; a?.0.size = 1 }
    func woven(s: Store, n: Int) { s.run("a \\(n) b").size = 1 }
    func tinted(r: Row?) { let a = r.map(Paint.tint); a?.name = "" }
    func written(n: Int) -> JSON { ["a": .pack(n)] }
    func decoded(c: KeyedDecodingContainer<Keys>) throws { _ = try c.decode(String.self, forKey: .a) }
    func decodedRow(c: KeyedDecodingContainer<Keys>) throws { _ = try c.decode(Row.self, forKey: .a) }
    func caught() { do { try risky().open() } catch { print(error.why) } }
    func caughtTwo() { do { try risky(); try risky2() } catch { print(error.why) } }
    func caughtAny() { do { try risky(); try loose() } catch { print(error.why) } }
    func caughtIn() { do { try risky(risky2()) } catch { print(error.why) } }
    func handed() { hand { row in .home } }
    func mapped(r: [Row]) { let a: [Place] = r.map { _ in .home } }
    func optional(r: Row?) { let a: Place? = r.map { _ in .home } }
    func unknownMap(r: Foo) { let a: [Place] = r.map { _ in .home } }
    func tuple() -> (Int, Place) { return (1, .home) }
    func other(a: Int) { let b = a == 1 ? Place.home : .none }
    func added(a: [Place]) { let b = a + [.home] }
    func moved(a: Place) { let b = a + .home }
    func closures() { let a: [(String, (Row) -> Int)] = [("a", { $0.size })] }
    func loop() { for change: (Row) -> Int in [{ $0.size }] { } }
    func empty(a: Int, r: [Row]) { let b = a == 1 ? [] : r.filter { $0.open() }; b.first?.size = 1 }
    func sliced(r: [Row], page: Range<Int>) { for row in r[page] { row.open() } }
    func indexed(r: [Row]) { r.indices.filter { $0 > 1 }.map { r[$0] }.first?.open() }
    func entries(r: Row) { let a = ["a": r]; a["a"]?.open() }
    func instead(a: Foo, r: Row) { let b = a.thing ?? r; b.open() }
    func chosen(r: [Row]) { r.compactMap { if $0.open() { $0 } else { nil } }.first?.size = 1 }
    func binds(r: Row) { Binding(get: { r }, set: { $0.open() }) }
    func words(weak: Row) { let unowned = weak; unowned.size = 1 }
    func twice(a: Int) { switch a {
      case 1:
        let row = Row()
        row.open()
      default: row.size = 1
      } }
    let row = Row()
    func seen(v: NSWindow) { v.contentView?.firstPart(of: Panel.self)?.layoutAll() }
    func theirs(v: Foo) { v.layoutAll() }
    func viewed() { VStack { }.rowed { $0.open() } }
    struct Outer {
      static var window = 1
      final class Inner: NSView { func look() { _ = window } }
      final class Free { func look() { _ = window } }
    }
    """,
  ])
  func to(_ from: String, _ name: String) -> [Int] {
    let all = map.symbols.indices.filter { map.title($0) == from && map.files[map.symbols[$0].file].path == "Use.swift" }
    return Set(all.flatMap { map.outgoing[$0] }.map { map.links[$0].to }.filter { map.symbols[$0].name == name }.map { map.symbols[$0].line }).sorted()
  }
  // What a generic function returns, by its arguments, what a closure returns, and a type given as itself.
  t.eq(to("needed", "size"), [1])
  t.eq(to("picked", "open") + to("picked", "size"), [1, 1])
  for name in ["ran", "asked", "inside", "updated"] { t.expect(to(name, "open") == [1], "\(name): \(to(name, "open"))") }
  t.eq(to("compared", "home"), [8])
  // Of a cat and a pet, both are pets.
  t.eq(to("mixed", "age"), [3])
  // A generic type's members, also of a type inside it.
  t.eq(to("boxed", "open") + to("boxed", "size") + to("boxed", "name"), [1, 1, 1])
  t.expect(to("bare", "open").isEmpty)
  // A generic name isn't the type that is called the same.
  t.expect(to("shadowed", "open").isEmpty)
  // Overloads by what the closure returns, by a string with something in it, and for `map(name)`.
  t.eq(to("plain", "size"), [2])
  t.eq(to("paired", "size"), [1])
  t.eq(to("woven", "size"), [1])
  t.eq(to("tinted", "tint") + to("tinted", "name"), [35, 2])
  t.eq(to("written", "pack"), [39])
  t.expect(to("decoded", "decode").isEmpty)
  t.eq(to("decodedRow", "decode"), [42])
  // `error`, when everything in the `do` throws one type.
  t.eq(to("caught", "why"), [5])
  for name in ["caughtTwo", "caughtAny", "caughtIn"] { t.expect(to(name, "why").isEmpty, name) }
  // `.home` in a closure, a tuple, a ternary and a sum.
  for name in ["handed", "mapped", "optional", "tuple", "added"] { t.expect(to(name, "home") == [8], name) }
  t.eq(to("other", "none"), [8])
  t.expect(to("unknownMap", "home").isEmpty && to("moved", "home").isEmpty)
  for name in ["closures", "loop", "empty", "chosen"] { t.expect(to(name, "size") == [1], "\(name): \(to(name, "size"))") }
  for name in ["sliced", "indexed", "entries", "instead", "binds"] { t.expect(to(name, "open") == [1], "\(name): \(to(name, "open"))") }
  // Words that are only keywords in front of a declaration.
  t.eq(to("words", "size"), [1])
  // What a `case` declares ends with it.
  t.eq(to("twice", "row"), [51])
  // Known by the type that was asked for, though the function is matched by name. An override can be of anything.
  t.eq(to("seen", "layoutAll"), [48])
  t.expect(to("theirs", "layoutAll").isEmpty)
  t.eq(to("viewed", "open"), [1])
  // A view has a `window` of its own.
  t.expect(to("Inner.look", "window").isEmpty)
  t.eq(to("Free.look", "window"), [56])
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
  try codeMapScriptLocalsTests(t)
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
  t.eq(links(map, from: "App"), ["calls save", "uses reset", "calls Button", "calls pretty", "uses pretty"])
  t.eq(links(map, from: "save"), ["takes Row", "returns Row", "uses client", "calls Client.insert", "calls pretty"])
  // Its own `save` hides the module's.
  t.eq(links(map, from: "reset"), [])
  t.eq(links(map, from: "Client.insert"), ["takes Row", "calls Client.check"])
  t.eq(links(map, from: "connect"), ["returns Client", "makes Client"])
  t.eq(links(map, from: "Button"), ["takes Props"])
}

private func codeMapScriptLocalsTests(_ t: T) throws {
  let map = CodeMap.read(sources: [
    "kit.ts": """
    export class A { next = new B(); go() {} }
    export class B { go() {}; stop() {}; then(): this { return this } }
    export interface Rig { a: A; make(): B; list: B[] }
    export type Kind = (typeof KINDS)[number]
    export const KINDS = ["x"] as const
    export type Late = { kind: Kind }
    export const one = 1, two = 2
    export const setup = () => { const a = new A(); return { a, b: new B() } }
    export async function load(): Promise<Rig> { return null as any }
    export class Refused extends Error { status = 1 }
    """,
    "use.ts": """
    import { A, B, Rig, Kind, Late, two, setup, load, Refused } from "./kit"
    export function blocks() {
      const s = new A()
      s.go()
      { const s = new B(); s.stop() }
      for (const s of [new B()]) { s.go() }
      return s.next
    }
    export function arrows(list: A[]) {
      const f = (a: number): B => make(a)
      f(1).stop()
      list.map((x) => x.next).forEach((y) => y.stop())
    }
    export async function fields() {
      const { a, make } = await load()
      a.go()
      make().stop()
      const { b } = setup()
      b.go()
    }
    export function hoisted() { if (late()) { return two } function late() { return 1 } }
    export function first() { if (ready()) return 1 }
    const ready = () => true
    export async function lazy() { const { A: Z } = await import("./kit"); return new Z() }
    export function other() { const a = 1, two = 2; return two }
    export function caught(e: unknown) { if (e instanceof Refused && e.status) return (e as unknown as B).stop() }
    export function chain() { const b = new B().then(); b.stop() }
    export function defaults(x = ready(), k?: Kind) {}
    export function typed(kinds: Map<string, Late>) { return kinds.get("a")!.kind }
    """,
  ])
  t.eq(links(map, from: "blocks"), ["makes A", "makes B", "calls A.go", "calls B.stop", "calls B.go", "uses A.next"])
  t.eq(links(map, from: "arrows"), ["takes A", "uses B", "calls B.stop", "uses A.next"])
  t.eq(links(map, from: "fields"), ["calls load", "calls setup", "calls A.go", "calls B.stop", "calls B.go"])
  t.eq(links(map, from: "hoisted"), ["uses two"])
  t.eq(links(map, from: "first"), ["calls ready"])
  t.eq(links(map, from: "lazy"), ["makes A"])
  t.eq(links(map, from: "other"), [])
  t.eq(links(map, from: "caught"), ["uses Refused", "uses Refused.status", "uses B", "calls B.stop"])
  t.eq(links(map, from: "chain"), ["makes B", "calls B.then", "calls B.stop"])
  t.eq(links(map, from: "defaults"), ["calls ready", "takes Kind"])
  t.eq(links(map, from: "typed"), ["takes Late"])
  t.eq(links(map, from: "Late"), ["holds Kind"])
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
    interface I extends J { k(l: M): N; readonly o?: { p: Q[] }; [r: string]: S
      t: Map<string, U> & V | null }
    const w = (x: Y, { z = a() }: B): x is C => { for (const [k, v] of x.entries()) { if (k instanceof D) return (v as unknown as E).f } }
    const g = xs.map((h, i) => ({ j: h.k, l })).filter(m => m.j!), n = o ? { p } : new Map<string, Q>()
    function r(s = t(), ...u) { const { v: { w }, ...x } = await import("./y"); return y?.[0]?.(z) }
    """
  let swift = """
    @main struct A<T: B>: C, D where T: E { @Environment(F.self) private var f
      let g: [String: [H?]] = [:], h = { (a: I, b) -> J in a.k(b) }
      init?(_ l: M...) throws { guard let n = l.first?.o else { return nil } }
      func p<Q>(q r: @escaping (S) -> T = { _ in }) async throws -> (U, V)? { "\\(r("\\(1)"))" }
      subscript(w: X) -> Y { get { z[w] } } }
    func m() { switch (a, b) { case (.c(let d), let .e(f, g: h)) where d.i > 0, .j(_, let d): d.k; case let e as N: break; default: l }
      for case let (o, p?) in q.enumerated() where o > 0 { p.r[s: 1]?.t = .init(u: \\.v.w) }
      guard let x, let y = x as? Z, case .success(let a1) = y.get() else { return }
      let b1 = c1 ? nil : (d1, e: f1), g1 = [h1, i1].map { $0.j1 + $1 }, k1 = (0..<9).map { l1 in m1; return n1(l1) }
      Button { o1 } label: { p1 in $q1.r1 }.s1(t1, u1: v1...) { $0 = .w1 } }
    struct V: W { @Environment(\\.x1) var y1; @State var z1: A?; init() { _z1 = State(initialValue: nil) }
      func u(context: Context) { context.coordinator.a(); for (a, b) in zip(c, [.d, .e: [.f]]) { a.b() } }
      let t = NSCache<A, [B]>().object(forKey: Dictionary(uniqueKeysWithValues: zip(a, b)) { a, _ in a }), r = Result { try a() }
      var body: some W { a.sheet(item: $z1) { b in b.c }.alert("", presenting: d) { e in e.f } message: { g in g.h }.onPreferenceChange(A.self) { $0.b } } }
    func w1() { do throws(A) { try b { c } d: { e } } catch let e as F.G where e.h { e.i(_:j:) } catch let k { k.l } catch { error.m(n:) { o } } }
    extension A.B: C { case d(E), f; static func == (a: Self, b: Self) -> Bool { for (a, b) in c { a.d { $0 } } } }
    """
  let paths = """
    func f<T, U: V>(_ a: [T], by: KeyPath<T, U> = \\.b) -> T { ((a + b) + [c]).map(\\.d.e) }
    extension A.B { func g() -> KeyPath<A, B> { func h(i: (A) -> B) {}; h(i: \\.j); f(&k, by: \\.l); return \\.m }
      let n: [KeyPath<A, B>] = [\\.o, \\A.p, \\.[0].q], r = s.sorted(using: [KeyPathComparator(\\.t)])
      func u() { let v = Dictionary(grouping: w, by: \\.x), y = z { a in return a }; b[keyPath: \\.c]; withMutation(keyPath: \\.d) {} } }
    """
  let settled = """
    private extension A.B.C { let a, b: D.E.F, c = 1, d: G = .h; static func e(f: Int = f, _ g: H...) -> X<Y>.Z { return try .i(a == 1 && !b ? .j : k ?? .l, m: (.n)) }
      func o() { let p, q: R; let s: T = if a { .u } else if b { .v } else { .w }; x.y { @MainActor [z] a -> B? in guard c else { return .d }; do { return .e } } f: { $0 }
        g(1, .init(h: [i: .j, k: .l ? .m : .n]), o: Self.p(q)) } }
    """
  let inferred = """
    struct A<T, U> { struct B { let c: T }; let b: [A<T, A<U, B>>.B] = [], d: (U) throws(E) -> T; override func e<V>(_ v: V..., f: (V) -> U = { $0 }) throws(F) -> (V, [U: A<V, T>]) }
    func g() { do { try h(i: "\\(j("\\(k)"))l", m).n { o in .p }; throw q } catch { error.r }; for s: (T) -> U in [{ $0.t }, { u in (.v, { $0.w }) }] { x??.y + [.z] }
      switch a { case .b: let c = d; default: let e = [f: g, h: i] ?? []; final.j = open } ; Task.detached(k: 1, operation: { if l { .m } else { nil } }).value
      Binding(get: { a.b }, set: { $0.c }); d.map(E.f); let g = Array(h)[i], j = k ? [] : l ?? .m; func n<O, P: Q>(_ o: O) -> P {}; n(n(n(o))) } }
    """
  let wrapped = """
    private typealias A<T> = Swift.Result<T, any E>; typealias B<T> = Result<[T], F>; typealias C<T> = C<C<T>>
    func f(a: [G]? = nil) -> A<G>? { let b: [G]? = a.map { $0.h }, c = Task.detached { A(catching: d.e) }.value; if case .success(let i) = A { try j() } { i.k }
      Unmanaged<L>.fromOpaque(m).takeUnretainedValue().n(); NSHashTable<O>.weakObjects().allObjects.map { p in p.q }; r?.s!.map(\\.t); u[v].flatMap { [w: $0] } }
    """
  // Cut off anywhere, and with any piece of it missing.
  for (name, text) in [("a.tsx", script), ("a.ts", script), ("a.svelte", "<script>\n\(script)\n</script>\n<A b={c}/>"), ("A.swift", swift), ("A.swift", paths), ("A.swift", settled), ("A.swift", inferred), ("A.swift", wrapped)] {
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

  func many(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }
  // Read off the main thread, where the stack is small.
  let nested = (0..<300).map { "let a\($0) = f { a\($0 + 1).b { c in c.d(a\($0 + 2)) } }" }.reversed().joined(separator: "\n")
  let script2 = (0..<300).map { "const a\($0) = f((x) => a\($0 + 1).b((c) => c.d(a\($0 + 2))))" }.joined(separator: "\n")
  let statics = (0..<300).map { "static let a\($0) = T.f(T.a\($0 + 1)).map { $0.b(T.a\($0 + 1)) } ?? T.a\($0 + 1)" }.joined(separator: "\n")
  let consts = (0..<300).map { "export const a\($0) = () => a\($0 + 1).map((x) => a\($0 + 1).b(x)).c" }.joined(separator: "\n")
  let done = DispatchSemaphore(value: 0)
  let small = Thread {
    _ = CodeMap.read(sources: ["A.swift": "func z() {\n\(nested)\na0.b.c()\n}", "B.swift": many("f(a: { x in ", 400), "C.swift": many("func f(a: A = { ", 200),
      "E.swift": "let a: [A] = " + many("[", 20000) + ".b", "F.swift": "let a: [A: B] = " + many("[.b: ", 5000) + ".c",
      "G.swift": "let a = " + many("zip(a, ", 2000) + "b", "H.swift": many("a.sheet(item: b) { c in ", 400),
      "I.swift": "func same<X>(_ a: X, _ b: X) -> X { a }\nfunc h() { " + many("same(1, ", 2000) + "b", "J.swift": "func lock<X>(_ a: () -> X) -> X { a() }\nfunc i() { " + many("lock { ", 2000),
      "D.swift": "enum T {\n\(statics)\nstatic func f<X>(_ x: X) -> X { x }\n}\nfunc y() { T.a0.b.c() }"])
    _ = CodeMap.read(sources: ["a.ts": "function z() {\n\(script2)\na0.b.c()\n}", "b.ts": many("f((x: { a: ", 400), "c.ts": many("function f(a = (", 200), "d.ts": consts])
    done.signal()
  }
  small.stackSize = 512 * 1024
  small.start()
  t.expect(done.wait(timeout: .now() + 20) == .success, "a small stack is enough")

  // Deep and long enough to have overflowed the stack or taken minutes. Twice as much may take about
  // twice as long, and not four times. The processor's time and not the clock's, and no limit in
  // seconds: a slow or busy machine is no fault of the map's.
  func deep(_ part: Int) -> [(name: String, text: String)] {
    [
    ("A.swift", "let x: " + many("[", 30_000 / part)), ("A.swift", many("(", 60_000 / part)), ("A.swift", "let a = b" + many(".c()", 20_000 / part)),
    ("a.ts", "function f(" + many("{a:", 20_000 / part)), ("a.ts", many("(", 60_000 / part)), ("a.ts", "const a = b" + many(".c()", 20_000 / part)),
    ("A.swift", many("a.map { $0.b { ", 20_000 / part)), ("A.swift", many("case let a: ", 40_000 / part)), ("A.swift", many("let a = ", 40_000 / part)),
    ("A.swift", "func f() { let s = 1\n" + many("{ s in s }\n", 15_000 / part) + many("s.a\n", 15_000 / part)), ("A.swift", many("if let a = b, ", 20_000 / part)),
    ("A.swift", "let a = b" + many(" + b", 20_000 / part)), ("A.swift", many("(a + ", 20_000 / part)), ("A.swift", "f(" + many("a: \\.b, ", 20_000 / part)),
    ("A.swift", "let a = " + many("b == c ? .d : ", 20_000 / part)), ("A.swift", "let " + many("a, ", 20_000 / part)), ("A.swift", "struct A { let a = 1" + many(", b = 1", 20_000 / part)),
    ("A.swift", many("(.a, ", 10_000 / part)), ("A.swift", many("a = if b { .c } else ", 10_000 / part)), ("A.swift", "let a: " + many("A.", 20_000 / part)),
    ("A.swift", many("a.locked { b in return a.locked { ", 10_000 / part)), ("A.swift", (0..<300 / part).map { "let a\($0) = a\($0 + 1) + a\($0 + 1)" }.joined(separator: "\n")),
    ("A.swift", many("do { try a(", 10_000 / part)), ("A.swift", many("do { try a() } catch { ", 10_000 / part)), ("A.swift", many("a ?? ", 20_000 / part)), ("A.swift", many("(1, { $0.a }, ", 10_000 / part)),
    ("A.swift", many("a.map { .b } + ", 10_000 / part)), ("A.swift", "let a = " + many("a.map { b in ", 10_000 / part)), ("A.swift", many("\"\\(", 150 / part)), ("A.swift", many("switch a { case .b: ", 10_000 / part)),
    ("A.swift", "func f<T>(_ a: T, _ b: T) -> T { a }\nfunc g() { " + many("f(1, ", 8_000 / part)), ("A.swift", "func f<T>(_ a: () -> T) -> T { a() }\nfunc g() { " + many("f { ", 8_000 / part)),
    ("A.swift", "struct A { func f(_ a: A) -> A { a }\nfunc f(_ a: Int) -> Int { a } }\nfunc g(a: A) { " + many("a.f(", 8_000 / part) + "a"), ("A.swift", "let a: " + many("A<", 10_000 / part)),
    ("A.swift", "func f<T>(_ a: T) -> T { a }\n" + (0..<4_000 / part).map { "let a\($0) = f(a\($0 + 1))" }.joined(separator: "\n")),
    ("A.swift", "struct A { let b: [A]? }\nfunc g(a: A) { " + many("a.b.map { a in a.b.map { ", 8_000 / part)), ("A.swift", "let a: [A]?\nfunc g() { a" + many(".map { $0 }", 10_000 / part)),
    ("A.swift", many("typealias A<T> = Swift.Result<T, E>\n", 4_000 / part) + many("A { ", 8_000 / part)), ("A.swift", "typealias A<T> = [A<T>: A<T>]\nlet a: " + many("A<", 10_000 / part)),
    ("A.swift", many("Unmanaged<A>.b(", 10_000 / part)), ("A.swift", many("NSHashTable<", 10_000 / part) + many(">.a", 10_000 / part)),
    ("a.ts", many("(a) => ", 20_000 / part)), ("a.ts", many("for (const a of (", 20_000 / part)), ("a.ts", many("interface A { b: { ", 20_000 / part)), ("a.ts", many("a = {b: ", 20_000 / part)),
    ("a.ts", "function f() { const s = 1\n" + many("{ const s = 2 }\n", 15_000 / part) + many("s.a\n", 15_000 / part)),
    ("a.tsx", "const a = " + many("<a>", 5_000 / part)), ("a.tsx", many("const a = <b>{", 300 / part)),
    ]
  }
  func cost(_ one: (name: String, text: String)) -> Double {
    let start = clock()
    _ = CodeMap.read(sources: [one.name: one.text])
    return Double(clock() - start) / Double(CLOCKS_PER_SEC)
  }
  for (half, whole) in zip(deep(2), deep(1)) {
    var growth = 0.0
    // Again when it looks slow, because something else can have had the processor's caches.
    for _ in 0..<3 {
      let one = cost(half), two = cost(whole)
      growth = two < 0.05 ? 0 : two / max(one, 0.001)
      if growth < 3 { break }
    }
    t.expect(growth < 3, "\(whole.name) \(whole.text.prefix(40)): twice as much took \(growth) times as long")
  }
  // Files that pass on everything from each other.
  var ring: [String: String] = ["use.ts": "import { gone, there } from './r0'\nexport const x = () => gone() + there()", "end.ts": "export const there = () => 1"]
  for n in 0..<30 { ring["r\(n).ts"] = (0..<30).map { "export * from './r\($0)'" }.joined(separator: "\n") + "\nexport * from './end'" }
  t.eq(links(CodeMap.read(sources: ring), from: "x"), ["calls there"])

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
  // Tracked, then deleted: still listed by git, and not something the map left out.
  try write("src/gone.ts", "export const gone = 1")
  _ = Shell.run(["git", "-C", folder.path, "init", "-q"])
  _ = Shell.run(["git", "-C", folder.path, "add", "src/gone.ts"])
  try fm.removeItem(at: folder.appendingPathComponent("src/gone.ts"))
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
