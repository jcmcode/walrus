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
  /// A value's type, or what a function returns.
  var type: TypeName?
  /// What a value is set to, when its type isn't written.
  var origin: [ChainPart]?
  /// Its parameters' labels, which tell Swift overloads apart. Nil when not known.
  var labels: [String]?
  /// Names a function has of its own, which hide the ones outside it.
  var locals: [String: ScannedLocal] = [:]
  /// Not visible in other files.
  var hidden = false
}

struct ScannedLocal: Sendable {
  var type: TypeName?
  var origin: [ChainPart]?
}

/// The part of a written type that can be followed: `Foo?` is `Foo`, `[Foo]` holds `Foo`.
struct TypeName: Sendable, Equatable {
  var name: String?
  var element: String?
}

/// One step of `model.store.save()`.
struct ChainPart: Sendable, Equatable {
  /// Empty when it isn't a name: a literal, `(a + b)`.
  var name: String
  var call = false
  /// Followed by `[…]`, or bound by a `for` loop: one of what it holds.
  var element = false
  static let unknown = ChainPart(name: "")
}

struct ScannedReference: Sendable {
  var from: Int
  /// What it is asked of. Empty for a name on its own.
  var receiver: [ChainPart]
  var name: String
  var role: CodeLinkRole
  var line: Int
  /// The labels it is called with.
  var labels: [String]?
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

/// Shared by both readers: a cursor over tokens that knows which declaration it is in.
struct ScanState {
  struct Scope {
    var symbol: Int
    /// Declarations here are members (or the file's own), not a function's locals.
    var declares: Bool
    /// The chain the braces interrupted: `list.map { … }.first`.
    var chain: [ChainPart]?
  }

  let tokens: [CodeToken]
  /// For each bracket that opens, the index after the one that closes it. Looked up all the
  /// time, so found once: searching from every bracket takes minutes in a file of nothing else.
  private let closings: [Int32]
  var file: ScannedFile
  var scopes: [Scope]
  /// Saved at `(` and `[`, restored at the matching close.
  var chains: [[ChainPart]?] = []
  var chain: [ChainPart]?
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

  var owner: Int { initializing?.symbol ?? scopes.last?.symbol ?? 0 }
  /// Declarations read now belong to a type or the file.
  var declares: Bool { initializing == nil && chains.isEmpty && (scopes.last?.declares ?? true) }

  mutating func closeScope(line: Int) {
    guard scopes.count > 1, let scope = scopes.popLast() else { return }
    file.symbols[scope.symbol].endLine = max(file.symbols[scope.symbol].endLine, line)
    chain = scope.chain
    finishChain(call: true)
  }

  private mutating func finishChain(call: Bool) {
    guard let last = chain?.indices.last else {
      chain = [.unknown]
      return
    }
    if call { chain?[last].call = true } else { chain?[last].element = true }
  }

  mutating func bracket(_ token: CodeToken) {
    if token.is("(") || token.is("[") {
      chains.append(chain)
      chain = nil
    } else {
      chain = chains.popLast() ?? nil
      finishChain(call: token.is(")"))
    }
  }

  static let end = CodeToken(kind: .end, text: "", line: 0, startsLine: true, spaced: true)

  func token(_ i: Int) -> CodeToken { i >= 0 && i < tokens.count ? tokens[i] : Self.end }

  /// The index after the bracket matching the one at `i`.
  func closing(_ i: Int) -> Int { i >= 0 && i < closings.count ? Int(closings[i]) : max(i, tokens.count) }

  /// `chain` and one more step. A chain nobody would follow that far is given up on, or a long
  /// builder would keep a copy of itself for every call in it.
  static func extend(_ chain: [ChainPart], _ name: String) -> [ChainPart] {
    chain.count < 12 ? chain + [ChainPart(name: name)] : [.unknown]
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
    _ name: String, _ receiver: [ChainPart] = [], _ role: CodeLinkRole, line: Int, labels: [String]? = nil, from: Int? = nil
  ) {
    file.references.append(
      ScannedReference(from: from ?? owner, receiver: receiver, name: name, role: role, line: line, labels: labels))
  }

  mutating func local(_ name: String, _ type: TypeName? = nil, _ origin: [ChainPart]? = nil) {
    guard name != "_", !name.isEmpty else { return }
    let f = owner
    // Two locals with one name in different blocks: keep the one something is known about.
    if type == nil, origin == nil, file.symbols[f].locals[name] != nil { return }
    file.symbols[f].locals[name] = ScannedLocal(type: type, origin: origin)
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
