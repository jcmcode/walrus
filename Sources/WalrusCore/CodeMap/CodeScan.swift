import Foundation

/// What a piece of code is, as far as the map tells them apart.
package enum CodeSymbolKind: String, Sendable {
  /// The file itself: code outside any declaration.
  case file
  case type, `extension`, function
  /// Stored state, constants. A computed property is a function.
  case value
}

/// How one piece of code uses another. For a type these are its data flow: who makes it, hands
/// it out, takes it in and keeps it.
package enum CodeLinkRole: String, Sendable, CaseIterable {
  case calls, makes, returns, takes, holds, inherits, uses
}

/// What reading one file on its own finds: its declarations, and names that may be somebody
/// else's. `CodeMapBuilder` works out whose.
struct ScannedFile: Sendable {
  /// The first is the file itself.
  var symbols: [ScannedSymbol]
  var references: [ScannedReference] = []
  var imports: [ScriptImport] = []
  var exports: [ScriptExport] = []
  var lines = 0
  /// How many locals its symbols have between them.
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
  /// A value's type, or what a function returns. For another name of a type, that type; for an
  /// interface, its fields.
  var type: TypeName?
  /// What a value is set to, or a function returns, when its type isn't written.
  var origin: ScannedValue?
  /// Its parameters, whose labels tell Swift overloads apart. Nil when not known.
  var parameters: [ScannedParameter]?
  /// What an enum's cases carry.
  var cases: [String: TypeName] = [:]
  /// Names a function has of its own, which hide the ones outside it. One name can be many
  /// things in one function, each where it is visible, in the order they start.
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
  /// `String...`
  var repeats = false
  /// Can be left out of a call.
  var hasDefault = false
  /// `[Row]?`
  var isOptional = false
}

/// A chain, and where in the file it is read: the same name is something else further on.
struct ScannedValue: Sendable {
  var chain: [ChainPart]
  var at: Int
}

struct ScannedLocal: Sendable {
  /// Numbers a file's locals.
  var id: Int
  /// The tokens it is visible in.
  var visible: Range<Int>
  var value: ScannedValue?
  /// A type declared inside a function.
  var symbol: Int?
  /// What a function declared inside another takes.
  var parameters: [ScannedParameter]?
  /// `T` of a function declared inside another.
  var generics: [String] = []
  /// `guard let name else`: what had the name before, so using it is using that.
  var same = false
  /// Its type is written with a `?`.
  var isOptional = false
  /// The one of the same name around it, by its place in the list. Looking outward hops along
  /// these, past any number of blocks that are over.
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
  /// What a system function hands on just as it is: `.sheet(item: $review) { review in`. With the
  /// label it has there, which says it is the system's function.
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
  /// The labels it is called with.
  var labels: [String]?
  /// What it is called with first, which tells overloads with the same labels apart. With no
  /// labels, what a function given by its name will be.
  var first: ScannedValue?
  /// And with after that, where it has a label. For `change { … }` what the closure returns.
  var others: [(label: String, value: ScannedValue)] = []
  /// A label in `Foo(name: …)`: the property it sets, when `Foo` has no `init` of its own.
  var sets = false
  /// `rows.count == 3`: compared or asked for more, which a function that isn't called can't be.
  var isValue = false

  /// Where the call whose name is the token `at` is among a file's mentions, which are in the
  /// order they are read.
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

/// A range that is empty when its end comes first. In half-written code a bracket may never
/// close, so where something ends can be before where it should have started.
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
    /// Where its `{` is.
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
  /// For each bracket that opens, the index after the one that closes it. Looked up all the
  /// time, so found once: searching from every bracket takes minutes in a file of nothing else.
  private let closings: [Int32]
  var file: ScannedFile
  var scopes: [Scope]
  /// Saved at `(` and `[`, restored at the matching close.
  var chains: [(chain: [ChainPart]?, open: Int, labels: [String]?)] = []
  var chain: [ChainPart]?
  /// Where the bodies of the `if`s, `for`s and `switch`es being read open, the innermost last.
  var bodies: [Int] = []
  private var locals = 0
  /// A value whose initializer is being read, and how many brackets were open at its start.
  var initializing: (symbol: Int, scopes: Int, chains: Int)?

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

  /// `chain` and one more step. A chain nobody would follow that far is given up on, or a long
  /// builder would keep a copy of itself for every call in it.
  static func extend(_ chain: [ChainPart], _ part: ChainPart) -> [ChainPart] {
    chain.count < 12 ? chain + [part] : [.unknown]
  }

  /// Stands among a call's labels for each closure that comes after its brackets.
  static let trailing = "{"

  /// The labels of a function that is called by whom it is given to: `rows.map(Row.title)`.
  static let byName = ["("]

  /// The chain as a call.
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

/// One slot per concurrent work item, each written once by its worker.
final class LockedSlots<Element>: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var all: [Element]
  init(repeating initial: Element, count: Int) { all = Array(repeating: initial, count: count) }
  func set(_ n: Int, _ value: Element) { lock.withLock { all[n] = value } }
}
