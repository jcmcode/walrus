import Foundation

/// Finds a TypeScript or JavaScript file's top-level declarations, its imports and exports, and
/// what each declaration mentions. A name in a module is its own, imported, or built in, so most
/// of what this finds can be placed exactly. Functions inside functions are part of the outer one.
struct ScriptCodeScanner {
  private var s: ScanState
  private var i = 0
  /// Who is told what a function returns, by where its body opens.
  private var results: [Int: ScanState.Result] = [:]
  /// The `=>`s of functions whose parameters are in brackets: the word before is a type.
  private var arrows: Set<Int> = []
  private var lastBody: (range: Range<Int>, depth: Int)?
  /// Words that stand in a type and could be taken for a name.
  private var types: Set<Int> = []
  /// Whether the names being declared are exported: `export const a = 1, b = 2`.
  private var exporting = false
  /// How deep in defaults inside defaults it is.
  private var reading = 0

  static func scan(_ text: String, name: String) -> ScannedFile {
    let lines = text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
    let ext = (name as NSString).pathExtension.lowercased()
    let markup = ext == "svelte" || ext == "vue"
    let tokens = CodeLexer.tokens(text, dialect: markup ? .markup : .script, jsx: ["tsx", "jsx", "js", "mjs", "cjs"].contains(ext))
    var scanner = ScriptCodeScanner(s: ScanState(tokens, name: name, lines: lines))
    scanner.run()
    scanner.s.finish()
    // A component file is what it exports.
    if markup { scanner.s.file.exports.append(ScriptExport(name: "default", local: "", module: nil)) }
    return scanner.s.file
  }

  private init(s: ScanState) { self.s = s }

  private static let keywords: Set<String> = [
    "import", "export", "from", "default", "function", "const", "let", "var", "if", "else", "return", "switch", "case", "for",
    "while", "do", "break", "continue", "try", "catch", "finally", "throw", "new", "class", "extends", "super", "this",
    "async", "await", "yield", "typeof", "instanceof", "in", "of", "void", "delete", "null", "undefined", "true", "false",
    "static", "implements", "readonly", "public", "private", "protected", "abstract", "as", "satisfies", "keyof", "infer",
    "is", "asserts", "declare", "enum", "interface", "string", "number", "boolean", "unknown", "never", "any", "object",
    "symbol", "bigint", "debugger", "with",
  ]
  /// Words that are only sometimes keywords, so they can be names.
  private static let soft: Set<String> = [
    "from", "of", "async", "as", "is", "static", "readonly", "abstract", "declare", "string", "number", "object", "symbol",
    "any", "satisfies", "asserts", "infer", "private", "public", "protected", "default", "unknown", "boolean",
  ]
  /// Soft ones that are nearly always a type where one can stand.
  private static let primitives: Set<String> = ["string", "number", "object", "symbol", "any", "unknown", "boolean"]
  private static let continues: Set<String> = [
    ".", "?.", "?", ":", "&&", "||", "??", "+", "-", "*", "/", "==", "===", "!=", "!==", "<", ">", "<=", "=", "=>", ",", ")",
    "]", "|", "&", "%",
  ]

  private mutating func run() {
    while i < s.tokens.count { next() }
    while let scope = s.scopes.popLast(), !s.scopes.isEmpty { end(scope, line: s.file.lines) }
  }

  private mutating func end(_ scope: ScanState.Scope, line: Int) {
    s.file.symbols[scope.symbol].endLine = max(s.file.symbols[scope.symbol].endLine, line)
  }

  /// Whether the statement at a token goes on from the line before.
  private func continued(_ p: Int) -> Bool {
    let t = s.token(p), before = s.token(p - 1)
    if t.kind == .mark, Self.continues.contains(t.text) { return true }
    if t.isWord("as") || t.isWord("satisfies") || t.isWord("extends") { return true }
    // `Map<string, Foo>` ends a statement as well as `a > b` goes on.
    return before.kind == .mark && Self.continues.contains(before.text) && !before.is(")") && !before.is("]") && !before.is(">")
  }

  private mutating func next() {
    let t = s.token(i)
    if let open = s.initializing, s.scopes.count == open.scopes, s.chains.count == open.chains {
      if t.is("}") || t.is(";") || t.is(",") || (t.startsLine && !continued(i)) {
        s.file.symbols[open.symbol].endLine = max(s.file.symbols[open.symbol].endLine, s.token(i - 1).line)
        s.initializing = nil
        // `const a = 1, b = 2`
        if t.is(","), s.declares, inFile, s.token(i + 1).kind == .word {
          return constant(word: s.file.symbols[open.symbol].word, start: i)
        }
      }
    }
    if t.startsLine, !t.is("."), !t.is("?.") { s.chain = nil }
    switch t.kind {
    case .mark: mark(t)
    case .word: word(t)
    case .tag:
      s.refer(t.text, [], .calls, at: i)
      s.chain = [ChainPart(name: t.text)]
      i += 1
    case .string, .number, .end:
      s.chain = [t.kind == .string ? .typed(.named("string", outer: nil)) : .unknown]
      i += 1
    }
  }

  // MARK: Marks

  private mutating func mark(_ t: CodeToken) {
    defer { i += 1 }
    switch t.text {
    case "{":
      s.scopes.append(.init(symbol: s.owner, declares: false, chain: nil, open: i, result: results.removeValue(forKey: i)))
      s.chain = nil
    case "}":
      guard s.scopes.count > 1, let scope = s.scopes.popLast() else { return }
      end(scope, line: t.line)
      s.chain = [.unknown]
    case "(":
      arrowParameters(i)
      s.chains.append((s.chain, i, nil))
      s.chain = nil
    case ")":
      let call = s.chains.popLast()
      if let call, let chain = call.chain {
        s.chain = ScanState.called(chain, argument(of: chain, at: call.open))
      } else {
        s.chain = call.flatMap { head($0.open) }.map { [$0.part] } ?? [.unknown]
      }
    case "[":
      s.chains.append((t.startsLine ? nil : s.chain, i, nil))
      s.chain = nil
    case "]":
      let list = s.chains.popLast()
      if let chain = list?.chain {
        s.chain = ScanState.extend(chain, .item)
      } else {
        s.chain = list.flatMap { head($0.open) }.map { [$0.part] } ?? [.unknown]
      }
    case ".", "?.": break
    case "@":
      // A decorator: `@Column()` uses Column, and what is in its brackets is read as usual.
      let name = s.token(i + 1)
      if name.kind == .word, !name.spaced {
        s.refer(name.text, [], s.token(i + 2).is("(") ? .calls : .uses, at: i + 1)
        s.chain = [ChainPart(name: name.text)]
        i += 1
        while s.token(i + 1).is("."), s.token(i + 2).kind == .word { i += 2 }
      }
    case "!":
      if t.spaced { s.chain = nil }
    default: s.chain = nil
    }
  }

  /// The names an arrow function takes, when `(` at `p` opens its parameters.
  private mutating func arrowParameters(_ p: Int) {
    let end = s.closing(p)
    guard let arrow = arrow(after: end) else { return }
    arrows.insert(arrow)
    if s.token(end).is(":") { markTypes((end + 1)..<|arrow) }
    var q = p + 1
    while q < end - 1 {
      if s.token(q).is(":") {
        let stop = parameterTypeEnd(q + 1, end - 1)
        markTypes((q + 1)..<|stop)
        q = max(q + 1, stop)
      } else {
        q = s.token(q).is("(") || s.token(q).is("[") || s.token(q).is("{") ? s.closing(q) : q + 1
      }
    }
    let given = given(before: s.token(p - 1).isWord("async") ? p - 1 : p)
    let count = max(1, commas(p + 1, end - 1) + 1)
    let visible = p..<|bodyEnd(arrow + 1)
    for (name, value) in bindings(p + 1, end - 1, { Self.parameter($0, of: count, given, at: p) }) { s.local(name, visible, value) }
    if s.token(arrow + 1).is("{"), results[arrow + 1] == nil { results[arrow + 1] = .nobody }
  }

  private static func parameter(_ n: Int, of count: Int, _ given: ClosureParameter?, at: Int) -> ScannedValue? {
    guard var given else { return nil }
    (given.index, given.count) = (n, count)
    return ScannedValue(chain: [ChainPart(name: "", value: .parameter(given))], at: at)
  }

  private mutating func markTypes(_ range: Range<Int>) {
    for p in range where s.token(p).kind == .word && Self.primitives.contains(s.token(p).text) { types.insert(p) }
  }

  /// `if (e instanceof Refused && e.status)`: what `e` is from there to the end of the `if`.
  private mutating func narrow(_ name: String, to type: String) {
    var end = expressionEnd(i + 1)
    if let open = s.chains.last?.open, s.token(open).is("(") {
      end = s.closing(open)
      if s.token(open - 1).isWord("if") || s.token(open - 1).isWord("while") { end = bodyEnd(end) }
    }
    s.local(name, i..<|end, ScannedValue(chain: [.typed(.named(type, outer: nil))], at: i), same: true)
  }

  /// What the call around `at` hands to a function there.
  private func given(before at: Int) -> ClosureParameter? {
    guard s.chain == nil, let call = s.chains.last, let callee = call.chain, callee.last?.name.isEmpty == false,
      s.token(at - 1).is("(") || s.token(at - 1).is(",")
    else { return nil }
    return ClosureParameter(
      callee: ScannedValue(chain: callee, at: at), label: nil, argument: commas(call.open + 1, at), index: 0, count: 1)
  }

  /// How many commas there are outside any brackets, up to a few.
  private func commas(_ start: Int, _ end: Int) -> Int {
    var n = 0, p = start
    while p < end, n < 20 {
      let t = s.token(p)
      if t.is(","), p < end - 1 || s.token(end).is(",") == false { n += 1 }
      p = t.is("(") || t.is("[") || t.is("{") ? s.closing(p) : p + 1
    }
    return n
  }

  /// Where the body that starts after an arrow stops. In `a => b => c` every body stops where
  /// the first does, so that is looked for once.
  private mutating func bodyEnd(_ start: Int) -> Int {
    if s.token(start).is("{") { return s.closing(start) }
    let depth = s.scopes.count + s.chains.count
    if let last = lastBody, last.depth == depth, last.range.contains(start) { return last.range.upperBound }
    let end = expressionEnd(start)
    lastBody = (start..<|end, depth)
    return end
  }

  private func expressionEnd(_ start: Int) -> Int {
    var p = start
    while p < s.tokens.count, p < start + 600 {
      let t = s.token(p)
      if t.is(",") || t.is(";") || t.is(")") || t.is("}") || t.is("]") { return p }
      if t.startsLine, p > start, !continued(p) { return p }
      p = t.is("(") || t.is("[") || t.is("{") ? s.closing(p) : p + 1
    }
    return p
  }

  /// What a call that maps gets from the function it is given.
  private func argument(of chain: [ChainPart], at open: Int, depth: Int = 0) -> ChainValue? {
    guard ["map", "flatMap", "then", "useMemo", "useState"].contains(chain.last?.name ?? "") else { return nil }
    return value(open + 1, depth: depth + 1).map { .returns($0) }
  }

  /// Where `=>` is, right after `)` or after a return type.
  private func arrow(after end: Int) -> Int? {
    if s.token(end).is("=>") { return end }
    guard s.token(end).is(":") else { return nil }
    var p = end + 1
    while p < min(s.tokens.count, end + 60) {
      let t = s.token(p)
      if t.is("=>") { return p }
      if t.is("(") || t.is("[") || t.is("{") {
        p = s.closing(p)
        continue
      }
      if t.is(")") || t.is("}") || t.is("]") || t.is(";") || t.is("=") || t.is(",") || t.is("?") { return nil }
      p = max(p + 1, s.closingAngle(p))
    }
    return nil
  }

  // MARK: Words

  private var inFile: Bool { s.scopes.count == 1 }
  private var inType: Bool { s.scopes.count > 1 && s.scopes[s.scopes.count - 1].declares }

  private mutating func word(_ t: CodeToken) {
    let before = s.token(i - 1), after = s.token(i + 1)
    let member = before.is(".") || before.is("?.")
    if member { return name(t, receiver: s.chain ?? [.unknown]) }
    if s.declares, inType { return classMember(t) }
    // `key: value`, and a method in an object: names of its own.
    let opens = before.is("{") || before.is(",")
    if opens || before.is("(") || before.is(";"), after.is(":") || (after.is("?") && s.token(i + 2).is(":")) {
      s.chain = nil
      i += 1
      return
    }
    if opens || before.isWord("async") || before.isWord("get") || before.isWord("set"), after.is("("), !s.declares,
      !Self.keywords.contains(t.text) || Self.soft.contains(t.text) {
      let end = s.closing(i + 1)
      if s.token(end).is("{") || (s.token(end).is(":") && !before.is(",") && blockAfterType(end + 1) != nil), !before.isWord("function") {
        let body = s.token(end).is("{") ? end : blockAfterType(end + 1) ?? end
        for (name, value) in bindings(i + 2, end - 1) { s.local(name, i..<|s.closing(body), value) }
        results[body] = .nobody
        s.chain = nil
        i += 1
        return
      }
    }
    switch t.text {
    case "import":
      if after.is("(") { return dynamicImport() }
      if after.is(".") { break }
      if s.scopes.count == 1, s.chains.isEmpty { return importStatement() }
    case "export" where inFile: return exportStatement()
    case "function": return function(start: i)
    case "class" where after.kind == .word && s.declares: return classDeclaration(start: i)
    case "interface" where after.kind == .word && s.declares, "enum" where after.kind == .word && s.declares:
      return typeBlock(start: i)
    case "type" where after.kind == .word && (s.token(i + 2).is("=") || s.token(i + 2).is("<")):
      return alias(start: i)
    case "namespace" where after.kind == .word && s.token(i + 2).is("{"), "module" where after.kind == .word && s.token(i + 2).is("{"):
      i += 2
      return
    case "const" where before.isWord("as"): break
    case "as" where before.kind != .mark || before.is(")") || before.is("]"): markTypes((i + 1)..<|typeEnd(i + 1))
    case "const", "let", "var":
      if s.declares, inFile {
        i += after.isWord("enum") ? 1 : 0
        if after.isWord("enum") { return typeBlock(start: i) }
        return constant(word: t.text, start: i)
      }
      return localVariable()
    case "catch" where after.is("(") && s.token(i + 2).kind == .word:
      s.local(s.token(i + 2).text, i..<|bodyEnd(s.closing(i + 1)))
      i += 3
      return
    case "return" where s.wantsResult: s.returned(value(i + 1))
    case "module" where after.is(".") && s.token(i + 2).isWord("exports") && inFile: return commonExports()
    case "this", "super":
      s.chain = [ChainPart(name: t.text == "this" ? "self" : "super")]
      i += 1
      return
    case "instanceof" where before.kind == .word && !s.token(i - 2).is(".") && after.kind == .word: narrow(before.text, to: after.text)
    default: break
    }
    if Self.keywords.contains(t.text), !Self.soft.contains(t.text) {
      s.chain = nil
      i += 1
      return
    }
    if before.isWord("as") || before.isWord("satisfies") || types.contains(i), Self.keywords.contains(t.text) {  // `as string`
      s.chain = nil
      i += 1
      return
    }
    if after.is("=>"), !arrows.contains(i + 1) {
      s.local(t.text, i..<|bodyEnd(i + 2), Self.parameter(0, of: 1, given(before: before.isWord("async") ? i - 1 : i), at: i))
      if s.token(i + 2).is("{"), results[i + 2] == nil { results[i + 2] = .nobody }
    }
    name(t, receiver: [])
  }

  private mutating func name(_ t: CodeToken, receiver: [ChainPart]) {
    var after = i + 1
    if s.token(after).is("<") { after = s.closingAngle(after) }
    let calls = s.token(after).is("(") || (s.token(after).is("?.") && s.token(after + 1).is("("))
    // `new api.Client(…)`: the word is in front of the whole chain.
    var p = i - 1
    while s.token(p).is("."), s.token(p - 1).kind == .word { p -= 2 }
    s.refer(t.text, receiver, s.token(p).isWord("new") ? .makes : calls ? .calls : .uses, at: i)
    s.chain = ScanState.extend(receiver, ChainPart(name: t.text))
    i += 1
    // Type arguments sit between a name and its call: keep the chain.
    if after > i, calls {
      types(i..<|after, role: .uses, from: s.owner)
      i = after
    }
  }

  // MARK: Modules

  private mutating func importStatement() {
    let line = s.token(i).line
    var p = i + 1
    if s.token(p).isWord("type"), !s.token(p + 1).isWord("from"), !s.token(p + 1).is(",") { p += 1 }
    var bound: [(name: String, local: String)] = []
    while p < s.tokens.count, s.token(p).kind != .string {
      let t = s.token(p)
      if t.is("*"), s.token(p + 1).isWord("as") {
        bound.append(("*", s.token(p + 2).text))
        p += 3
      } else if t.is("{") {
        let end = s.closing(p)
        bound += names((p + 1)..<|(end - 1))
        p = end
      } else if t.kind == .word, !t.isWord("from") {
        bound.append(("default", t.text))
        p += 1
      } else if t.is(";") {
        break
      } else {
        p += 1
      }
    }
    let module = s.token(p).kind == .string ? s.token(p).text : ""
    if bound.isEmpty { s.file.imports.append(ScriptImport(module: module, name: nil, local: nil, line: line)) }
    for (name, local) in bound { s.file.imports.append(ScriptImport(module: module, name: name, local: local, line: line)) }
    i = p + 1
  }

  /// `a, b as c, type D` as (a, a), (b, c), (D, D).
  private func names(_ range: Range<Int>) -> [(name: String, local: String)] {
    var out: [(String, String)] = []
    var p = range.lowerBound
    while p < range.upperBound {
      if s.token(p).isWord("type"), s.token(p + 1).kind == .word, !s.token(p + 1).isWord("as"), p + 1 < range.upperBound { p += 1 }
      if s.token(p).kind == .word {
        let renamed = p + 2 < range.upperBound && (s.token(p + 1).isWord("as") || s.token(p + 1).is(":"))
        out.append((s.token(p).text, s.token(renamed ? p + 2 : p).text))
        p += renamed ? 3 : 1
      }
      while p < range.upperBound, !s.token(p).is(",") { p += 1 }
      p += 1
    }
    return out
  }

  /// `import("./x")`: a link between the files, and what is taken from it can be followed.
  private mutating func dynamicImport() {
    let name = s.token(i + 2)
    if name.kind == .string {
      s.file.imports.append(ScriptImport(module: name.text, name: nil, local: nil, line: s.token(i).line))
      s.chain = [ChainPart(name: "", value: .module(name.text))]
    } else {
      s.chain = [.unknown]
    }
    i += 1
  }

  private mutating func exportStatement() {
    var p = i + 1
    if s.token(p).isWord("type"), s.token(p + 1).is("{") || s.token(p + 1).is("*") { p += 1 }
    if s.token(p).is("*") {
      let alias = s.token(p + 1).isWord("as") ? s.token(p + 2).text : nil
      while p < s.tokens.count, s.token(p).kind != .string { p += 1 }
      s.file.exports.append(ScriptExport(name: alias ?? "*", local: "*", module: s.token(p).text))
      i = p + 1
      return
    }
    if s.token(p).is("{") {
      let end = s.closing(p)
      let list = names((p + 1)..<|(end - 1))
      let module = s.token(end).isWord("from") && s.token(end + 1).kind == .string ? s.token(end + 1).text : nil
      for (name, local) in list { s.file.exports.append(ScriptExport(name: local, local: name, module: module)) }
      i = module == nil ? end : end + 2
      return
    }
    guard s.token(p).isWord("default") else {
      // `export const a`, `export function b`: read next, and visible by its own name.
      i = p
      while ["declare", "async", "abstract"].contains(s.token(p).text) { p += 1 }
      let name = s.token(p).isWord("const") && s.token(p + 1).isWord("enum") ? p + 2 : p + (s.token(p + 1).is("*") ? 2 : 1)
      if s.token(name).kind == .word {
        s.file.exports.append(ScriptExport(name: s.token(name).text, local: s.token(name).text, module: nil))
      } else if s.token(name).is("{") || s.token(name).is("[") {
        for (local, _) in pattern(name) {
          s.file.exports.append(ScriptExport(name: local, local: local, module: nil))
        }
      }
      return
    }
    p += 1
    i = p
    var word = p
    while ["async", "abstract"].contains(s.token(word).text) { word += 1 }
    if s.token(word).isWord("function") || s.token(word).isWord("class") {
      let name = word + (s.token(word + 1).is("*") ? 2 : 1)
      let named = s.token(name).kind == .word && !s.token(name).isWord("extends")
      s.file.exports.append(ScriptExport(name: "default", local: named ? s.token(name).text : "default", module: nil))
    } else if s.token(p).kind == .word, s.token(p + 1).startsLine || s.token(p + 1).is(";") || p + 1 >= s.tokens.count {
      s.file.exports.append(ScriptExport(name: "default", local: s.token(p).text, module: nil))
    } else {
      s.file.exports.append(ScriptExport(name: "default", local: "default", module: nil))
      value(name: "default", word: "export", start: p, at: p)
    }
  }

  private mutating func commonExports() {
    if s.token(i + 3).is("="), s.token(i + 4).is("{") {
      let end = s.closing(i + 4)
      for (name, local) in names((i + 5)..<|(end - 1)) {
        s.file.exports.append(ScriptExport(name: name, local: local, module: nil))
      }
    } else if s.token(i + 3).is("="), s.token(i + 4).kind == .word {
      s.file.exports.append(ScriptExport(name: "default", local: s.token(i + 4).text, module: nil))
    }
    i += 3
  }

  // MARK: Declarations

  private mutating func function(start: Int) {
    var p = start + 1
    if s.token(p).is("*") { p += 1 }
    let named = s.token(p).kind == .word
    let name = named ? s.token(p).text : "default"
    if named { p += 1 }
    let generics = p
    p = s.closingAngle(p)
    guard s.token(p).is("(") else {
      i = p
      return
    }
    let nested = !(s.declares && inFile)
    let symbol: Int
    if nested {
      symbol = s.owner
      let open = s.closing(p)
      let body = s.token(open).is("{") ? open : s.token(open).is(":") ? blockAfterType(open + 1) : nil
      if let body {
        let type = s.token(open).is(":") ? typeName((open + 1)..<|body) : nil
        let told = named
          ? s.local(name, ((s.scopes.last?.open ?? -1) + 1)..<|s.blockEnd, type.map { ScannedValue(chain: [.typed($0)], at: p) }) : .nobody
        results[body] = told
        parameters(p, open, of: symbol, visible: p..<|s.closing(body), nested: true)
      }
    } else {
      symbol = s.add(
        ScannedSymbol(name: name, kind: .function, word: "function", parent: s.owner, line: s.token(start).line,
          endLine: s.token(start).line))
    }
    types(generics..<|p, role: .uses, from: symbol)
    header(symbol, start: start, at: p, nested: nested)
    guard s.token(i).is("{") else { return }  // An overload.
    s.scopes.append(.init(symbol: symbol, declares: false, chain: nil, open: i, result: nested ? results.removeValue(forKey: i) ?? .nobody : .symbol(symbol)))
    s.chain = nil
    i += 1
  }

  /// Reads `(…): T` at `p` into `symbol`, and leaves `i` after it.
  private mutating func header(_ symbol: Int, start: Int, at p: Int, nested: Bool) {
    let end = s.closing(p)
    if !nested { parameters(p, end, of: symbol) }
    i = end
    if s.token(end).is(":") {
      let stop = blockAfterType(end + 1) ?? typeEnd(end + 1)
      types((end + 1)..<|stop, role: .returns, from: symbol)
      if !nested { s.file.symbols[symbol].type = typeName((end + 1)..<|stop) }
      i = stop
    }
    if !nested { s.file.symbols[symbol].signature = s.text(start..<|i) }
  }

  private mutating func parameters(_ p: Int, _ end: Int, of symbol: Int, visible: Range<Int>? = nil, nested: Bool = false) {
    for (name, value) in bindings(p + 1, end - 1) where s.file.symbols[symbol].locals[name]?.last?.symbol == nil || nested {
      s.local(name, visible ?? p..<|Int.max, value, of: symbol)
    }
    if !nested { s.file.symbols[symbol].parameters = listed(p + 1, end - 1) }
    // What stands after a colon at the list's own depth is a type, up to a default or a comma.
    var q = p + 1
    while q < end - 1 {
      let t = s.token(q)
      if t.is(":") {
        let stop = parameterTypeEnd(q + 1, end - 1)
        types((q + 1)..<|stop, role: .takes, from: symbol)
        q = stop
      } else if t.is("=") {
        let stop = expressionEnd(q + 1)
        read((q + 1)..<|min(stop, end - 1), as: symbol)
        q = max(q + 1, stop)
      } else if t.is("{") || t.is("[") {
        q = s.closing(q)
      } else {
        q += 1
      }
    }
  }

  /// Reads an expression out of turn, as part of a declaration.
  private mutating func read(_ range: Range<Int>, as symbol: Int) {
    guard !range.isEmpty, reading < 3 else { return }
    let kept = (i, s.chain, s.scopes, s.chains, s.initializing)
    reading += 1
    (i, s.chain, s.scopes, s.chains, s.initializing) = (range.lowerBound, nil, [.init(symbol: symbol, declares: false)], [], nil)
    while i < range.upperBound { next() }
    reading -= 1
    (i, s.chain, s.scopes, s.chains, s.initializing) = kept
  }

  private func parameterTypeEnd(_ start: Int, _ limit: Int) -> Int {
    var p = start
    while p < limit {
      let t = s.token(p)
      if t.is(",") || t.is("=") { return p }
      if t.is("(") || t.is("[") || t.is("{") { p = s.closing(p) } else { p = max(p + 1, s.closingAngle(p)) }
    }
    return min(p, limit)
  }

  /// The `{` of a body after the return type at `start`, which can itself be `{ … }`.
  private func blockAfterType(_ start: Int) -> Int? {
    var p = start
    var needsType = true
    while p < min(s.tokens.count, start + 300) {
      let t = s.token(p)
      if t.is("{") {
        if !needsType { return p }
        p = s.closing(p)
        needsType = false
        continue
      }
      if t.is(";") || t.is("}") || t.is(")") || t.is("=") { return nil }
      if t.is("=>") || t.is("|") || t.is("&") || t.is(".") {
        needsType = true
        p += 1
        continue
      }
      needsType = ["keyof", "typeof", "is", "asserts", "extends"].contains(t.text)
      if t.is("(") || t.is("[") { p = s.closing(p) } else { p = max(p + 1, s.closingAngle(p)) }
    }
    return nil
  }

  private mutating func classDeclaration(start: Int) {
    let name = s.token(start + 1).text
    let symbol = s.add(
      ScannedSymbol(name: name, kind: .type, word: "class", parent: s.owner, line: s.token(start).line, endLine: s.token(start).line))
    var p = s.closingAngle(start + 2)
    let from = p
    while p < s.tokens.count, !s.token(p).is("{") { p = max(p + 1, s.closingAngle(p)) }
    types(from..<|p, role: .inherits, from: symbol)
    s.file.symbols[symbol].signature = s.text(start..<|p)
    s.scopes.append(.init(symbol: symbol, declares: true, chain: nil, open: p))
    s.chain = nil
    i = p + 1
  }

  private mutating func classMember(_ t: CodeToken) {
    let start = i
    var p = i
    let modifiers: Set<String> = ["public", "private", "protected", "static", "readonly", "abstract", "override", "async", "get", "set", "declare", "accessor"]
    while modifiers.contains(s.token(p).text), s.token(p + 1).kind == .word || s.token(p + 1).is("*") || s.token(p + 1).is("[") { p += 1 }
    if s.token(p).is("*") { p += 1 }
    guard s.token(p).kind == .word else {
      i = max(p, i + 1)
      return
    }
    let isStatic = (start..<|p).contains { s.token($0).isWord("static") }
    let name = s.token(p).text
    p += 1
    if s.token(p).is("?") || s.token(p).is("!") { p += 1 }
    let owner = s.owner
    let line = s.token(start).line
    let open = s.closingAngle(p)
    if s.token(open).is("(") {
      let symbol = s.add(
        ScannedSymbol(name: name, kind: .function, word: "method", parent: owner, line: line, endLine: line, isStatic: isStatic))
      // `constructor(private db: Database)` declares a property.
      if name == "constructor" {
        for q in (open + 1)..<|max(open + 2, s.closing(open)) where modifiers.contains(s.token(q).text) && s.token(q + 1).kind == .word && s.token(q + 2).is(":") {
          let end = parameterTypeEnd(q + 3, s.closing(open) - 1)
          let value = s.add(
            ScannedSymbol(name: s.token(q + 1).text, kind: .value, word: "property", parent: owner, line: s.token(q).line,
              endLine: s.token(q).line, signature: s.text(q..<|end), type: typeName((q + 3)..<|end)))
          types((q + 3)..<|end, role: .holds, from: value)
          s.local(s.token(q + 1).text, open..<|Int.max, of: symbol, declares: value)
        }
      }
      header(symbol, start: start, at: open, nested: false)
      if s.token(i).is("{") {
        s.scopes.append(.init(symbol: symbol, declares: false, chain: nil, open: i, result: .symbol(symbol)))
        s.chain = nil
        i += 1
      }
      return
    }
    var type: TypeName?
    var end = p
    if s.token(p).is(":") {
      end = typeEnd(p + 1)
      type = typeName((p + 1)..<|end)
    }
    value(name: name, word: "property", start: start, at: s.token(end).is("=") ? end + 1 : nil, type: type)
    let symbol = s.file.symbols.count - 1
    s.file.symbols[symbol].isStatic = isStatic
    if end > p { types((p + 1)..<|end, role: .holds, from: symbol) }
    if !s.token(end).is("=") { i = end }
  }

  private mutating func typeBlock(start: Int) {
    let word = s.token(start).text
    let name = s.token(start + 1).text
    let symbol = s.add(
      ScannedSymbol(name: name, kind: .type, word: word, parent: s.owner, line: s.token(start).line, endLine: s.token(start).line))
    var p = s.closingAngle(start + 2)
    let from = p
    while p < s.tokens.count, !s.token(p).is("{") { p += 1 }
    types(from..<|p, role: .inherits, from: symbol)
    s.file.symbols[symbol].signature = s.text(start..<|p)
    let end = s.closing(p)
    if word == "interface" {
      types(p..<|end, role: .holds, from: symbol)
      s.file.symbols[symbol].type = typeName(p..<|end)
    }
    s.file.symbols[symbol].endLine = s.token(end - 1).line
    i = end
  }

  private mutating func alias(start: Int) {
    let name = s.token(start + 1).text
    let top = s.declares && inFile
    let symbol = s.add(
      ScannedSymbol(name: name, kind: .type, word: "type", parent: s.owner, line: s.token(start).line,
        endLine: s.token(start).line, hidden: !top))
    if !top { s.local(name, ((s.scopes.last?.open ?? -1) + 1)..<|s.blockEnd, declares: symbol) }
    let end = typeEnd(s.closingAngle(start + 2) + 1)
    types((start + 2)..<|end, role: .holds, from: symbol)
    s.file.symbols[symbol].type = typeName((s.closingAngle(start + 2) + 1)..<|end)
    s.file.symbols[symbol].signature = s.text(start..<|end)
    s.file.symbols[symbol].endLine = s.token(end - 1).line
    i = end
  }

  /// `const name = …` at the top of a file, at its word or at the comma before another name.
  private mutating func constant(word: String, start: Int) {
    var p = start + 1
    if s.token(start).is(",") {
      if exporting { s.file.exports.append(ScriptExport(name: s.token(p).text, local: s.token(p).text, module: nil)) }
    } else {
      exporting = s.token(start - 1).isWord("export")
    }
    if s.token(p).is("{") || s.token(p).is("[") {
      let end = s.closing(p)
      if s.token(end).is("="), s.token(end + 1).isWord("require"), s.token(end + 3).kind == .string {
        for (name, local) in names((p + 1)..<|(end - 1)) {
          s.file.imports.append(ScriptImport(module: s.token(end + 3).text, name: name, local: local, line: s.token(p).line))
        }
        i = end + 1
        return
      }
      let whole = s.token(end).is("=") ? value(end + 1) : nil
      for (name, value) in pattern(p, whole) {
        s.add(ScannedSymbol(name: name, kind: .value, word: word, parent: s.owner, line: s.token(p).line, endLine: s.token(p).line, origin: value))
      }
      if s.token(p).is("{"), let whole { taken(p, from: whole) }
      i = end
      return
    }
    guard s.token(p).kind == .word else {
      i = p
      return
    }
    let name = s.token(p).text
    p += 1
    if s.token(p).is("="), s.token(p + 1).isWord("require"), s.token(p + 3).kind == .string {
      s.file.imports.append(ScriptImport(module: s.token(p + 3).text, name: "default", local: name, line: s.token(p).line))
      i = p + 5
      return
    }
    var type: TypeName?
    var end = p
    if s.token(p).is(":") {
      end = typeEnd(p + 1)
      type = typeName((p + 1)..<|end)
    }
    value(name: name, word: word, start: start, at: s.token(end).is("=") ? end + 1 : nil, type: type)
    if end > p { types((p + 1)..<|end, role: .holds, from: s.file.symbols.count - 1) }
    if !s.token(end).is("=") { i = end }
  }

  /// Adds a value, or a function when that is what it is set to, and starts on its initializer.
  private mutating func value(name: String, word: String, start: Int, at initial: Int?, type: TypeName? = nil) {
    let line = s.token(start).line
    let symbol = s.add(
      ScannedSymbol(name: name, kind: .value, word: word, parent: s.owner, line: line, endLine: line, type: type))
    guard let initial else {
      s.file.symbols[symbol].signature = s.text(start..<|min(s.tokens.count, start + 12), limit: 80)
      return
    }
    if let open = functionValue(initial) {
      s.file.symbols[symbol].kind = .function
      if s.token(open).is("(") {
        let end = s.closing(open)
        parameters(open, end, of: symbol)
        let body = arrow(after: end) ?? blockAfterType(end + 1) ?? end
        if s.token(end).is(":") {
          types((end + 1)..<|body, role: .returns, from: symbol)
          s.file.symbols[symbol].type = typeName((end + 1)..<|body)
        } else if s.token(body).is("=>"), !s.token(body + 1).is("{") {
          s.file.symbols[symbol].origin = value(body + 1)
        }
        let opens = s.token(body).is("=>") ? body + 1 : body
        if s.token(opens).is("{") { results[opens] = .symbol(symbol) }
        s.file.symbols[symbol].signature = s.text(start..<|body)
        s.initializing = (symbol, s.scopes.count, s.chains.count)
        // Wrapped in a call, `memo((props) => …)`: read the wrapper too, its brackets count.
        if open == initial || s.token(open - 1).isWord("async") || s.token(open - 1).isWord("function") { i = body } else { i = initial }
        s.chain = nil
        return
      }
      s.file.symbols[symbol].signature = s.text(start..<|open)
    } else {
      if type == nil { s.file.symbols[symbol].origin = value(initial) }
      s.file.symbols[symbol].signature = s.text(start..<|min(s.tokens.count, initial + 10), limit: 80)
    }
    s.initializing = (symbol, s.scopes.count, s.chains.count)
    s.chain = nil
    i = initial
  }

  /// Where the parameters are, if the expression at `start` is a function, or a call given one
  /// first: `memo(function X() {…})`, `cache(async () => …)`.
  private func functionValue(_ start: Int, deep: Bool = true) -> Int? {
    var p = start
    if s.token(p).isWord("async") { p += 1 }
    if s.token(p).isWord("function") {
      p += 1
      if s.token(p).is("*") { p += 1 }
      if s.token(p).kind == .word { p += 1 }
      p = s.closingAngle(p)
      return s.token(p).is("(") ? p : nil
    }
    p = s.closingAngle(p)
    if s.token(p).is("(") { return arrow(after: s.closing(p)) != nil ? p : nil }
    guard s.token(p).kind == .word else { return nil }
    if s.token(p + 1).is("=>") { return p }
    guard deep else { return nil }
    p += 1
    while s.token(p).is("."), s.token(p + 1).kind == .word { p += 2 }
    p = s.closingAngle(p)
    return s.token(p).is("(") ? functionValue(p + 1, deep: false) : nil
  }

  /// `const a = b, { c } = d`, `for (const x of list)`
  private mutating func localVariable() {
    var visible = ((s.scopes.last?.open ?? -1) + 1)..<|s.blockEnd
    if s.token(i - 1).is("("), s.token(i - 2).isWord("for") || s.token(i - 2).isWord("await") {
      let body = s.closing(i - 1)
      visible = i..<|(s.token(body).is("{") ? s.closing(body) : expressionEnd(body))
    }
    let first = i + 1
    var p = first
    var go: Int?
    while p < s.tokens.count {
      let start = p
      let isPattern = s.token(p).is("{") || s.token(p).is("[")
      guard isPattern || s.token(p).kind == .word else { break }
      p = isPattern ? s.closing(p) : p + 1
      var type: TypeName?
      if s.token(p).is("!") { p += 1 }
      if s.token(p).is(":") {
        let end = typeEnd(p + 1)
        type = typeName((p + 1)..<|end)
        types((p + 1)..<|end, role: .uses, from: s.owner)
        p = end
      }
      var known = type.map { ScannedValue(chain: [.typed($0)], at: start) }
      var body: Int?
      if s.token(p).is("=") {
        if known == nil { known = value(p + 1) }
        if known == nil, !isPattern { body = functionBody(p + 1) }
      } else if s.token(p).isWord("of"), known == nil {
        known = value(p + 1).map { ScannedValue(chain: ScanState.extend($0.chain, .each), at: $0.at) }
      }
      if isPattern {
        for (name, value) in pattern(start, known) { s.local(name, visible, value) }
        if s.token(start).is("{"), let known { taken(start, from: known) }
      } else {
        let told = s.local(s.token(start).text, visible, known)
        if let body { results[body] = told }
      }
      // The first one's value is read next, and the others' when they are come to.
      if go == nil { go = p }
      guard s.token(p).is("="), !s.token(first - 2).is("(") else { break }
      p = expressionEnd(p + 1)
      guard s.token(p).is(",") else { break }
      p += 1
    }
    i = go ?? first
    s.chain = nil
  }

  /// `const { store, save: s } = this`: each is asked of what is on the right.
  private mutating func taken(_ open: Int, from value: ScannedValue) {
    for p in (open + 1)..<|min(s.closing(open) - 1, open + 200) where s.token(p).kind == .word {
      if s.token(p - 1).is("{") && p - 1 == open || s.token(p - 1).is(","), s.token(p + 1).is(",") || s.token(p + 1).is(":") || s.token(p + 1).is("}") || s.token(p + 1).is("=") {
        s.file.references.append(
          ScannedReference(from: s.owner, receiver: value.chain, name: s.token(p).text, role: .uses, line: s.token(p).line, at: value.at))
      }
    }
  }

  /// Where the body of the function at `start` opens, if it is one with a body in braces.
  private func functionBody(_ start: Int) -> Int? {
    guard let open = functionValue(start, deep: false) else { return nil }
    let end = s.token(open).is("(") ? s.closing(open) : open + 1
    if let arrow = arrow(after: end) { return s.token(arrow + 1).is("{") ? arrow + 1 : nil }
    return s.token(end).is("{") ? end : nil
  }

  // MARK: Types and names

  private func part(_ value: ScannedValue?, _ name: String) -> ScannedValue? {
    value.map { ScannedValue(chain: ScanState.extend($0.chain, ChainPart(name: name)), at: $0.at) }
  }

  /// The names the pattern that opens at `open` binds, each as a part of `value`.
  private func pattern(_ open: Int, _ value: ScannedValue? = nil, depth: Int = 0) -> [(name: String, value: ScannedValue?)] {
    guard depth < 20 else { return [] }
    let end = s.closing(open) - 1
    if s.token(open).is("[") { return bindings(open + 1, end, { part(value, String($0)) }, depth: depth + 1) }
    var out: [(String, ScannedValue?)] = []
    var p = open + 1
    while p < end {
      let t = s.token(p)
      if t.is("..."), s.token(p + 1).kind == .word {
        out.append((s.token(p + 1).text, nil))
      } else if t.kind == .word || t.kind == .string {
        if s.token(p + 1).is(":") {
          let next = s.token(p + 2)
          if next.is("{") || next.is("[") {
            out += pattern(p + 2, part(value, t.text), depth: depth + 1)
          } else if next.kind == .word {
            out.append((next.text, part(value, t.text)))
          }
        } else if t.kind == .word {
          out.append((t.text, part(value, t.text)))
        }
      }
      while p < end, !s.token(p).is(",") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
      p += 1
    }
    return out
  }

  /// The names a parameter list, or a list's pattern, binds. `value` is what is known of each.
  private func bindings(
    _ start: Int, _ end: Int, _ value: (Int) -> ScannedValue? = { _ in nil }, depth: Int = 0
  ) -> [(name: String, value: ScannedValue?)] {
    var out: [(String, ScannedValue?)] = []
    var p = start, n = 0
    while p < end {
      var rest = false
      while p < end, s.token(p).is("...") || (["public", "private", "protected", "readonly"].contains(s.token(p).text) && s.token(p + 1).kind == .word) {
        rest = rest || s.token(p).is("...")
        p += 1
      }
      let first = p
      let isPattern = s.token(p).is("{") || s.token(p).is("[")
      if isPattern { p = s.closing(p) } else if s.token(p).kind == .word { p += 1 }
      if s.token(p).is("?") { p += 1 }
      var known = rest ? nil : value(n)
      if s.token(p).is(":"), p < end {
        let stop = parameterTypeEnd(p + 1, end)
        known = typeName((p + 1)..<|stop).map { ScannedValue(chain: [.typed($0)], at: first) }
        p = stop
      } else if s.token(p).is("="), p < end, known == nil {
        known = self.value(p + 1)
      }
      if isPattern {
        out += pattern(first, known, depth: depth)
      } else if s.token(first).kind == .word {
        out.append((s.token(first).text, known))
      }
      // Past a default value.
      while p < end, !s.token(p).is(",") {
        p = ["(", "[", "{"].contains(s.token(p).text) && s.token(p).kind == .mark ? s.closing(p) : p + 1
      }
      p += 1
      n += 1
    }
    return out
  }

  /// A function's parameters by place, for what it hands to a function it is given.
  private func listed(_ start: Int, _ end: Int) -> [ScannedParameter] {
    var out: [ScannedParameter] = []
    var p = start
    while p < end {
      let name = s.token(p).text
      var colon: Int?
      while p < end, !s.token(p).is(",") {
        if s.token(p).is(":"), colon == nil {
          colon = p
          p = parameterTypeEnd(p + 1, end)
          out.append(ScannedParameter(label: "_", name: name, type: typeName((colon! + 1)..<|p)))
        } else {
          p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1
        }
      }
      if colon == nil { out.append(ScannedParameter(label: "_", name: name)) }
      p += 1
    }
    return out
  }

  private func typeEnd(_ start: Int) -> Int {
    var p = start
    while p < s.tokens.count {
      let t = s.token(p)
      if t.startsLine, p > start, !continued(p) { return p }
      if t.is(";") || t.is(",") || t.is("}") || t.is(")") || t.is("]") || t.is("=") { return p }
      if t.isWord("of"), p > start { return p }
      if t.is("(") || t.is("[") || t.is("{") { p = s.closing(p) } else { p = max(p + 1, s.closingAngle(p)) }
    }
    return p
  }

  private mutating func types(_ range: Range<Int>, role: CodeLinkRole, from: Int) {
    for p in range {
      let t = s.token(p)
      guard t.kind == .word, !Self.keywords.contains(t.text) else { continue }
      // A field's or parameter's own name.
      if s.token(p + 1).is(":") || (s.token(p + 1).is("?") && s.token(p + 2).is(":")) { continue }
      if s.token(p + 1).is("("), t.startsLine || s.token(p - 1).is("{") || s.token(p - 1).is(";") { continue }
      if s.token(p - 1).is(".") {
        guard s.token(p - 2).kind == .word else { continue }
        s.refer(t.text, [ChainPart(name: s.token(p - 2).text)], role, at: p, from: from)
      } else {
        s.refer(t.text, [], role, at: p, from: from)
      }
    }
  }

  private func typeName(_ range: Range<Int>) -> TypeName? { type(range.lowerBound, range.upperBound).type }

  /// The type at `start`, and where it ends. Of `A | null` and `A & B`, the first that is a type.
  private func type(_ start: Int, _ limit: Int, depth: Int = 0) -> (type: TypeName?, end: Int) {
    guard depth < 8 else { return (nil, limit) }
    var found: TypeName?
    var p = start
    while p < limit {
      while p < limit, s.token(p).is("|") || s.token(p).is("&") || s.token(p).isWord("readonly") { p += 1 }
      let one = member(p, limit, depth: depth)
      found = found ?? one.type
      p = max(one.end, p + 1)
      guard p < limit, s.token(p).is("|") || s.token(p).is("&") else { break }
    }
    return (found, min(p, max(start, limit)))
  }

  private func member(_ start: Int, _ limit: Int, depth: Int) -> (type: TypeName?, end: Int) {
    let t = s.token(start)
    var p = start + 1
    var found: TypeName?
    if t.is("{") {
      found = .parts(fields(start, depth: depth + 1))
      p = s.closing(start)
    } else if t.is("[") {
      let end = s.closing(start)
      var parts: [TypeName.Part] = []
      while p < end - 1, parts.count < 12 {
        if s.token(p).kind == .word, s.token(p + 1).is(":") { p += 2 }
        let one = type(p, end - 1, depth: depth + 1)
        parts.append(.init(name: "", type: one.type))
        p = max(p + 1, one.end)
        while p < end - 1, !s.token(p).is(",") { p += 1 }
        p += 1
      }
      (found, p) = (.parts(parts), end)
    } else if t.is("(") {
      let end = s.closing(start)
      if s.token(end).is("=>"), end < limit {
        let result = type(end + 1, limit, depth: depth + 1)
        return (.function(depth < 6 ? listed(p, end - 1).map(\.type) : [], result.type), result.end)
      }
      (found, p) = (type(p, end - 1, depth: depth + 1).type, end)
    } else if t.isWord("typeof") {
      if s.token(p).kind == .word, !s.token(p + 1).is(".") { found = .value(s.token(p).text) }
      p += 1
      while s.token(p).is("."), p < limit { p += 2 }
    } else if t.isWord("keyof") || t.isWord("infer") || t.isWord("unique") || t.isWord("asserts") {
      return (nil, member(p, limit, depth: min(8, depth + 1)).end)
    } else if t.kind == .word {
      if s.token(p).isWord("is") { return (.named("boolean", outer: nil), limit) }
      let end = s.closingAngle(p)
      if end > p {
        let first = depth < 7 ? type(p + 1, end - 1, depth: depth + 1) : (nil, end)
        let second = { s.token(first.1).is(",") && depth < 7 ? type(first.1 + 1, end - 1, depth: depth + 1).type : nil }
        found = Self.generic(t.text, first.0, second)
        p = end
      } else if !["null", "undefined", "void", "never"].contains(t.text) {
        found = .named(t.text, outer: nil)
      }
      while s.token(p).is("."), p + 1 < limit, s.token(p + 1).kind == .word {
        found = .named(s.token(p + 1).text, outer: s.token(p - 1).text)
        p = max(p + 2, s.closingAngle(p + 2))
      }
    }
    while p < limit, s.token(p).is("["), !s.token(p).startsLine {
      found = s.token(p + 1).is("]") ? .list(found) : nil
      p = s.closing(p)
    }
    return (found, p)
  }

  /// What a container holds, and what a wrapper is of.
  private static func generic(_ name: String, _ first: TypeName?, _ second: () -> TypeName?) -> TypeName? {
    switch name {
    case "Array", "ReadonlyArray", "Set", "ReadonlySet", "Iterable", "AsyncIterable", "Generator", "AsyncGenerator", "IterableIterator":
      return .list(first)
    case "Map", "ReadonlyMap", "Record", "WeakMap": return .map(first, second())
    case "Promise", "Readonly", "Partial", "Required", "NonNullable", "Awaited", "Pick", "Omit", "ReturnType", "InstanceType": return first
    case "useRef", "RefObject", "MutableRefObject", "Ref": return .parts([.init(name: "current", type: first)])
    case "useState": return .parts([.init(name: "", type: first)])
    default: return .named(name, outer: nil)
    }
  }

  /// The fields and methods of the object type that opens at `open`.
  private func fields(_ open: Int, depth: Int) -> [TypeName.Part] {
    let end = s.closing(open) - 1
    var out: [TypeName.Part] = []
    var p = open + 1
    while p < end, depth < 8 {
      let start = p
      while s.token(p).isWord("readonly"), s.token(p + 1).kind == .word { p += 1 }
      if s.token(p).kind == .word || s.token(p).kind == .string {
        let name = s.token(p).text
        var q = p + 1
        if s.token(q).is("?") { q += 1 }
        q = s.closingAngle(q)
        if s.token(q).is(":") {
          let one = type(q + 1, end, depth: depth)
          out.append(.init(name: name, type: one.type))
          p = max(q + 1, one.end)
        } else if s.token(q).is("("), s.token(s.closing(q)).is(":") {
          let from = s.closing(q)
          let one = type(from + 1, end, depth: depth)
          out.append(.init(name: name, type: .function(listed(q + 1, from - 1).map(\.type), one.type)))
          p = max(from + 1, one.end)
        }
      }
      // On to the next, after a mark or on another line.
      while p < end, !s.token(p).is(";"), !s.token(p).is(","), p == start || !s.token(p).startsLine || continued(p) {
        p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1
      }
      if s.token(p).is(";") || s.token(p).is(",") { p += 1 }
    }
    return out
  }

  // MARK: Expressions

  /// What the expression at `start` is, when it is a chain that can be followed, or starts with
  /// one that decides: `a ?? b`, `a as B`. A function is what it returns.
  private func value(_ start: Int, depth: Int = 0) -> ScannedValue? {
    guard depth < 5 else { return nil }
    if let open = functionValue(start, deep: false) {
      let end = s.token(open).is("(") ? s.closing(open) : open + 1
      guard let arrow = arrow(after: end) else { return nil }
      if s.token(end).is(":") { return typeName((end + 1)..<|arrow).map { ScannedValue(chain: [.typed($0)], at: open) } }
      guard s.token(arrow + 1).is("{") else { return value(arrow + 1, depth: depth + 1) }
      // Its first `return` outside any other braces.
      let limit = min(s.closing(arrow + 1) - 1, arrow + 600)
      var p = arrow + 2
      while p < limit, !s.token(p).isWord("return") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
      return p < limit ? value(p + 1, depth: depth + 1) : nil
    }
    guard let (chain, p) = expression(start, depth: depth) else { return nil }
    let t = s.token(p)
    if t.isWord("as") {
      if s.token(p + 1).isWord("const") { return ScannedValue(chain: chain, at: start) }
      // `x as unknown as Foo` is what it says last.
      var (found, end) = type(p + 1, typeEnd(p + 1))
      while s.token(end).isWord("as") { (found, end) = type(end + 1, typeEnd(end + 1)) }
      return found.map { ScannedValue(chain: [.typed($0)], at: start) }
    }
    if t.is("?") {
      guard let (chain, q) = expression(p + 1, depth: depth + 1), s.token(q).is(":") else { return nil }
      return ScannedValue(chain: chain, at: p + 1)
    }
    let ends = t.is(";") || t.is(",") || t.is(")") || t.is("??") || t.is("||") || t.is("}") || t.is("]") || t.isWord("satisfies")
      || t.kind == .end || (t.startsLine && !continued(p))
    return ends ? ScannedValue(chain: chain, at: start) : nil
  }

  /// What a chain can start with, and what follows it.
  private func head(_ p: Int, depth: Int = 0) -> (part: ChainPart, end: Int)? {
    guard depth < 5 else { return nil }
    let t = s.token(p)
    if t.kind == .string { return (.typed(.named("string", outer: nil)), p + 1) }
    if t.kind == .word {
      if t.text == "this" { return (ChainPart(name: "self"), p + 1) }
      if t.text == "import", s.token(p + 1).is("("), s.token(p + 2).kind == .string {
        return (ChainPart(name: "", value: .module(s.token(p + 2).text)), s.closing(p + 1))
      }
      return Self.keywords.contains(t.text) && !Self.soft.contains(t.text) ? nil : (ChainPart(name: t.text), p + 1)
    }
    let end = s.closing(p)
    if t.is("{") { return (ChainPart(name: "", value: .object(entries(p, depth: depth + 1))), end) }
    guard t.is("(") || t.is("["), let one = value(p + 1, depth: depth + 1) else { return nil }
    return (ChainPart(name: "", value: t.is("(") ? .of(one) : .items(one)), end)
  }

  /// The names in an object written out, and what each is set to.
  private func entries(_ open: Int, depth: Int) -> [(name: String, value: ScannedValue)] {
    let end = s.closing(open) - 1
    var out: [(String, ScannedValue)] = []
    var p = open + 1
    while p < end, out.count < 60 {
      let t = s.token(p)
      if t.kind == .word || t.kind == .string {
        if s.token(p + 1).is(":") {
          if let one = value(p + 2, depth: depth) { out.append((t.text, one)) }
        } else if t.kind == .word, s.token(p + 1).is(",") || p + 1 == end {
          out.append((t.text, ScannedValue(chain: [ChainPart(name: t.text)], at: p)))
        }
      }
      while p < end, !s.token(p).is(",") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
      p += 1
    }
    return out
  }

  /// The chain at `start` and where it ends.
  private func expression(_ start: Int, depth: Int) -> (chain: [ChainPart], end: Int)? {
    var p = start
    if s.token(p).isWord("await") { p += 1 }
    if s.token(p).isWord("new") { p += 1 }
    guard let first = head(p, depth: depth) else { return nil }
    var parts = [first.part]
    p = first.end
    while parts.count < 13 {
      let t = s.token(p)
      if t.is("(") {
        parts = ScanState.called(parts, argument(of: parts, at: p, depth: depth))
        p = s.closing(p)
      } else if t.is("["), !t.startsLine {
        parts.append(.item)
        p = s.closing(p)
      } else if t.is("!"), !t.spaced {
        p += 1
      } else if t.is("<"), s.closingAngle(p) > p {
        let end = s.closingAngle(p)
        // `new Map<string, Foo>()` and `useRef<Foo>(null)` say what they hold.
        if parts.count == 1, s.token(end).is("("), let held = Self.holds(parts[0].name, type(p - 1, end, depth: 4).type) { parts = [.typed(held)] }
        p = end
      } else if t.is("?."), s.token(p + 1).is("(") || s.token(p + 1).is("[") {
        p += 1
      } else if t.is(".") || t.is("?."), s.token(p + 1).kind == .word {
        parts.append(ChainPart(name: s.token(p + 1).text))
        p += 2
      } else {
        return (parts, p)
      }
    }
    return nil
  }

  private static func holds(_ name: String, _ type: TypeName?) -> TypeName? {
    ["Map", "Set", "WeakMap", "Array", "useRef", "useState"].contains(name) ? type : nil
  }
}
