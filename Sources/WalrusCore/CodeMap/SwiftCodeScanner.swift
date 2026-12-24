import Foundation

/// Finds a Swift file's declarations and what they mention. Not a compiler: types are followed
/// only where the source writes them down or where they come from a single plain expression.
struct SwiftCodeScanner {
  private var s: ScanState
  private var i = 0

  static func scan(_ text: String, name: String) -> ScannedFile {
    let lines = text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
    var scanner = SwiftCodeScanner(s: ScanState(CodeLexer.tokens(text, dialect: .swift), name: name, lines: lines))
    scanner.run()
    return scanner.s.file
  }

  private init(s: ScanState) { self.s = s }

  private static let typeWords: Set<String> = ["class", "struct", "enum", "actor", "protocol", "extension"]
  private static let keywords: Set<String> = [
    "import", "let", "var", "func", "if", "else", "guard", "return", "switch", "case", "default", "for", "while", "in", "do",
    "try", "catch", "throw", "throws", "rethrows", "class", "struct", "enum", "protocol", "extension", "init", "deinit",
    "self", "super", "static", "private", "fileprivate", "internal", "public", "package", "open", "final", "override",
    "mutating", "nonisolated", "async", "await", "any", "some", "where", "is", "as", "nil", "true", "false", "typealias",
    "associatedtype", "subscript", "defer", "break", "continue", "inout", "lazy", "weak", "unowned", "repeat", "consuming",
    "borrowing", "sending", "indirect", "convenience", "required", "optional", "fallthrough", "Self",
  ]
  private static let continues: Set<String> = [
    ".", "?.", "?", ":", "&&", "||", "??", "+", "-", "*", "/", "==", "!=", "<", ">", "<=", "=", "=>", ",", ")", "]", "|", "&",
  ]

  private mutating func run() {
    while i < s.tokens.count { next() }
    while let scope = s.scopes.popLast(), !s.scopes.isEmpty { end(scope, line: s.file.lines) }
  }

  private mutating func end(_ scope: ScanState.Scope, line: Int) {
    s.file.symbols[scope.symbol].endLine = max(s.file.symbols[scope.symbol].endLine, line)
  }

  private mutating func next() {
    let t = s.token(i)
    if let open = s.initializing, s.scopes.count == open.scopes, s.chains.count == open.chains {
      let ends = t.is("}") || t.is(";")
        || (t.startsLine && !(t.kind == .mark && Self.continues.contains(t.text)) && !s.token(i - 1).is("="))
      if ends {
        s.file.symbols[open.symbol].endLine = s.token(i - 1).line
        s.initializing = nil
      }
    }
    if t.startsLine, !t.is("."), !t.is("?."), !t.is("{") { s.chain = nil }
    switch t.kind {
    case .mark: mark(t)
    case .word: word(t)
    case .string, .number, .tag, .end:
      s.chain = [.unknown]
      i += 1
    }
  }

  // MARK: Marks

  private mutating func mark(_ t: CodeToken) {
    defer { i += 1 }
    switch t.text {
    case "{":
      closureParameters()
      s.scopes.append(.init(symbol: s.owner, declares: false, chain: s.chain))
      s.chain = nil
    case "}":
      guard s.scopes.count > 1, let scope = s.scopes.popLast() else { return }
      // A bracket left open inside a scope can't reach past it.
      end(scope, line: t.line)
      s.chain = scope.chain.map(called) ?? [.unknown]
    case "(":
      s.chains.append(s.chain)
      s.chain = nil
    case ")":
      s.chain = s.chains.popLast().flatMap { $0 }.map(called) ?? [.unknown]
    case "[":
      s.chains.append(s.chain)
      s.chain = nil
    case "]":
      s.chain = s.chains.popLast().flatMap { $0 }.map { parts in
        var parts = parts
        parts[parts.count - 1].element = true
        return parts
      } ?? [.unknown]
    case ".", "?.": break  // The next word asks something of `chain`.
    case "?", "!":
      if t.spaced { s.chain = nil }
    case "@": attribute()
    case "#":
      // #if, #available(…), #Preview: a name of the compiler's.
      if s.token(i + 1).isWord("Preview") { s.file.previews = true }
      if s.token(i + 1).kind == .word { i += 1 }
      s.chain = nil
    default: s.chain = nil
    }
  }

  private func called(_ parts: [ChainPart]) -> [ChainPart] {
    var parts = parts
    if !parts.isEmpty { parts[parts.count - 1].call = true }
    return parts
  }

  private mutating func attribute() {
    guard s.token(i + 1).kind == .word else { return }
    i += 1
  }

  /// `{ a, b in`, `{ [weak self] (a: Foo) -> Bar in`: the names a closure is given.
  private mutating func closureParameters() {
    var p = i + 1
    if s.token(p).is("[") { p = s.closing(p) }
    while s.token(p).is("@") { p += 2 }
    let start = p
    var names: [(String, TypeName?)] = []
    if s.token(p).is("(") {
      let end = s.closing(p)
      names = parameters(p + 1, end - 1).map { ($0.name, $0.type) }
      p = end
    } else {
      while s.token(p).kind == .word, !Self.keywords.contains(s.token(p).text) {
        names.append((s.token(p).text, nil))
        p += 1
        guard s.token(p).is(",") else { break }
        p += 1
      }
    }
    while p < start + 40, !s.token(p).isWord("in") {
      let t = s.token(p)
      guard p > start, t.is("->") || t.isWord("async") || t.isWord("throws") || s.token(p - 1).is("->") else { return }
      p += 1
    }
    guard s.token(p).isWord("in") else { return }
    for (name, type) in names { s.local(name, type) }
  }

  // MARK: Words

  private mutating func word(_ t: CodeToken) {
    let before = s.token(i - 1)
    let member = before.is(".") || before.is("?.")
    if !member {
      switch t.text {
      case "import":
        // `import struct Foo.Bar`
        i += 1
        while i < s.tokens.count, !s.token(i).startsLine { i += 1 }
        return
      case "class" where ["func", "var", "let", "subscript"].contains(s.token(i + 1).text): break
      case _ where Self.typeWords.contains(t.text) && s.token(i + 1).kind == .word: return type(t)
      case "func": return function(t)
      case "init" where s.declares && ["(", "?", "<", "!"].contains(s.token(i + 1).text): return function(t)
      case "subscript" where s.declares: return function(t)
      case "deinit" where s.declares:
        let symbol = s.add(
          ScannedSymbol(name: "deinit", kind: .function, word: "deinit", parent: s.owner, line: t.line, endLine: t.line,
            signature: "deinit", hidden: true))
        return body(of: symbol, at: i + 1)
      case "var", "let": return variable(t)
      case "typealias", "associatedtype":
        let start = i
        let name = s.token(i + 1)
        i += 2
        let symbol = s.add(
          ScannedSymbol(name: name.text, kind: .type, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
            hidden: isHidden(start)))
        let end = typeEnd(i)
        types(i..<|end, role: .holds, from: symbol)
        s.file.symbols[symbol].signature = s.text(start..<|end)
        i = end
        return
      case "case" where s.declares && s.file.symbols[s.owner].kind != .file:
        // An enum's cases: what they carry is the enum's.
        i += 1
        while i < s.tokens.count {
          if s.token(i).is("(") {
            let end = s.closing(i)
            types(i..<|end, role: .holds, from: s.owner)
            i = end
          } else if s.token(i).startsLine, !s.token(i).is(","), !s.token(i - 1).is(",") {
            break
          } else if s.token(i).is("}") {
            break
          } else {
            i += 1
          }
        }
        return
      case "for":
        // `for x in list`, `for (a, b) in list`
        if s.token(i + 1).kind == .word, s.token(i + 2).isWord("in") {
          var origin = expression(i + 3)
          if let n = origin?.count { origin?[n - 1].element = true }
          s.local(s.token(i + 1).text, nil, origin)
          i += 3
          return
        }
        if s.token(i + 1).is("(") {
          let end = s.closing(i + 1)
          if s.token(end).isWord("in") {
            for p in (i + 1)..<|end where s.token(p).kind == .word { s.local(s.token(p).text) }
            i = end + 1
            return
          }
        }
      case "self", "Self", "super":
        s.chain = [ChainPart(name: t.text == "Self" ? "self" : t.text)]
        i += 1
        return
      case _ where Self.keywords.contains(t.text):
        s.chain = nil
        i += 1
        return
      default: break
      }
    }
    // An argument's label, a dictionary's key or a case's: `name:`. A ternary has a space.
    if !member, s.token(i + 1).is(":"), !s.token(i + 1).spaced, before.is("(") || before.is(",") || before.is("[") {
      s.chain = nil
      i += 1
      return
    }
    if member, s.chain == nil {  // `.leading`: a member of a type only the compiler knows.
      i += 1
      s.chain = [.unknown]
      return
    }
    let receiver = member ? s.chain ?? [] : []
    let after = s.token(i + 1)
    let calls = (after.is("(") && !after.startsLine) || (after.is("{") && !after.startsLine && trails())
    let isType = t.text.first?.isUppercase == true
    s.refer(t.text, receiver, isType ? (calls ? .makes : .uses) : calls ? .calls : .uses, line: t.line,
      labels: after.is("(") ? arguments(i + 1) : nil)
    s.chain = ScanState.extend(receiver, t.text)
    i += 1
  }

  /// The labels of the call whose `(` is at `open`.
  private func arguments(_ open: Int) -> [String] {
    var out: [String] = []
    let end = s.closing(open) - 1
    var p = open + 1
    while p < end {
      out.append(s.token(p).kind == .word && s.token(p + 1).is(":") && !s.token(p + 1).spaced ? s.token(p).text : "_")
      while p < end, !s.token(p).is(",") {
        p = ["(", "[", "{"].contains(s.token(p).text) && s.token(p).kind == .mark ? s.closing(p) : p + 1
      }
      p += 1
    }
    return out
  }

  /// `name {` calls with a trailing closure, unless the brace opens an `if`'s or `for`'s body.
  private func trails() -> Bool {
    var p = i
    while p > 0, p > i - 200, !s.token(p).startsLine { p -= 1 }
    let first = s.token(p)
    let heads: Set<String> = ["if", "guard", "while", "for", "switch", "else", "catch", "case"]
    if heads.contains(first.text) || (first.is("}") && heads.contains(s.token(p + 1).text)) { return false }
    // A condition that goes over several lines.
    while p > 0, s.token(p - 1).is(",") || s.token(p - 1).is("&&") || s.token(p - 1).is("||") || ["&&", "||"].contains(s.token(p).text) {
      p -= 1
      while p > 0, !s.token(p).startsLine { p -= 1 }
      if heads.contains(s.token(p).text) { return false }
    }
    return true
  }

  // MARK: Declarations

  private func isHidden(_ at: Int) -> Bool {
    var p = at - 1
    while p >= 0, p > at - 12 {
      let t = s.token(p)
      if t.isWord("private") || t.isWord("fileprivate") { return !s.token(p + 1).is("(") }
      guard t.kind == .word || t.is(")") || t.is("(") || t.is("@") else { return false }
      if s.token(p + 1).startsLine, !s.token(p - 1).is("@"), !t.is(")") { return false }
      p -= 1
    }
    return false
  }

  private func isStatic(_ at: Int) -> Bool {
    (1...6).contains { back in
      let t = s.token(at - back)
      return (t.isWord("static") || t.isWord("class")) && (1..<|back).allSatisfy { s.token(at - $0).kind == .word }
    }
  }

  private mutating func type(_ t: CodeToken) {
    let start = i
    i += 1
    var name = s.token(i).text
    i += 1
    // `extension Outer.Inner`
    while s.token(i).is("."), s.token(i + 1).kind == .word {
      name = s.token(i + 1).text
      i += 2
    }
    i = max(i, s.closingAngle(i))
    let symbol = s.add(
      ScannedSymbol(name: name, kind: t.text == "extension" ? .extension : .type, word: t.text, parent: s.owner, line: t.line,
        endLine: t.line, hidden: isHidden(start)))
    let from = i
    while i < s.tokens.count, !s.token(i).is("{") { i += 1 }
    types(from..<|i, role: .inherits, from: symbol)
    s.file.symbols[symbol].signature = s.text(start..<|i)
    guard i < s.tokens.count else { return }
    s.scopes.append(.init(symbol: symbol, declares: true, chain: nil))
    s.chain = nil
    i += 1
  }

  private mutating func function(_ t: CodeToken) {
    let start = i
    var name = t.text
    i += 1
    if t.text == "func" {
      name = s.token(i).text
      i += 1
      // An operator's name is several marks.
      while s.token(i).kind == .mark, !s.token(i).is("("), !s.token(i).is("<") { i += 1 }
    }
    while s.token(i).is("?") || s.token(i).is("!") { i += 1 }
    let nested = !s.declares
    let symbol: Int
    if nested {
      // A function inside a function is part of it.
      symbol = s.owner
      s.local(name)
    } else {
      symbol = s.add(
        ScannedSymbol(name: name, kind: .function, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
          hidden: isHidden(start), isStatic: isStatic(start) || t.text == "init"))
    }
    i = s.closingAngle(i)
    var given: [(name: String, type: TypeName?)] = []
    if s.token(i).is("(") {
      let end = s.closing(i)
      let list = parameters(i + 1, end - 1)
      if !nested { s.file.symbols[symbol].labels = list.map(\.label) }
      given = list.map { ($0.name, $0.type) }
      types((i + 1)..<|max(i + 1, end - 1), role: .takes, from: symbol, parameters: true)
      i = end
    }
    while s.token(i).isWord("async") || s.token(i).isWord("throws") || s.token(i).isWord("rethrows") {
      i += 1
      if s.token(i - 1).text == "throws", s.token(i).is("(") { i = s.closing(i) }
    }
    if s.token(i).is("->") {
      let end = typeEnd(i + 1)
      types((i + 1)..<|end, role: .returns, from: symbol)
      if !nested { s.file.symbols[symbol].type = typeName((i + 1)..<|end) }
      i = end
    }
    if s.token(i).isWord("where") {
      while i < s.tokens.count, !s.token(i).is("{"), !s.token(i).is("}") {
        i += 1
        if s.token(i).startsLine, !s.token(i).is("{") { break }
      }
    }
    if !nested { s.file.symbols[symbol].signature = s.text(start..<|i) }
    for (name, type) in given where !name.isEmpty {
      s.file.symbols[symbol].locals[name] = ScannedLocal(type: type)
    }
    body(of: symbol, at: i)
  }

  private mutating func body(of symbol: Int, at start: Int) {
    i = start
    guard s.token(i).is("{") else { return }  // A protocol's requirement.
    s.scopes.append(.init(symbol: symbol, declares: false, chain: nil))
    s.chain = nil
    i += 1
  }

  private mutating func variable(_ t: CodeToken) {
    let start = i
    i += 1
    guard s.token(i).kind == .word, !Self.keywords.contains(s.token(i).text) else {
      // `let (a, b) = …`
      if s.token(i).is("(") {
        let end = s.closing(i)
        for p in i..<|end where s.token(p).kind == .word { s.local(s.token(p).text) }
        i = end
      }
      s.chain = nil
      return
    }
    let name = s.token(i).text
    i += 1
    var type: TypeName?
    let member = s.declares
    let symbol = member
      ? s.add(
        ScannedSymbol(name: name, kind: .value, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
          hidden: isHidden(start), isStatic: isStatic(start)))
      : s.owner
    // `@Environment(AppModel.self) private var model` names its type in the attribute.
    if member || s.token(i).is(":") == false { type = environmentType(before: start) }
    if s.token(i).is(":") {
      let end = typeEnd(i + 1)
      type = typeName((i + 1)..<|end)
      types((i + 1)..<|end, role: member ? .holds : .uses, from: symbol)
      i = end
    }
    let origin = s.token(i).is("=") && type == nil ? expression(i + 1) : nil
    guard member else {
      // `if let name {`: the same value, no longer optional.
      let before = s.token(start - 1)
      let shorthand = !s.token(i).is("=") && type == nil && ["if", "guard", "while", ","].contains(before.text)
      if !shorthand { s.local(name, type, origin) }
      return
    }
    s.file.symbols[symbol].type = type
    s.file.symbols[symbol].origin = origin
    s.file.symbols[symbol].signature = s.text(start..<|i)
    if s.token(i).is("=") {
      s.initializing = (symbol, s.scopes.count, s.chains.count)
      s.chain = nil
      i += 1
    } else if s.token(i).is("{") {
      let first = s.token(i + 1).text
      if first != "didSet", first != "willSet" { s.file.symbols[symbol].kind = .function }
      body(of: symbol, at: i)
    }
  }

  private func environmentType(before start: Int) -> TypeName? {
    var p = start - 1
    while p > 0, p > start - 12, !s.token(p).is("@") { p -= 1 }
    guard s.token(p).is("@"), s.token(p + 1).isWord("Environment"), s.token(p + 2).is("("), s.token(p + 4).is("."),
      s.token(p + 5).isWord("self")
    else { return nil }
    return TypeName(name: s.token(p + 3).text)
  }

  // MARK: Types

  private struct Parameter {
    var label: String
    var name: String
    var type: TypeName?
  }

  private func parameters(_ start: Int, _ end: Int) -> [Parameter] {
    var out: [Parameter] = []
    var p = start
    while p < end {
      while s.token(p).is("@") { p += s.token(p + 2).is("(") ? s.closing(p + 2) - p : 2 }
      let label = s.token(p).text
      let name = s.token(p + 1).kind == .word ? s.token(p + 1).text : label
      while p < end, !s.token(p).is(":"), !s.token(p).is(",") { p += 1 }
      let from = p + 1
      while p < end, !s.token(p).is(",") {
        if ["(", "[", "{"].contains(s.token(p).text), s.token(p).kind == .mark { p = s.closing(p) } else {
          p = max(p + 1, s.closingAngle(p))
        }
      }
      var to = from
      while to < p, !s.token(to).is("=") { to += 1 }
      out.append(Parameter(label: label, name: name, type: from < to ? typeName(from..<|to) : nil))
      p += 1
    }
    return out
  }

  /// Where a type that starts at `start` stops.
  private func typeEnd(_ start: Int) -> Int {
    var p = start
    while p < s.tokens.count {
      let t = s.token(p)
      if t.startsLine, p > start, !t.is("->"), !s.token(p - 1).is("->"), !s.token(p - 1).is("&") { return p }
      if t.kind == .mark {
        switch t.text {
        case "(", "[":
          p = s.closing(p)
          continue
        case "<": p = max(p, s.closingAngle(p) - 1)
        case "{", "}", ")", "]", "=", ",", ";": return p
        default: break
        }
      } else if t.isWord("where") || t.isWord("in") {
        return p
      }
      p += 1
    }
    return p
  }

  private mutating func types(_ range: Range<Int>, role: CodeLinkRole, from: Int, parameters: Bool = false) {
    var p = range.lowerBound
    while p < range.upperBound {
      let t = s.token(p)
      let name = t.kind == .word && t.text.first?.isUppercase == true && !s.token(p - 1).is("@")
      if name {
        // `Outer.Inner` is one type: the last.
        if s.token(p + 1).is("."), s.token(p + 2).kind == .word, s.token(p + 2).text.first?.isUppercase == true {
          p += 2
          s.refer(s.token(p).text, [ChainPart(name: s.token(p - 2).text)], role, line: t.line, from: from)
        } else {
          s.refer(t.text, [], role, line: t.line, from: from)
        }
      }
      p += 1
    }
  }

  private func typeName(_ range: Range<Int>, depth: Int = 0) -> TypeName? {
    guard depth < 8 else { return nil }
    var p = range.lowerBound
    while p < range.upperBound, s.token(p).is("@") || ["any", "some", "inout", "borrowing", "consuming", "sending"].contains(s.token(p).text) {
      p += s.token(p).is("@") ? 2 : 1
    }
    let t = s.token(p)
    if t.is("[") {
      // `[Foo]`, and a dictionary holds its values.
      var from = p + 1
      let end = s.closing(p) - 1
      for q in from..<|max(from, end) where s.token(q).is(":") { from = q + 1 }
      return TypeName(element: typeName(from..<|end, depth: depth + 1)?.name)
    }
    if t.is("("), s.token(s.closing(p)).is("?") || s.closing(p) >= range.upperBound {
      let inner = (p + 1)..<|max(p + 1, s.closing(p) - 1)
      return inner.contains { s.token($0).is(",") || s.token($0).is("->") } ? nil : typeName(inner, depth: depth + 1)
    }
    guard t.kind == .word, p < range.upperBound else { return nil }
    if range.contains(where: { s.token($0).is("->") }) { return nil }
    if ["Array", "Set", "ArraySlice", "Dictionary", "AsyncStream"].contains(t.text), s.token(p + 1).is("<") {
      let end = s.closingAngle(p + 1) - 1
      return TypeName(element: s.token(end - 1).text)
    }
    var name = t.text
    while s.token(p + 1).is("."), p + 2 < range.upperBound, s.token(p + 2).kind == .word {
      p += 2
      name = s.token(p).text
    }
    return TypeName(name: name)
  }

  /// The chain an expression at `start` is, when it is nothing more than that.
  private func expression(_ start: Int) -> [ChainPart]? {
    var p = start
    while ["try", "await"].contains(s.token(p).text) || (["?", "!"].contains(s.token(p).text) && s.token(p - 1).isWord("try")) { p += 1 }
    guard s.token(p).kind == .word, !Self.keywords.contains(s.token(p).text) || ["self", "Self"].contains(s.token(p).text)
    else { return nil }
    var parts = [ChainPart(name: s.token(p).text == "Self" ? "self" : s.token(p).text)]
    p += 1
    while true {
      let t = s.token(p)
      if t.is("("), !t.startsLine {
        parts[parts.count - 1].call = true
        p = s.closing(p)
      } else if t.is("["), !t.spaced {
        parts[parts.count - 1].element = true
        p = s.closing(p)
      } else if (t.is("?") || t.is("!")) && !t.spaced {
        p += 1
      } else if t.is(".") || t.is("?."), s.token(p + 1).kind == .word {
        guard parts.count < 12 else { return nil }
        parts.append(ChainPart(name: s.token(p + 1).text))
        p += 2
      } else if t.is("{"), !t.startsLine, parts.count > 1 || parts[0].call {
        // A trailing closure, or the body of the `if` this is in: the chain is the same.
        parts[parts.count - 1].call = parts[parts.count - 1].call || s.token(start - 1).is("=")
        return parts
      } else if t.startsLine || t.is(",") || t.is("{") || t.is("??") || t.isWord("else") || t.is("}") || t.is(";") || t.isWord("where") {
        return parts
      } else {
        return nil
      }
    }
  }
}
