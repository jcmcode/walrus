import Foundation

/// Finds a TypeScript or JavaScript file's top-level declarations, its imports and exports, and
/// what each declaration mentions. A name in a module is its own, imported, or built in, so most
/// of what this finds can be placed exactly. Functions inside functions are part of the outer one.
struct ScriptCodeScanner {
  private var s: ScanState
  private var i = 0

  static func scan(_ text: String, name: String) -> ScannedFile {
    let lines = text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
    let ext = (name as NSString).pathExtension.lowercased()
    let markup = ext == "svelte" || ext == "vue"
    let tokens = CodeLexer.tokens(text, dialect: markup ? .markup : .script, jsx: ["tsx", "jsx", "js", "mjs", "cjs"].contains(ext))
    var scanner = ScriptCodeScanner(s: ScanState(tokens, name: name, lines: lines))
    scanner.run()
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
    "any", "satisfies", "asserts", "infer", "private", "public", "protected", "default", "unknown",
  ]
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
      s.refer(t.text, [], .calls, line: t.line)
      s.chain = [ChainPart(name: t.text)]
      i += 1
    case .string, .number, .end:
      s.chain = [.unknown]
      i += 1
    }
  }

  // MARK: Marks

  private mutating func mark(_ t: CodeToken) {
    defer { i += 1 }
    switch t.text {
    case "{":
      s.scopes.append(.init(symbol: s.owner, declares: false, chain: nil))
      s.chain = nil
    case "}":
      guard s.scopes.count > 1, let scope = s.scopes.popLast() else { return }
      end(scope, line: t.line)
      s.chain = [.unknown]
    case "(":
      arrowParameters(i)
      s.chains.append(s.chain)
      s.chain = nil
    case ")":
      s.chain =
        s.chains.popLast().flatMap { $0 }.map { parts in
          var parts = parts
          if !parts.isEmpty { parts[parts.count - 1].call = true }
          return parts
        } ?? [.unknown]
    case "[":
      s.chains.append(s.chain)
      s.chain = nil
    case "]":
      s.chain =
        s.chains.popLast().flatMap { $0 }.map { parts in
          var parts = parts
          if !parts.isEmpty { parts[parts.count - 1].element = true }
          return parts
        } ?? [.unknown]
    case ".", "?.": break
    case "@":
      // A decorator: `@Column()` uses Column, and what is in its brackets is read as usual.
      let name = s.token(i + 1)
      if name.kind == .word, !name.spaced {
        s.refer(name.text, [], s.token(i + 2).is("(") ? .calls : .uses, line: name.line)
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
    guard arrow(after: end) != nil else { return }
    for (name, type) in bindings(p + 1, end - 1) { s.local(name, type) }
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
    if opens || before.isWord("async") || before.isWord("get") || before.isWord("set"), after.is("("), !s.declares {
      let end = s.closing(i + 1)
      if s.token(end).is("{") || (s.token(end).is(":") && !before.is(",") && blockAfterType(end + 1) != nil), !before.isWord("function") {
        for (name, type) in bindings(i + 2, end - 1) { s.local(name, type) }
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
    case "const", "let", "var":
      if s.declares, inFile {
        i += after.isWord("enum") ? 1 : 0
        if after.isWord("enum") { return typeBlock(start: i) }
        return constant(word: t.text, start: i)
      }
      return localVariable()
    case "catch" where after.is("("):
      if s.token(i + 2).kind == .word { s.local(s.token(i + 2).text) }
      i += 3
      return
    case "module" where after.is(".") && s.token(i + 2).isWord("exports") && inFile: return commonExports()
    case "this", "super":
      s.chain = [ChainPart(name: t.text == "this" ? "self" : "super")]
      i += 1
      return
    default: break
    }
    if Self.keywords.contains(t.text), !Self.soft.contains(t.text) {
      s.chain = nil
      i += 1
      return
    }
    if before.isWord("as") || before.isWord("satisfies"), Self.keywords.contains(t.text) {  // `as string`
      s.chain = nil
      i += 1
      return
    }
    if after.is("=>") { s.local(t.text) }
    name(t, receiver: [])
  }

  private mutating func name(_ t: CodeToken, receiver: [ChainPart]) {
    var after = i + 1
    if s.token(after).is("<") { after = s.closingAngle(after) }
    let calls = s.token(after).is("(") || (s.token(after).is("?.") && s.token(after + 1).is("("))
    // `new api.Client(…)`: the word is in front of the whole chain.
    var p = i - 1
    while s.token(p).is("."), s.token(p - 1).kind == .word { p -= 2 }
    s.refer(t.text, receiver, s.token(p).isWord("new") ? .makes : calls ? .calls : .uses, line: t.line)
    s.chain = ScanState.extend(receiver, t.text)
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

  /// `import("./x")`, with the names a `const { a } = await import("./x")` takes from it.
  private mutating func dynamicImport() {
    if s.token(i + 2).kind == .string { bind(module: s.token(i + 2).text, at: i) }
    s.chain = [.unknown]
    i += 1
  }

  private mutating func bind(module: String, at: Int) {
    var p = at - 1
    let line = s.token(at).line
    if s.token(p).isWord("await") { p -= 1 }
    if s.token(p).is("=") {
      p -= 1
      if s.token(p).kind == .word {
        s.file.imports.append(ScriptImport(module: module, name: "*", local: s.token(p).text, line: line))
        s.file.symbols[s.owner].locals[s.token(p).text] = nil
        return
      }
      if s.token(p).is("}") {
        var from = p
        while from > 0, !s.token(from).is("{") { from -= 1 }
        guard s.token(from).is("{") else { return }
        for (name, local) in names((from + 1)..<|p) {
          s.file.imports.append(ScriptImport(module: module, name: name, local: local, line: line))
          s.file.symbols[s.owner].locals[local] = nil
        }
        return
      }
    }
    s.file.imports.append(ScriptImport(module: module, name: nil, local: nil, line: line))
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
        for (local, _) in bindings(name, s.closing(name)) {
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
    p = s.closingAngle(p)
    guard s.token(p).is("(") else {
      i = p
      return
    }
    let nested = !(s.declares && inFile)
    let symbol: Int
    if nested {
      symbol = s.owner
      if named { s.local(name) }
    } else {
      symbol = s.add(
        ScannedSymbol(name: name, kind: .function, word: "function", parent: s.owner, line: s.token(start).line,
          endLine: s.token(start).line))
    }
    header(symbol, start: start, at: p, nested: nested)
    guard s.token(i).is("{") else { return }  // An overload.
    s.scopes.append(.init(symbol: symbol, declares: false, chain: nil))
    s.chain = nil
    i += 1
  }

  /// Reads `(…): T` at `p` into `symbol`, and leaves `i` after it.
  private mutating func header(_ symbol: Int, start: Int, at p: Int, nested: Bool) {
    let end = s.closing(p)
    parameters(p, end, of: symbol)
    i = end
    if s.token(end).is(":") {
      let stop = blockAfterType(end + 1) ?? typeEnd(end + 1)
      types((end + 1)..<|stop, role: .returns, from: symbol)
      if !nested { s.file.symbols[symbol].type = typeName((end + 1)..<|stop) }
      i = stop
    }
    if !nested { s.file.symbols[symbol].signature = s.text(start..<|i) }
  }

  private mutating func parameters(_ p: Int, _ end: Int, of symbol: Int) {
    for (name, type) in bindings(p + 1, end - 1) {
      s.file.symbols[symbol].locals[name] = ScannedLocal(type: type)
    }
    // What stands after a colon at the list's own depth is a type, up to a default or a comma.
    var q = p + 1
    while q < end - 1 {
      let t = s.token(q)
      if t.is(":") {
        let stop = parameterTypeEnd(q + 1, end - 1)
        types((q + 1)..<|stop, role: .takes, from: symbol)
        q = stop
      } else if t.is("{") || t.is("[") {
        q = s.closing(q)
      } else {
        q += 1
      }
    }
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
    s.scopes.append(.init(symbol: symbol, declares: true, chain: nil))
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
        }
      }
      header(symbol, start: start, at: open, nested: false)
      if s.token(i).is("{") {
        s.scopes.append(.init(symbol: symbol, declares: false, chain: nil))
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
    if word == "interface" { types(p..<|end, role: .holds, from: symbol) }
    s.file.symbols[symbol].endLine = s.token(end - 1).line
    i = end
  }

  private mutating func alias(start: Int) {
    let symbol = s.add(
      ScannedSymbol(name: s.token(start + 1).text, kind: .type, word: "type", parent: s.owner, line: s.token(start).line,
        endLine: s.token(start).line, hidden: !(s.declares && inFile)))
    let end = typeEnd(s.closingAngle(start + 2) + 1)
    types((start + 2)..<|end, role: .holds, from: symbol)
    s.file.symbols[symbol].signature = s.text(start..<|end)
    s.file.symbols[symbol].endLine = s.token(end - 1).line
    i = end
  }

  /// `const name = …` at the top of a file, at its word or at the comma before another name.
  private mutating func constant(word: String, start: Int) {
    var p = start + 1
    if s.token(p).is("{") || s.token(p).is("[") {
      let end = s.closing(p)
      if s.token(end).is("="), s.token(end + 1).isWord("require"), s.token(end + 3).kind == .string {
        for (name, local) in names((p + 1)..<|(end - 1)) {
          s.file.imports.append(ScriptImport(module: s.token(end + 3).text, name: name, local: local, line: s.token(p).line))
        }
        i = end + 1
        return
      }
      for (name, _) in bindings(p, end) {
        s.add(ScannedSymbol(name: name, kind: .value, word: word, parent: s.owner, line: s.token(p).line, endLine: s.token(p).line))
      }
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
        }
        s.file.symbols[symbol].signature = s.text(start..<|body)
        s.initializing = (symbol, s.scopes.count, s.chains.count)
        // Wrapped in a call, `memo((props) => …)`: read the wrapper too, its brackets count.
        if open == initial || s.token(open - 1).isWord("async") || s.token(open - 1).isWord("function") { i = body } else { i = initial }
        s.chain = nil
        return
      }
      s.file.symbols[symbol].signature = s.text(start..<|open)
    } else {
      if type == nil { s.file.symbols[symbol].origin = expression(initial) }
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

  private mutating func localVariable() {
    let p = i + 1
    if s.token(p).is("{") || s.token(p).is("[") {
      let end = s.closing(p)
      for (name, _) in bindings(p, end) { s.local(name) }
      // `const { store, view: v } = this`: each is a part of what is on the right.
      if s.token(p).is("{"), s.token(end).is("="), let origin = expression(end + 1) {
        for (part, name) in names((p + 1)..<|(end - 1)) where s.file.symbols[s.owner].locals[name] != nil {
          s.local(name, nil, origin + [ChainPart(name: part)])
        }
      }
      i = end
      s.chain = nil
      return
    }
    guard s.token(p).kind == .word else {
      i = p
      return
    }
    let name = s.token(p).text
    var end = p + 1
    var type: TypeName?
    if s.token(end).is(":") {
      end = typeEnd(p + 2)
      type = typeName((p + 2)..<|end)
      types((p + 2)..<|end, role: .uses, from: s.owner)
    }
    var origin = type == nil && s.token(end).is("=") ? expression(end + 1) : nil
    if s.token(end).isWord("of"), type == nil {
      origin = expression(end + 1)
      if let n = origin?.count { origin?[n - 1].element = true }
    }
    s.local(name, type, origin)
    s.chain = nil
    i = end
  }

  // MARK: Types and names

  /// The names a parameter list or a pattern binds, with the type of the plain ones.
  private func bindings(_ start: Int, _ end: Int, depth: Int = 0) -> [(String, TypeName?)] {
    guard depth < 20 else { return [] }
    var out: [(String, TypeName?)] = []
    var p = start
    while p < end {
      let t = s.token(p)
      if t.is("{") || t.is("[") {
        out += bindings(p + 1, s.closing(p) - 1, depth: depth + 1)
        p = s.closing(p)
        if s.token(p).is(":"), p < end { p = parameterTypeEnd(p + 1, end) }
      } else if t.kind == .word {
        while ["public", "private", "protected", "readonly"].contains(s.token(p).text), s.token(p + 1).kind == .word { p += 1 }
        let name = s.token(p).text
        p += 1
        if s.token(p).is("?") { p += 1 }
        if s.token(p).is(":"), p < end {
          let stop = parameterTypeEnd(p + 1, end)
          // In a pattern this renames: `{ a: b }` binds b, `{ a: { b } }` too. In a list it is a type.
          let next = s.token(p + 1)
          if s.token(start - 1).is("{") {
            if next.is("{") || next.is("[") { out += bindings(p + 1, s.closing(p + 1), depth: depth + 1) } else { out.append((next.text, nil)) }
          } else {
            out.append((name, typeName((p + 1)..<|stop)))
          }
          p = stop
        } else {
          out.append((name, nil))
        }
      } else if t.is("...") {
        p += 1
        continue
      }
      // Past a default value.
      while p < end, !s.token(p).is(",") {
        p = ["(", "[", "{"].contains(s.token(p).text) && s.token(p).kind == .mark ? s.closing(p) : p + 1
      }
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
      if s.token(p - 1).is(".") {
        guard s.token(p - 2).kind == .word else { continue }
        s.refer(t.text, [ChainPart(name: s.token(p - 2).text)], role, line: t.line, from: from)
      } else {
        s.refer(t.text, [], role, line: t.line, from: from)
      }
    }
  }

  private func typeName(_ range: Range<Int>, depth: Int = 0) -> TypeName? {
    guard depth < 8, let p = range.first, s.token(p).kind == .word else { return nil }
    let t = s.token(p)
    if s.token(p + 1).is("["), s.token(p + 2).is("]") { return TypeName(element: t.text) }
    if ["Array", "ReadonlyArray", "Set", "Iterable", "AsyncIterable"].contains(t.text), s.token(p + 1).is("<") {
      return TypeName(element: s.token(p + 2).text)
    }
    if ["Promise", "Readonly", "Partial", "Required", "NonNullable", "Awaited"].contains(t.text), s.token(p + 1).is("<") {
      return typeName((p + 2)..<|max(p + 2, s.closingAngle(p + 1) - 1), depth: depth + 1)
    }
    if s.token(p + 1).is("."), s.token(p + 2).kind == .word, range.contains(p + 2) { return TypeName(name: s.token(p + 2).text) }
    return TypeName(name: t.text)
  }

  private func expression(_ start: Int) -> [ChainPart]? {
    var p = start
    if s.token(p).isWord("await") { p += 1 }
    if s.token(p).isWord("new") { p += 1 }
    guard s.token(p).kind == .word, !Self.keywords.contains(s.token(p).text) || s.token(p).isWord("this") else { return nil }
    var parts = [ChainPart(name: s.token(p).isWord("this") ? "self" : s.token(p).text)]
    p += 1
    while true {
      let t = s.token(p)
      if t.is("(") {
        parts[parts.count - 1].call = true
        p = s.closing(p)
      } else if t.is("["), !t.startsLine {
        parts[parts.count - 1].element = true
        p = s.closing(p)
      } else if t.is("!"), !t.spaced {
        p += 1
      } else if t.is("<"), s.closingAngle(p) > p {
        p = s.closingAngle(p)
      } else if t.is(".") || t.is("?."), s.token(p + 1).kind == .word {
        guard parts.count < 12 else { return nil }
        parts.append(ChainPart(name: s.token(p + 1).text))
        p += 2
      } else if t.startsLine || t.is(";") || t.is(",") || t.is(")") || t.is("??") || t.is("}") {
        return parts
      } else {
        return nil
      }
    }
  }
}
