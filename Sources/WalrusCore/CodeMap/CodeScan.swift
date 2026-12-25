import Foundation

/// What a piece of code is, as far as the map tells them apart.
package enum CodeSymbolKind: String, Sendable {
  /// The file itself: code outside any declaration.
  case file
  case type, `extension`, function
  /// Stored state, constants. A computed property is a function.
  case value
}

/// Type links track construction, return, input and storage.
package enum CodeLinkRole: String, Sendable, CaseIterable {
  case calls, makes, returns, takes, holds, inherits, uses
}

/// CodeMapBuilder resolves cross-file names after independent scans.
struct ScannedFile: Sendable {
  /// The first is the file itself.
  var symbols: [ScannedSymbol]
  var references: [ScannedReference] = []
  var imports: [ScriptImport] = []
  var exports: [ScriptExport] = []
  var lines = 0
  var locals = 0
  /// The generic functions declared inside others.
  var generic: [String] = []
  /// Has `#Preview { … }`: code outside any declaration that doesn't make the file a program.
  var previews = false
}

struct ScannedSymbol: Sendable {
  var name: String
  var kind: CodeSymbolKind
  /// As the source says it: `struct`, `interface`, `func`.
  var word: String
  var parent: Int?
  var line: Int
  var endLine: Int
  var signature = ""
  /// Aliases store their target and interfaces their fields.
  var type: TypeName?
  /// What a value is set to, or a function returns, when its type isn't written.
  var origin: ScannedValue?
  /// Its parameters, whose labels tell Swift overloads apart. Nil when not known.
  var parameters: [ScannedParameter]?
  var cases: [String: TypeName] = [:]
  /// Keep same-name bindings in scope-start order to resolve shadowing.
  var locals: [String: [ScannedLocal]] = [:]
  /// Not visible in other files.
  var hidden = false
  var isStatic = false
  /// Has an `init` where it is declared, so none is made from its properties.
  var hasInit = false
  /// `override`: whoever is asked for it can be any of what the superclass is.
  var overrides = false
  /// `throws`, and `throws(Foo)`.
  var canThrow = false
  var error: TypeName?
  /// Its type is written with a `?`, which `type` leaves out.
  var isOptional = false
}

struct ScannedParameter: Sendable {
  var label: String
  var name: String
  var type: TypeName?
  var repeats = false
  /// Can be left out of a call.
  var hasDefault = false
  var isOptional = false
}

/// A chain, and where in the file it is read: the same name is something else further on.
struct ScannedValue: Sendable {
  var chain: [ChainPart]
  var at: Int

  static func typed(_ type: TypeName, at: Int) -> ScannedValue { ScannedValue(chain: [.typed(type)], at: at) }
  static func value(_ value: ChainValue, at: Int) -> ScannedValue { ScannedValue(chain: [.value(value)], at: at) }
  func extended(_ part: ChainPart) -> ScannedValue { ScannedValue(chain: ScanState.extend(chain, part), at: at) }
  func extended(_ name: String) -> ScannedValue { extended(ChainPart(name: name)) }
}

struct ScannedLocal: Sendable {
  var id: Int
  /// The tokens it is visible in.
  var visible: Range<Int>
  var value: ScannedValue?
  var symbol: Int?
  /// What a function declared inside another takes.
  var parameters: [ScannedParameter]?
  /// `T` of a function declared inside another.
  var generics: [String] = []
  /// `guard let name else`: what had the name before, so using it is using that.
  var same = false
  /// Its type is written with a `?`.
  var isOptional = false
  /// Link enclosing bindings by index to skip expired scopes.
  var outer: Int?
}

/// The part of a written type that can be followed. `Foo?` is `Foo`.
indirect enum TypeName: Sendable, Equatable {
  struct Part: Sendable, Equatable {
    var name: String
    var type: TypeName?
  }
  /// `Outer.Inner` has both.
  case named(String, outer: String?)
  /// `Preview<Zone>`, a type of the repository's or somebody else's.
  case generic(TypeName, [TypeName?])
  case list(TypeName?)
  case map(TypeName?, TypeName?)
  /// A tuple, or an object type's fields.
  case parts([Part])
  case function([TypeName?], TypeName?)
  case result(TypeName?, TypeName?)
  /// `typeof config`, `ReturnType<typeof make>`.
  case value(String)
}

/// One step of `model.store.save()`.
struct ChainPart: Sendable {
  /// Empty when it isn't a name: a literal, `(a + b)`.
  var name: String
  var call = false
  /// `rows.map` and not `rows?.map`: of an optional list, the first is the optional's own.
  var isDirect = false
  /// Which token it is, to find what it is called with. Negative when that isn't one.
  var at: Int32 = -1
  var value: ChainValue?
  /// The labels it is called with, where overloads can return different things.
  var labels: [String]?
  static let unknown = ChainPart(name: "")
  /// `[…]`: one of what it holds.
  static let item = ChainPart(name: "[]")
  /// `[…]` with labels, which tell subscripts apart.
  static func item(_ labels: [String]) -> ChainPart {
    ChainPart(name: labels.contains { $0 != "_" } ? "[" + labels.joined(separator: ":") + "]" : "[]")
  }
  /// One of them, by a `for` loop. A dictionary's are pairs.
  static let each = ChainPart(name: "[for]")
  /// The same of what a list written out stands for, which can be a type of its own.
  static let written = ChainPart(name: "[list]")
  static let pairing = ChainPart(name: "[map]")
  static func typed(_ type: TypeName) -> ChainPart { ChainPart(name: "", value: .type(type)) }
  static func value(_ value: ChainValue) -> ChainPart { ChainPart(name: "", value: value) }
}

/// What is known of a step besides its name.
indirect enum ChainValue: Sendable {
  /// A chain starting with something of this type.
  case type(TypeName)
  /// Something in brackets.
  case of(ScannedValue)
  /// A list written out, by its first.
  case items(ScannedValue)
  /// A dictionary written out, by its first key and value.
  case pairs(ScannedValue, ScannedValue)
  /// An object written out: `{ store, save: disk.save }`.
  case object([(name: String, value: ScannedValue)])
  /// What the closure given to this call returns.
  case returns(ScannedValue)
  /// What a function of the system's that puts it together is called with: `zip(a, b)`.
  case given([ScannedValue])
  /// The same for any other call, where it only counts if the call says it returns that.
  case handed(ScannedValue)
  /// `a + b`, which is a list when one of them is.
  case sum(ScannedValue, ScannedValue)
  /// `import("./x")`, whose parts are what the file exports.
  case module(String)
  /// `\.name`: what this call is given, of each.
  case path([ChainPart])
  /// What a closure is given by the function it is handed to.
  case parameter(ClosureParameter)
  /// What `.name` is a member of, where the code around it decides: what a function takes there.
  case argument(ClosureParameter)
  /// The same for what it is set to or compared with, and for what the function returns.
  case like(ScannedValue)
  case returned
  /// What a closure given there has to return.
  case yields(ClosureParameter)
  /// The same for `list.map { … }`, where the whole call is known to be something.
  case mapped(ScannedValue, of: ScannedValue, flat: Bool, direct: Bool)
  /// `a ?? b` is what `a` is, or `b` where nothing says that.
  case either(ScannedValue, ScannedValue)
  /// A closure given to a call, by what it returns.
  case closure(ScannedValue)
  /// What a `catch` is given, by everything its `do` tries.
  case thrown([ScannedValue])
}

struct ClosureParameter: Sendable {
  var callee: ScannedValue
  /// The label the closure is given with. Nil for a trailing one.
  var label: String?
  /// Which of the arguments the closure is, where they have no labels.
  var argument: Int?
  /// The labels of all of them, which say what the parameter there is.
  var labels: [String]?
  var index: Int
  /// How many the closure takes: `{ i, x in }` takes a pair apart.
  var count: Int
  /// `onPick = { row in`: the callee isn't called with it, but is it.
  var assigned = false
  /// The call's own first argument: `ForEach(rows) { row in`.
  var first: ScannedValue?
  /// The label identifies system calls that pass values through unchanged.
  var passed: (value: ScannedValue, label: String)?
  /// What else the call is given, for a key path: `T` of `KeyPath<T, Date>` is said there.
  var others: [(label: String, value: ScannedValue)] = []
}

struct ScannedReference: Sendable {
  var from: Int
  /// What it is asked of. Empty for a name on its own.
  var receiver: [ChainPart]
  var name: String
  var role: CodeLinkRole
  var line: Int
  /// Where it is, among the file's tokens.
  var at: Int
  var labels: [String]?
  /// First arguments distinguish overloads with identical labels and help type bare function
  /// references.
  var first: ScannedValue?
  /// And with after that, where it has a label. For `change { … }` what the closure returns.
  var others: [(label: String, value: ScannedValue)] = []
  /// A label in `Foo(name: …)`: the property it sets, when `Foo` has no `init` of its own.
  var sets = false
  /// `rows.count == 3`: compared or asked for more, which a function that isn't called can't be.
  var isValue = false

  /// Mentions follow source order, indexed by call token.
  static func index(at: Int, in all: [ScannedReference]) -> Int? {
    var low = 0, high = all.count
    while low < high {
      let middle = (low + high) / 2
      if all[middle].at < at { low = middle + 1 } else { high = middle }
    }
    return low < all.count && all[low].at == at && (all[low].labels != nil || all[low].first != nil) ? low : nil
  }
}

struct ScriptImport: Sendable {
  var module: String
  /// `default`, `*`, or the exported name. Nil for an import that binds nothing.
  var name: String?
  var local: String?
  var line: Int
}

struct ScriptExport: Sendable {
  /// `*` for everything in `module`.
  var name: String
  /// The name in this file, or in `module` when it is passed on.
  var local: String
  var module: String?
}

infix operator ..<| : RangeFormationPrecedence

/// Unclosed brackets in partial edits can reverse bounds. Treat those ranges as empty.
func ..<| (low: Int, high: Int) -> Range<Int> { low..<max(low, high) }

extension String {
  /// Written like a type. Asked of every word, and `Character` looks up its properties each time.
  var isCapitalized: Bool {
    guard let first = utf8.first else { return false }
    return first < 128 ? first >= 65 && first <= 90 : self.first!.isUppercase
  }
}

/// Shared by both readers: a cursor over tokens that knows which declaration it is in.
struct ScanState {
  /// Who is told what a function returns, when it doesn't say.
  enum Result {
    case symbol(Int)
    case local(symbol: Int, name: String, index: Int)
    /// A closure or a function inside another, which says itself.
    case written(TypeName)
    case nobody
  }
  struct Scope {
    var symbol: Int
    /// Declarations here are members (or the file's own), not a function's locals.
    var declares: Bool
    /// The chain the braces interrupted: `list.map { … }.first`.
    var chain: [ChainPart]?
    var open = -1
    /// Where the first statement starts, past the names a closure is given.
    var body = -1
    /// What a `switch` is on.
    var subject: ScannedValue?
    /// Where the `case` being read ends, and what is declared in it with it.
    var caseEnd: Int?
    var isSwitch = false
    /// What the `.name` a closure returns is a member of.
    var expects: ChainValue?
    /// A closure that hasn't named what it is given: what `$0` is, but for its number.
    var given: ClosureParameter?
    /// Set for a function's body.
    var result: Result?
    /// Where the `(` of the call a closure follows is, for the next closure of the same call.
    var call = -1
    /// The mention of the function that a closure is given to with nothing else: `store.change { … }`.
    var reference: Int?
  }

  let tokens: [CodeToken]
  /// Cache indices past matching brackets to avoid quadratic scans of deeply nested input.
  private let closings: [Int32]
  var i = 0
  /// Where the last call's `(` is, for a closure that follows it.
  var lastOpen = -1
  var file: ScannedFile
  var scopes: [Scope]
  /// Saved at `(` and `[`, restored at the matching close.
  var chains: [(chain: [ChainPart]?, open: Int, labels: [String]?)] = []
  var chain: [ChainPart]?
  /// Where the bodies of the `if`s, `for`s and `switch`es being read open, the innermost last.
  var bodies: [Int] = []
  private var locals = 0
  /// How deep in defaults inside defaults it is.
  var reading = 0
  /// A value whose initializer is being read, and how many brackets were open at its start.
  var initializing: (symbol: Int, scopes: Int, chains: Int)?

  init(text: String, name: String, dialect: CodeLexer.Dialect, jsx: Bool = false) {
    let lines = text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
    self.init(CodeLexer.tokens(text, dialect: dialect, jsx: jsx), name: name, lines: lines)
  }

  init(_ tokens: [CodeToken], name: String, lines: Int) {
    self.tokens = tokens
    var closings = [Int32](repeating: Int32(tokens.count), count: tokens.count)
    var open: [Int] = []
    for (n, token) in tokens.enumerated() {
      closings[n] = Int32(n + 1)
      guard token.kind == .mark else { continue }
      switch token.text {
      case "(", "[", "{":
        closings[n] = Int32(tokens.count)
        open.append(n)
      case ")", "]", "}":
        if let start = open.popLast() { closings[start] = Int32(n + 1) }
      default: break
      }
    }
    self.closings = closings
    file = ScannedFile(
      symbols: [ScannedSymbol(name: name, kind: .file, word: "file", line: 1, endLine: max(1, lines))], lines: lines)
    scopes = [Scope(symbol: 0, declares: true)]
  }

  var owner: Int { initializing?.symbol ?? (scopes.isEmpty ? 0 : scopes[scopes.count - 1].symbol) }
  /// Where the innermost scope opens. By its place, as `scopes.last` copies all there is of it.
  var opened: Int { scopes.isEmpty ? -1 : scopes[scopes.count - 1].open }
  /// Declarations read now belong to a type or the file.
  var declares: Bool { initializing == nil && chains.isEmpty && (scopes.isEmpty || scopes[scopes.count - 1].declares) }

  static let end = CodeToken(kind: .end, text: "", line: 0, startsLine: true, spaced: true)

  func token(_ i: Int) -> CodeToken { i >= 0 && i < tokens.count ? tokens[i] : Self.end }

  /// The index after the bracket matching the one at `i`.
  func closing(_ i: Int) -> Int { i >= 0 && i < closings.count ? Int(closings[i]) : max(i, tokens.count) }

  mutating func end(_ scope: Scope, line: Int) {
    file.symbols[scope.symbol].endLine = max(file.symbols[scope.symbol].endLine, line)
  }

  mutating func enter(_ symbol: Int, declares: Bool = false, at open: Int, result: Result? = nil) {
    scopes.append(.init(symbol: symbol, declares: declares, chain: nil, open: open, result: result))
    chain = nil
    i = open + 1
  }

  func nextComma(_ start: Int, _ end: Int) -> Int {
    var p = start
    while p < end, !token(p).is(",") { p = closing(p) }
    return p
  }

  func stepType(_ p: Int) -> Int {
    token(p).isOpen ? closing(p) : max(p + 1, closingAngle(p))
  }

  func firstReturn(from start: Int, to end: Int) -> Int? {
    var p = start
    let limit = min(end, start + 600)
    while p < limit, !token(p).isWord("return") { p = closing(p) }
    return p < limit ? p + 1 : nil
  }

  /// Cap chains to avoid copying every prefix of a long builder.
  static func extend(_ chain: [ChainPart], _ part: ChainPart) -> [ChainPart] {
    chain.count < 12 ? chain + [part] : [.unknown]
  }

  /// Stands among a call's labels for each closure that comes after its brackets.
  static let trailing = "{"

  /// The labels of a function that is called by whom it is given to: `rows.map(Row.title)`.
  static let byName = ["("]

  static func called(_ chain: [ChainPart], _ value: ChainValue? = nil, labels: [String]? = nil) -> [ChainPart] {
    var chain = chain
    guard let last = chain.indices.last else { return chain }
    chain[last].call = true
    if let value { chain[last].value = value }
    if let labels { chain[last].labels = labels }
    return chain
  }

  /// Calls whose result is what their closure returns, so it is worth reading.
  static let mapping: Set<String> = [
    "map", "flatMap", "compactMap", "mapValues", "withLock", "sync", "assumeIsolated", "Task", "detached", "Result", "withTaskCancellationHandler",
  ]

  /// The end of the innermost block, where what is declared in it stops being visible.
  var blockEnd: Int {
    if !scopes.isEmpty, let end = scopes[scopes.count - 1].caseEnd { return end }
    return opened < 0 ? .max : closing(opened)
  }

  /// The index after `<…>` at `i`, or `i` when it isn't a list of types.
  func closingAngle(_ i: Int) -> Int {
    guard token(i).is("<") else { return i }
    var level = 0
    var p = i
    while p < tokens.count, p < i + 400 {
      let t = tokens[p]
      if t.kind == .mark {
        switch t.text {
        case "<": level += 1
        case ">":
          level -= 1
          if level == 0 { return p + 1 }
        case "(", "[", "{":
          p = closing(p)
          continue
        case ")", "]", "}", ";": return i
        default: break
        }
      }
      p += 1
    }
    return i
  }

  @discardableResult
  mutating func add(_ symbol: ScannedSymbol) -> Int {
    file.symbols.append(symbol)
    return file.symbols.count - 1
  }

  mutating func refer(
    _ name: String, _ receiver: [ChainPart] = [], _ role: CodeLinkRole, at: Int, labels: [String]? = nil, first: ScannedValue? = nil,
    others: [(label: String, value: ScannedValue)] = [], from: Int? = nil, sets: Bool = false
  ) {
    file.references.append(
      ScannedReference(
        from: from ?? owner, receiver: receiver, name: name, role: role, line: token(at).line, at: at, labels: labels, first: first,
        others: others, sets: sets))
  }

  /// Declares a name for the tokens it is visible in.
  @discardableResult
  mutating func local(
    _ name: String, _ visible: Range<Int>, _ value: ScannedValue? = nil, of symbol: Int? = nil, declares: Int? = nil,
    same: Bool = false, isOptional: Bool = false
  ) -> Result {
    guard name != "_", !name.isEmpty, !visible.isEmpty else { return .nobody }
    let owner = symbol ?? self.owner
    file.symbols[owner].locals[name, default: []].append(
      ScannedLocal(id: locals, visible: visible, value: value, symbol: declares, same: same, isOptional: isOptional))
    locals += 1
    return .local(symbol: owner, name: name, index: file.symbols[owner].locals[name]!.count - 1)
  }

  /// Whether the function being read would like to know what it returns.
  var wantsResult: Bool {
    guard let n = scopes.indices.suffix(200).last(where: { scopes[$0].result != nil }) else { return false }
    switch scopes[n].result {
    case .symbol(let symbol): return file.symbols[symbol].type == nil && file.symbols[symbol].origin == nil
    case .local(let symbol, let name, let index): return file.symbols[symbol].locals[name]?[index].value == nil
    default: return false
    }
  }

  /// `return x` in a function that doesn't say what it returns. The first one that says is kept.
  mutating func returned(_ value: ScannedValue?) {
    guard let value, let n = scopes.indices.suffix(200).last(where: { scopes[$0].result != nil }) else { return }
    switch scopes[n].result {
    case .symbol(let symbol): file.symbols[symbol].origin = value
    case .local(let symbol, let name, let index): file.symbols[symbol].locals[name]?[index].value = value
    default: break
    }
  }

  /// Puts every name's declarations in the order they start, for the builder to search.
  mutating func finish() {
    file.locals = locals
    for n in file.symbols.indices {
      for (name, list) in file.symbols[n].locals where list.count > 1 {
        var list = list.sorted { ($0.visible.lowerBound, $0.id) < ($1.visible.lowerBound, $1.id) }
        var open: [Int] = []
        for k in list.indices {
          while let last = open.last, list[last].visible.upperBound <= list[k].visible.lowerBound { open.removeLast() }
          list[k].outer = open.last
          open.append(k)
        }
        file.symbols[n].locals[name] = list
      }
    }
  }

  /// The source of a declaration's first lines, put back together from its tokens.
  func text(_ range: Range<Int>, limit: Int = 240) -> String {
    var out = ""
    for p in range where p < tokens.count {
      let t = tokens[p]
      if t.spaced, !out.isEmpty, !out.hasSuffix("(") { out += " " }
      out += t.kind == .string && t.text.isEmpty ? "…" : t.text
      if out.count > limit { return String(out.prefix(limit)) + "…" }
    }
    return out
  }
}

/// Shared loop, nested expression scan, and bracket-group recovery for both language scanners.
protocol CodeScanner {
  var s: ScanState { get set }
  mutating func next()
  func head(_ p: Int, depth: Int) -> (part: ChainPart, end: Int)?
  func type(_ start: Int, _ limit: Int, depth: Int) -> (type: TypeName?, end: Int)
}

extension CodeScanner {
  var i: Int {
    get { s.i }
    set { s.i = newValue }
  }

  mutating func run() {
    while s.i < s.tokens.count { next() }
    while let scope = s.scopes.popLast(), !s.scopes.isEmpty { s.end(scope, line: s.file.lines) }
    s.finish()
  }

  /// Reads an expression out of turn, as part of a declaration.
  mutating func read(_ range: Range<Int>, as symbol: Int) {
    guard !range.isEmpty, s.reading < 3 else { return }
    let kept = (s.i, s.chain, s.scopes, s.chains, s.bodies, s.initializing, s.lastOpen)
    s.reading += 1
    (s.i, s.chain, s.scopes, s.chains, s.initializing) = (range.lowerBound, nil, [.init(symbol: symbol, declares: false)], [], nil)
    while s.i < range.upperBound { next() }
    s.reading -= 1
    (s.i, s.chain, s.scopes, s.chains, s.bodies, s.initializing, s.lastOpen) = kept
  }

  mutating func closeChain(
    recordOpen: Bool = false, _ onChain: (Self, [ChainPart], Int, [String]?) -> [ChainPart]
  ) {
    let group = s.chains.popLast()
    if recordOpen { s.lastOpen = group?.open ?? -1 }
    if let group, let chain = group.chain {
      s.chain = onChain(self, chain, group.open, group.labels)
    } else {
      s.chain = group.flatMap { head($0.open, depth: 0) }.map { [$0.part] } ?? [.unknown]
    }
  }

  func typeName(_ range: Range<Int>) -> TypeName? { type(range.lowerBound, range.upperBound, depth: 0).type }
}

/// One slot per concurrent work item, each written once by its worker.
final class LockedSlots<Element>: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var all: [Element]
  init(repeating initial: Element, count: Int) { all = Array(repeating: initial, count: count) }
  func set(_ n: Int, _ value: Element) { lock.withLock { all[n] = value } }
}
