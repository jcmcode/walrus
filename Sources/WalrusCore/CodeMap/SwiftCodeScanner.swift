import Foundation

/// Finds a Swift file's declarations and what they mention. Not a compiler: types are followed
/// only where the source writes them down or where they come from a single plain expression.
struct SwiftCodeScanner {
  private var s: ScanState
  private var i = 0
  /// Where the last call's `(` is, for a closure that follows it.
  private var lastOpen = -1
  /// What the `switch` whose body comes next is on.
  private var subject: ScannedValue?
  /// Where that body opens.
  private var switched = -1
  /// The label of the trailing closure that comes next.
  private var closureLabel: String?
  /// The labels of the call read last, by where it opens.
  private var labels: (open: Int, names: [String])?
  /// What the next value is set to, compared with or stands in for.
  private var against: [ChainPart]?
  /// The same for the last `=`, by where it is.
  private var assigned: (at: Int, chain: [ChainPart]?) = (-1, nil)
  /// What the last `+` adds to, by where it is.
  private var added: (at: Int, chain: [ChainPart]) = (-1, [])
  /// Where a value written as `= if a { .x } else { .y }` ends: its blocks are not the function's.
  private var choosing = -1
  /// What the lists written out that are being read are expected to be, by where they open.
  private var lists: [Int: (whole: ChainValue, depth: Int)] = [:]
  /// What a `catch` is given, by where the word is.
  private var thrown: [Int: ScannedValue] = [:]
  /// Where another name of the same `let` can follow the property declared last.
  private var listed: (at: Int, symbol: Int) = (-1, 0)
  /// This file's own names for `Result`. `CodeMapBuilder` checks that it is Swift's.
  private var results: Set<String> = []
  /// How deep in defaults inside defaults it is.
  private var reading = 0

  static func scan(_ text: String, name: String) -> ScannedFile {
    let lines = text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
    var scanner = SwiftCodeScanner(s: ScanState(CodeLexer.tokens(text, dialect: .swift), name: name, lines: lines))
    // Few files have one, and going over every token of the others costs more than all it is for.
    if text.withCString({ strstr($0, "typealias") != nil && strstr($0, "Result<") != nil }) { scanner.findResults() }
    scanner.run()
    scanner.s.finish()
    return scanner.s.file
  }

  private init(s: ScanState) { self.s = s }

  /// Finds this file's own names for `Result`, which can stand after what uses them.
  private mutating func findResults() {
    for p in s.tokens.indices where s.token(p).isWord("typealias") && s.token(p + 2).is("<") {
      let equals = s.closingAngle(p + 2), named = s.token(equals + 1).isWord("Swift") ? equals + 3 : equals + 1
      if s.token(equals).is("="), s.token(named).isWord("Result"), s.token(named + 1).is("<") { results.insert(s.token(p + 1).text) }
    }
  }

  private static let typeWords: Set<String> = ["class", "struct", "enum", "actor", "protocol", "extension"]
  private static let keywords: Set<String> = [
    "import", "let", "var", "func", "if", "else", "guard", "return", "switch", "case", "default", "for", "while", "in", "do",
    "try", "catch", "throw", "throws", "rethrows", "class", "struct", "enum", "protocol", "extension", "init", "deinit",
    "self", "super", "static", "private", "fileprivate", "internal", "public", "package", "open", "final", "override",
    "mutating", "nonisolated", "async", "await", "any", "some", "where", "is", "as", "nil", "true", "false", "typealias",
    "associatedtype", "subscript", "defer", "break", "continue", "inout", "lazy", "weak", "unowned", "repeat", "consuming",
    "borrowing", "sending", "indirect", "convenience", "required", "optional", "fallthrough", "Self",
  ]
  /// Keywords only in front of a declaration, so they can be names anywhere else.
  private static let soft: Set<String> = [
    "open", "optional", "required", "convenience", "indirect", "consuming", "borrowing", "sending", "lazy", "weak", "unowned",
    "final",
  ]
  private static let continues: Set<String> = [
    ".", "?.", "?", ":", "&&", "||", "??", "+", "-", "*", "/", "==", "!=", "<", ">", "<=", "=", "=>", ",", ")", "]", "|", "&",
  ]

  /// Marks that need something on both sides, so a line that starts or ends with one goes on.
  private static let binary: Set<String> = [
    "&&", "||", "??", "+", "-", "*", "/", "==", "!=", "<", "<=", "=", "?", ":", "|", "&", "===", "!==", "...", "..<",
  ]
  /// Words that can stand inside an expression.
  private static let within: Set<String> = ["self", "Self", "super", "nil", "true", "false", "is", "as", "try", "await", "any", "some"]
  /// Marks an expression can't have outside brackets.
  private static let ends: Set<String> = [")", "]", "}", "{", ",", ";", ":", "="]
  /// Marks that make a condition of what they join.
  private static let conditions: Set<String> = ["==", "!=", "<", ">", "<=", ">=", "&&", "||", "===", "!=="]
  private static let asked: Set<String> = [".", "?.", "==", "!=", "<=", ">=", "+", "-", "*", "/", "&&", "||"]
  /// Calls that hand their closure one of what their first argument holds.
  private static let overFirst: Set<String> = ["ForEach", "List", "Dictionary", "OutlineGroup", "Chart", "Table"]
  /// System functions that hand one of their arguments to their closures, by its label.
  private static let handsOn = [
    "sheet": "item", "popover": "item", "fullScreenCover": "item", "alert": "presenting", "confirmationDialog": "presenting",
    "onChange": "of", "loadTransferable": "type", "dropDestination": "for", "Binding": "get",
    "onPreferenceChange": "_", "overlayPreferenceValue": "_", "backgroundPreferenceValue": "_",
  ]
  private static let maps: Set<String> = ["map", "compactMap", "flatMap"]
  /// The system's types that are asked for what they hold: `Unmanaged<Foo>.fromOpaque(p)`.
  private static let holders: Set<String> = ["Unmanaged", "NSHashTable"]
  /// What comes before a `let` that is a condition's.
  private static let binding: Set<String> = ["if", "guard", "while", ",", "catch"]
  /// Words a block follows that isn't a closure.
  private static let blocks: Set<String> = ["else", "do", "defer", "repeat"]
  private static let accessors: Set<String> = ["get", "set", "didSet", "willSet"]
  private static let text = ChainPart.typed(.named("String", outer: nil))

  private mutating func run() {
    while i < s.tokens.count { next() }
    while let scope = s.scopes.popLast(), !s.scopes.isEmpty { end(scope, line: s.file.lines) }
  }

  /// Whether the word at `p` is part of the language there.
  private func isKeyword(_ p: Int) -> Bool {
    let text = s.token(p).text
    guard Self.keywords.contains(text) else { return false }
    let next = s.token(p + 1)
    guard Self.soft.contains(text) else { return true }
    // `view.open = open`, and a statement on the next line.
    if next.startsLine, s.token(p - 1).kind == .mark, Self.binary.contains(s.token(p - 1).text) { return false }
    return next.is("@") || (next.kind == .word && !next.isWord("else") && !next.isWord("in"))
  }

  private mutating func end(_ scope: ScanState.Scope, line: Int) {
    s.file.symbols[scope.symbol].endLine = max(s.file.symbols[scope.symbol].endLine, line)
  }

  private mutating func next() {
    let t = s.token(i)
    if let open = s.initializing, s.scopes.count == open.scopes, s.chains.count == open.chains {
      let ends = t.is("}") || t.is(";")
        || (t.startsLine && !(t.kind == .mark && Self.continues.contains(t.text)) && !(s.token(i - 1).kind == .mark && Self.binary.contains(s.token(i - 1).text)))
      let another = t.is(",") && s.token(i + 1).kind == .word && (s.token(i + 2).is("=") || s.token(i + 2).is(":"))
      if ends || another {
        s.file.symbols[open.symbol].endLine = s.token(i - 1).line
        s.initializing = nil
      }
      if another { listed = (i, open.symbol) }
    }
    if listed.at == i, t.is(",") { return another() }
    if t.startsLine, !t.is("."), !t.is("?."), !t.is("{"), !(s.token(i - 1).is("}") && s.token(i + 1).is(":")) { s.chain = nil }
    switch t.kind {
    case .mark: mark(t)
    case .word: word(t)
    case .number where s.chain != nil && (s.token(i - 1).is(".") || s.token(i - 1).is("?.")):
      // `$0.1.isBusy`, and `pair.0.1`, whose numbers are read as one.
      for part in t.text.split(separator: ".") { s.chain = ScanState.extend(s.chain ?? [.unknown], ChainPart(name: String(part))) }
      i += 1
    case .string, .number, .tag, .end:
      s.chain = t.inside > 0 ? nil : [t.kind == .string ? Self.text : .unknown]
      i += 1
    }
  }

  // MARK: Marks

  private mutating func mark(_ t: CodeToken) {
    defer { i += 1 }
    switch t.text {
    case "{": brace()
    case "}":
      guard s.scopes.count > 1, let scope = s.scopes.popLast() else { return }
      // A bracket left open inside a scope can't reach past it.
      end(scope, line: t.line)
      lastOpen = scope.call
      guard let chain = scope.chain else {
        s.chain = [.unknown]
        return
      }
      let given = handed(chain, by: scope.open)
      if case .handed(let value) = given, let call = scope.reference, s.file.references.indices.contains(call) {
        s.file.references[call].others.append((ScanState.trailing, value))
      }
      s.chain = ScanState.called(chain, given, labels: chain.last?.labels ?? [ScanState.trailing])
    case "(":
      s.chains.append((s.chain, i, labels?.open == i ? labels?.names : nil))
      s.chain = nil
    case ")":
      let call = s.chains.popLast()
      lastOpen = call?.open ?? -1
      if let chain = call?.chain {
        s.chain = ScanState.called(chain, argument(of: chain, at: lastOpen), labels: call?.labels ?? arguments(lastOpen))
      } else {
        s.chain = call.flatMap { head($0.open) }.map { [$0.part] } ?? [.unknown]
      }
    case "[":
      if let chain = s.chain, !t.spaced {
        s.refer("subscript", chain, .calls, at: i, labels: arguments(i), first: value(argumentStart(i)))
      } else {
        // What `[.a].count` is given to doesn't say what the list is.
        let after = s.token(s.closing(i))
        let depth = (s.chains.last.flatMap { lists[$0.open]?.depth } ?? 0) + 1
        lists[i] = after.is(".") || after.is("?.") || depth > 4 ? nil : expected(at: i).map { ($0, depth) }
        s.chain = nil
      }
      s.chains.append((s.chain, i, nil))
      s.chain = nil
    case "]":
      let list = s.chains.popLast()
      if let chain = list?.chain {
        s.chain = ScanState.extend(chain, item(list?.open ?? i))
      } else {
        s.chain = list.flatMap { head($0.open) }.map { [$0.part] } ?? [.unknown]
      }
    case "\\":
      // `\.name`: asked of what the call it is given to hands on.
      s.chain = s.token(i + 1).is(".") ? path(at: i).map { [ChainPart(name: "", value: .parameter($0))] } ?? [.unknown] : nil
    case ".", "?.": break  // The next word asks something of `chain`.
    case "?", "!":
      if t.spaced { s.chain = nil }
    case "@": attribute()
    case "#":
      // #if, #available(…), #Preview: a name of the compiler's.
      if s.token(i + 1).isWord("Preview") { s.file.previews = true }
      if s.token(i + 1).kind == .word { i += 1 }
      // `canImport(UIKit)` is no call: with one, a file would look like a program of its own.
      if s.token(i).isWord("if") || s.token(i).isWord("elseif") { while s.token(i + 1).kind != .end, !s.token(i + 1).startsLine { i += 1 } }
      s.chain = nil
    case "=", "==", "!=":
      against = s.chain ?? (t.text == "=" ? against : nil)
      if t.text == "=" { assigned = (i, against) }
      s.chain = nil
    case "??":
      if !t.spaced, s.token(i + 1).is(".") { break }  // `a??.b`, of an optional's optional.
      against = s.chain
      s.chain = nil
    case ">":
      // Only after these: `a < b > .c` is written the same.
      if s.token(i + 1).is("."), let name = generic(endingAt: i), Self.holders.contains(s.token(name).text), !s.token(name - 1).is(".") {
        s.chain = type(name, i + 1).type.map { [.typed($0)] }
      } else {
        s.chain = nil
      }
    case "+":
      if let chain = s.chain { added = (i, chain) }
      s.chain = nil
    default: s.chain = nil
    }
  }

  private mutating func attribute() {
    let name = s.token(i + 1)
    guard name.kind == .word else { return }
    i += 1
    if name.text.isCapitalized { s.refer(name.text, [], .uses, at: i) }
    if name.text == "Environment" { s.chain = [ChainPart(name: name.text)] }
  }

  /// One of a list, or with a range several.
  private func item(_ open: Int) -> ChainPart {
    let isRange = ((open + 1)..<|min(s.closing(open) - 1, open + 40)).contains { s.token($0).is("...") || s.token($0).is("..<") }
    return isRange ? ChainPart(name: "prefix") : .item(arguments(open))
  }

  // MARK: Closures

  private mutating func brace() {
    defer { closureLabel = nil }
    let before = s.token(i - 1)
    // `guard … else {` and `do {` are no closures: a `return` in one is the function's.
    let isAwaited = s.bodies.last == i
    let isBody = isAwaited || (before.kind == .word && Self.blocks.contains(before.text) && !s.token(i - 2).is("."))
    while let body = s.bodies.last, body <= i { s.bodies.removeLast() }
    var scope = ScanState.Scope(symbol: s.owner, declares: false, chain: isBody ? nil : s.chain, open: i, call: lastOpen)
    if isBody {
      if isAwaited { (scope.subject, scope.isSwitch, subject) = (subject, switched == i, nil) }
    } else if Self.accessors.contains(s.token(i + 1).text), let open = s.initializing {
      observed(open.symbol, in: i)
    } else {
      var given = given(before: i)
      if given == nil, before.is("="), let against {
        given = ClosureParameter(callee: ScannedValue(chain: against, at: i), index: 0, count: 1, assigned: true)
      } else if given == nil, s.chain == nil, let whole = expected(at: i, depth: 1) {
        // One of a list or tuple written out: `[{ $0.name = "a" }, { $0.size = 1 }]`.
        given = ClosureParameter(callee: ScannedValue(chain: [ChainPart(name: "", value: whole)], at: i), index: 0, count: 1, assigned: true)
      }
      let known = given ?? ClosureParameter(callee: ScannedValue(chain: [.unknown], at: i), index: 0, count: 1)
      let head = closureParameters(known)
      if !head.named { scope.given = known }
      scope.result = head.result.map { .written($0) } ?? .nobody
      scope.body = head.body
      if head.result == nil { scope.expects = yielded(to: known) }
      if before.kind == .word, s.chain?.last?.name == before.text {
        scope.reference = s.file.references.count - 1
      } else if before.is(")"), closureLabel == nil, s.token(lastOpen - 1).kind == .word {
        scope.reference = ScannedReference.index(at: lastOpen - 1, in: s.file.references)
      }
    }
    s.scopes.append(scope)
    s.chain = nil
  }

  /// What the closure that opens here has to return: for `map`, by what its call is.
  private func yielded(to call: ClosureParameter) -> ChainValue? {
    guard let last = call.callee.chain.last, !last.name.isEmpty || call.assigned else { return nil }
    guard Self.maps.contains(last.name), !call.assigned else { return .yields(call) }
    guard call.callee.chain.count > 1, let first = call.callee.chain.first, first.at >= 0, let whole = expected(at: Int(first.at), depth: 1) else { return nil }
    return .mapped(
      ScannedValue(chain: [ChainPart(name: "", value: whole)], at: Int(first.at)),
      of: ScannedValue(chain: Array(call.callee.chain.dropLast()), at: call.callee.at), flat: last.name == "flatMap", direct: last.isDirect)
  }

  /// What the call around `at`, or before it, hands to a closure or key path there.
  private func given(before at: Int, inside: Bool = false) -> ClosureParameter? {
    let before = s.token(at - 1)
    var callee = inside ? nil : s.chain, open = lastOpen, label = closureLabel, argument: Int?, labels: [String]?
    if callee == nil {
      guard let call = around(at), let chain = call.chain, before.is("(") || before.is(",") || before.is(":") else { return nil }
      (callee, open) = (chain, call.open)
      if before.is(":") {
        label = s.token(at - 2).text
      } else {
        var n = 0, p = open + 1
        while p < at, n < 20 {
          if s.token(p).is(",") { n += 1 }
          p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1
        }
        argument = n
        labels = call.labels ?? arguments(call.open)
      }
    }
    guard let callee, let name = callee.last?.name, !name.isEmpty else { return nil }
    return ClosureParameter(
      callee: ScannedValue(chain: callee, at: at), label: label, argument: argument, labels: labels, index: 0, count: 1,
      first: Self.overFirst.contains(name) && open >= 0 && s.token(open).is("(") ? value(argumentStart(open)) : nil,
      passed: passed(by: name, at: open))
  }

  /// The argument a system function hands to its closures, or what it makes of it.
  private func passed(by name: String, at open: Int) -> (value: ScannedValue, label: String)? {
    guard let label = Self.handsOn[name], s.token(open).is("("), s.token(open - 1).isWord(name),
      let start = arguments(open, label: label).first
    else { return nil }
    // `Binding(get: { tint }, set: { … })`
    if label == "get" { return s.token(start).is("{") ? result(ofClosure: start).map { ($0, label) } : nil }
    guard ["type", "for", "_"].contains(label) else { return value(start).map { ($0, label) } }
    // `loadTransferable(type: Foo.self)` gives a `Result` of one, and a preference key what it is of.
    let (type, end) = type(start, s.closing(open) - 1)
    guard let type, end > start, isMetatype(end) else { return nil }
    if label == "for" { return (ScannedValue(chain: [.typed(.list(type))], at: open), label) }
    let chain = label == "type" ? [ChainPart.typed(.result(type, nil))] : [.typed(type), ChainPart(name: "defaultValue")]
    return (ScannedValue(chain: chain, at: open), label)
  }

  /// Where the arguments with this label start. `_` for those without one.
  private func arguments(_ open: Int, label: String) -> [Int] {
    starts(open).filter { $0.label == label }.map(\.start)
  }

  /// The label of each argument, and where what is given starts.
  private func starts(_ open: Int) -> [(label: String, start: Int)] {
    var out: [(String, Int)] = []
    let end = s.closing(open) - 1
    var p = open + 1
    while p < end, out.count < 40 {
      let named = s.token(p).kind == .word && s.token(p + 1).is(":")
      out.append(named ? (s.token(p).text, p + 2) : ("_", p))
      while p < end, !s.token(p).is(",") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
      p += 1
    }
    return out
  }

  /// Whether a type that ends before `end` was given as itself: `Foo.self`, `[Foo].self`.
  private func isMetatype(_ end: Int) -> Bool { s.token(end - 1).isWord("self") || (s.token(end).is(".") && s.token(end + 1).isWord("self")) }

  /// What says of what the key path at `at` is: the call it is given to, or the type it is set to.
  private func path(at: Int) -> ClosureParameter? {
    let before = s.token(at - 1)
    func set(to chain: [ChainPart]) -> ClosureParameter {
      ClosureParameter(callee: ScannedValue(chain: chain, at: at), index: 0, count: 1, assigned: true)
    }
    if before.is("=") { return against.map(set) }
    if before.isWord("return"), case .symbol = s.scopes.last(where: { $0.result != nil })?.result {
      return set(to: [ChainPart(name: "", value: .returned)])
    }
    guard s.chain == nil, let call = s.chains.last else { return nil }
    guard let chain = call.chain else {
      // `let columns: [KeyPath<Row, String>] = [\.name, \.size]`
      guard let whole = lists[call.open]?.whole, before.is("[") || before.is(",") else { return nil }
      return set(to: [ChainPart(name: "", value: whole), .written])
    }
    // `row[keyPath: \.name]` asks the row itself.
    if s.token(call.open).is("[") {
      guard before.is(":"), s.token(at - 2).isWord("keyPath") else { return nil }
      return ClosureParameter(callee: ScannedValue(chain: chain, at: at), label: "[keyPath]", index: 0, count: 1)
    }
    // `rows.sorted(using: KeyPathComparator(\.name))` compares the rows.
    if chain.count == 1, ["KeyPathComparator", "SortDescriptor"].contains(chain[0].name), before.is("(") {
      guard let outer = s.chains.dropLast().last(where: { $0.chain != nil }), outer.open > s.opened, let sorting = outer.chain,
        ["sorted", "sort"].contains(sorting.last?.name), s.token(outer.open + 1).isWord("using")
      else { return nil }
      return ClosureParameter(callee: ScannedValue(chain: sorting, at: at), label: "using", index: 0, count: 1)
    }
    guard var found = given(before: at) else { return nil }
    found.others = starts(call.open).prefix(8).map { label, start in
      let p = s.token(start).is("&") ? start + 1 : start
      return (label, (s.token(p).is("\\") ? nil : value(p)) ?? ScannedValue(chain: [.unknown], at: p))
    }
    return found
  }

  /// What the closure after a call adds to what the call is.
  private func handed(_ chain: [ChainPart], by open: Int, depth: Int = 0) -> ChainValue? {
    guard let name = chain.last?.name, !name.isEmpty, !name.isCapitalized || isMapping(name) else { return nil }
    return result(ofClosure: open, depth: depth).map { isMapping(name) ? .returns($0) : .handed($0) }
  }

  /// Whether a call's result is what its closure returns.
  private func isMapping(_ name: String) -> Bool { ScanState.mapping.contains(name) || results.contains(name) }

  /// The first argument, past its label.
  private func argumentStart(_ open: Int) -> Int {
    s.token(open + 1).kind == .word && s.token(open + 2).is(":") ? open + 3 : open + 1
  }

  /// What a call that maps gets from its argument: a closure, a key path or a function.
  private func argument(of chain: [ChainPart], at open: Int, depth: Int = 0) -> ChainValue? {
    let name = chain.last?.name ?? ""
    var start = argumentStart(open)
    if chain.count == 1, s.token(open).is("("), name == "zip" || name == "Dictionary" {
      let given = name == "zip" ? arguments(open, label: "_") : [start]
      let values = given.prefix(3).map { value($0, depth: depth + 1) ?? ScannedValue(chain: [.unknown], at: $0) }
      return .given(values)
    }
    guard isMapping(name) else {
      // `decode(Foo.self, from: data)` and `first(of: Foo.self)` can be a Foo.
      guard s.token(start).is("[") || s.token(start).text.isCapitalized else { return nil }
      let (type, end) = type(start, s.closing(open) - 1)
      return isMetatype(end) ? type.map { .type($0) } : nil
    }
    // `Task.detached(priority: .utility, operation: { … })`
    if name == "detached" || name == "Task", let operation = arguments(open, label: "operation").first { start = operation }
    if s.token(start).is("{") { return result(ofClosure: start, depth: depth).map { .returns($0) } }
    guard s.token(start).is("\\") else {
      // A function by its name, which is called: by `Result(catching: read)` with nothing.
      let labels = name == "Result" || results.contains(name) ? [] : ScanState.byName
      return value(start, depth: depth + 1).map { one in
        .returns(one.chain.last?.call == false ? ScannedValue(chain: ScanState.called(one.chain, labels: labels), at: one.at) : one)
      }
    }
    var path: [ChainPart] = []
    var p = start + 1
    while p < s.tokens.count, path.count < 12 {
      if s.token(p).is(".") || s.token(p).is("?.") {
        if !s.token(p + 1).isWord("self") { path.append(ChainPart(name: s.token(p + 1).text)) }
        p += 2
      } else if s.token(p).is("?") || s.token(p).is("!") || p == start + 1 {
        p += 1
      } else {
        break
      }
    }
    return .path(path)
  }

  private struct ClosureHead {
    var names: [(name: String, type: TypeName?)] = []
    /// Where its names start, past what it captures.
    var start: Int
    /// After `in`, or after the brace.
    var body: Int
    var named = false
    /// `() -> Foo in`
    var result: TypeName?
  }

  /// `{ a, b in`, `{ [weak self] (a: Foo) -> Bar in`: the names a closure is given.
  private func closureHead(_ open: Int) -> ClosureHead {
    let none = ClosureHead(start: open + 1, body: open + 1)
    var p = open + 1
    while s.token(p).is("@") { p += 2 }
    if s.token(p).is("[") { p = s.closing(p) }
    while s.token(p).is("@") { p += 2 }
    let start = p
    var names: [(String, TypeName?)] = []
    if s.token(p).is("(") {
      let end = s.closing(p)
      names = parameters(p + 1, end - 1).map { ($0.name, $0.type) }
      p = end
    } else {
      while s.token(p).kind == .word, !isKeyword(p) {
        names.append((s.token(p).text.hasPrefix("$") ? String(s.token(p).text.dropFirst()) : s.token(p).text, nil))
        p += 1
        guard s.token(p).is(",") else { break }
        p += 1
      }
    }
    var result: TypeName?
    while p < start + 60 || p == start, !s.token(p).isWord("in") {
      let t = s.token(p)
      guard p > start, t.is("->") || t.isWord("async") || t.isWord("throws") || s.token(p - 1).is("->") else { return none }
      if s.token(p - 1).is("->") {
        let end = max(p + 1, typeEnd(p))
        result = typeName(p..<end)
        p = end
      } else {
        p += 1
      }
    }
    guard s.token(p).isWord("in") else { return none }
    return ClosureHead(names: names, start: start, body: p + 1, named: !names.isEmpty, result: result)
  }

  /// Declares what the closure opening here is given.
  private mutating func closureParameters(_ given: ClosureParameter) -> ClosureHead {
    let head = closureHead(i)
    let inside = head.body..<|s.closing(i)
    var list = i + 1
    while s.token(list).is("@") { list += 2 }
    if s.token(list).is("["), head.body > i + 1 {
      // `[weak self, id = thread.id]`
      for p in (list + 1)..<|min(s.closing(list), list + 60) where s.token(p).is("=") && s.token(p - 1).kind == .word {
        s.local(s.token(p - 1).text, inside, value(p + 1))
      }
    }
    for (n, (name, type)) in head.names.enumerated() {
      var one = given
      (one.index, one.count) = (n, head.names.count)
      let part = type.map { ChainPart.typed($0) } ?? ChainPart(name: "", value: .parameter(one))
      s.local(name, head.start..<|s.closing(i), ScannedValue(chain: [part], at: i))
    }
    return head
  }

  /// `$0`: declared when it is first met, in the closure that names nothing itself.
  private mutating func numbered(_ name: String) {
    guard let index = Int(name.dropFirst()), index < 8,
      let n = s.scopes.indices.suffix(200).last(where: { s.scopes[$0].given != nil }), var given = s.scopes[n].given
    else { return }
    let open = s.scopes[n].open, end = s.closing(open)
    if given.count == 1 {
      // Counted once, and then every number is declared at once.
      var p = open + 1
      while p < min(end, open + 3000), !s.token(p).isWord("$1") { p = s.token(p).is("{") ? s.closing(p) : p + 1 }
      given.count = s.token(p).isWord("$1") ? 2 : -1
      s.scopes[n].given = given
      for k in 0..<max(1, given.count) {
        var one = given
        (one.index, one.count) = (k, max(1, given.count))
        s.local("$\(k)", (open + 1)..<|end, ScannedValue(chain: [ChainPart(name: "", value: .parameter(one))], at: open))
      }
    }
  }

  /// What a closure of one expression returns.
  private func result(ofClosure open: Int, depth: Int = 0) -> ScannedValue? {
    guard depth < 6 else { return nil }
    let end = s.closing(open) - 1
    let head = closureHead(open)
    if let result = head.result { return ScannedValue(chain: [.typed(result)], at: open) }
    var p = head.body
    if s.token(p).isWord("if"), let open = bodyOpen(p + 1), s.token(s.closing(open)).isWord("else") {
      // `{ if case .part(let part) = $0 { part } else { nil } }`
      let other = s.closing(open) + 1
      if let found = value(open + 1, depth: depth + 1, upTo: s.closing(open) - 1) { return found }
      return s.token(other).is("{") ? value(other + 1, depth: depth + 1, upTo: s.closing(other) - 1) : nil
    }
    if !s.token(p).isWord("return"), let found = value(p, depth: depth + 1, upTo: end) { return found }
    // Several statements: the first `return` that is the closure's own.
    let limit = min(end, p + 600)
    while p < limit, !s.token(p).isWord("return") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
    return p < limit ? value(p + 1, depth: depth + 1) : nil
  }

  /// `oldValue` and `newValue` are what the property is.
  private mutating func observed(_ symbol: Int, in open: Int) {
    let own = ScannedValue(chain: [ChainPart(name: s.file.symbols[symbol].name)], at: open)
    for name in ["oldValue", "newValue"] { s.local(name, open..<|s.closing(open), own, of: symbol) }
  }

  // MARK: Words

  private mutating func word(_ t: CodeToken) {
    let before = s.token(i - 1)
    let member = before.kind == .mark && (before.text == "." || before.text == "?.")
    // An argument's label or a case's: `name:`. A ternary has a space, and a dictionary's key is a value.
    if !member, s.token(i + 1).is(":"), !s.token(i + 1).spaced, before.is("(") || before.is(",") || before.is("["), !isEntry {
      if var callee = s.chains.last?.chain, callee.count < 5, callee.last?.name.isCapitalized == true || callee.last?.name == "init" {
        if callee.last?.name == "init" { callee.removeLast() }
        s.refer(t.text, callee, .uses, at: i, sets: true)
      }
      s.chain = nil
      i += 1
      return
    }
    // `} label: {`: another closure for the same call.
    if before.is("}"), s.token(i + 1).is(":"), s.token(i + 2).is("{"), s.chain?.last?.call == true {
      closureLabel = t.text
      i += 2
      return
    }
    if !member {
      switch t.text {
      case "set" where before.is("(") && s.token(i + 1).is(")") && s.token(i - 2).kind == .word && Self.keywords.contains(s.token(i - 2).text):
        i += 1  // `private(set)`
        return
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
        return body(of: symbol, at: i + 1, result: .symbol(symbol))
      case "var", "let": return variable(t)
      case "typealias", "associatedtype":
        let start = i
        let name = s.token(i + 1)
        i += 2
        let symbol = s.add(
          ScannedSymbol(name: name.text, kind: .type, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
            hidden: isHidden(start)))
        // `<T: Foo>` of its own comes first.
        let angle = s.closingAngle(i)
        types(i..<|angle, role: .holds, from: symbol)
        i = angle
        let end = typeEnd(s.token(i).is("=") ? i + 1 : i)
        types(i..<|end, role: .holds, from: symbol)
        if s.token(i).is("=") { s.file.symbols[symbol].type = typeName((i + 1)..<|end) }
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
            s.file.symbols[s.owner].cases[s.token(i - 1).text] = .parts(
              parameters(i + 1, end - 1).map { .init(name: $0.label, type: $0.type) })
            i = end
          } else if s.token(i).startsLine, !s.token(i).is(","), !s.token(i - 1).is(",") {
            break
          } else if s.token(i).is("}") {
            break
          } else {
            if s.token(i).kind == .word, s.token(i - 1).isWord("case") || s.token(i - 1).is(",") { s.file.symbols[s.owner].cases[s.token(i).text] = .parts([]) }
            i += 1
          }
        }
        return
      case "case": return matched()
      case "default" where s.scopes.last?.isSwitch == true && s.token(i + 1).is(":"):
        _ = caseEnd(after: i + 1)
        s.chain = nil
        i += 1
        return
      case "for": return loop()
      case "if", "while", "switch", "catch":
        let body = bodyOpen(i + 1)
        if let body {
          s.bodies.append(body)
          if before.is("="), t.text == "if" || t.text == "switch" {
            choosing = s.closing(body)
            while s.token(choosing).isWord("else"), let next = bodyOpen(choosing + (s.token(choosing + 1).isWord("if") ? 2 : 1)) { choosing = s.closing(next) }
          }
          if t.text == "switch" { (subject, switched) = (value(i + 1), body) }
          let error = t.text == "catch" ? thrown[i] : nil
          if let error { thrown[s.closing(body)] = error }
          if t.text == "catch", body == i + 1 { s.local("error", body..<|s.closing(body), error) }
        }
        s.chain = nil
        i += 1
        return
      case _ where Self.accessors.contains(t.text) && after(i).is("{"):
        s.bodies.append(i + 1)
        s.chain = nil
        i += 1
        return
      case "do" where s.token(i + 1).isWord("throws") && s.token(i + 2).is("("):
        let body = s.closing(i + 2)
        if s.token(body).is("{") { thrown[s.closing(body)] = typeName((i + 3)..<|(body - 1)).map { ScannedValue(chain: [.typed($0)], at: i) } }
        s.chain = nil
        i += 1
        return
      case "do" where s.token(i + 1).is("{") && s.token(s.closing(i + 1)).isWord("catch"):
        thrown[s.closing(i + 1)] = tried((i + 2)..<|(s.closing(i + 1) - 1))
        s.chain = nil
        i += 1
        return
      case "self", "Self", "super":
        s.chain = [ChainPart(name: t.text, at: Int32(truncatingIfNeeded: i))]
        i += 1
        return
      case _ where isKeyword(i):
        s.chain = nil
        i += 1
        return
      default: break
      }
    }
    if member, s.chain == nil {  // `.leading`: a member of a type the code around it decides.
      s.chain = [ChainPart(name: "", value: expected(at: i - 1) ?? .like(ScannedValue(chain: [.unknown], at: i)))]
    }
    var name = t.text
    if name.hasPrefix("$"), name.count > 1 {
      // `$0`, and `$text`, which is about `text`.
      if name.dropFirst().first?.isNumber == true { numbered(name) } else { name.removeFirst() }
    }
    let receiver = member ? s.chain ?? [] : []
    let after = s.token(i + 1)
    let calls = (after.is("(") && !after.startsLine) || (after.is("{") && !after.startsLine && s.bodies.last != i + 1)
    let isType = name.isCapitalized
    var rest: [(label: String, start: Int)] = []
    let labeled = !calls ? nil : after.is("(") ? arguments(i + 1, &rest) : trailing(after: i + 1)
    labels = labeled.map { (i + 1, $0) }
    s.refer(name, receiver, isType ? (calls ? .makes : .uses) : calls ? .calls : .uses, at: i,
      labels: labeled, first: labeled?.isEmpty == false && !isType && after.is("(") ? self.given(argumentStart(i + 1)) : nil,
      others: isType || rest.isEmpty ? [] : others(rest, alone: isAlone(from: member ? i - 2 : i, to: s.closing(i + 1))))
    if !calls, after.is(")"), let taken = applied(from: receiver.isEmpty ? i : Int(receiver[0].at)) { s.file.references[s.file.references.count - 1].first = taken }
    if !calls, after.kind == .mark, Self.asked.contains(after.text) { s.file.references[s.file.references.count - 1].isValue = true }
    s.chain = ScanState.extend(receiver, ChainPart(name: name, isDirect: member && isDirect(name, i - 1), at: Int32(truncatingIfNeeded: i)))
    i += 1
  }

  /// Whether what stands before the dot is asked itself, and not what is in it: `a.b`, not `a?.b` or `a!.b`.
  /// Only told for the two an optional has too, as this is read for every name.
  private func isDirect(_ name: String, _ dot: Int) -> Bool {
    guard name == "map" || name == "flatMap" else { return false }
    let before = s.token(dot - 1)
    return s.token(dot).is(".") && !before.is("?") && !before.is("!") && !before.is("??")
  }

  /// What a call is given at `start`: a closure by what it returns.
  private func given(_ start: Int) -> ScannedValue? {
    guard s.token(start).is("{") else { return value(start) }
    return result(ofClosure: start).map { ScannedValue(chain: [ChainPart(name: "", value: .closure($0))], at: start) }
  }

  /// What a call is given after its first argument. Those without a label only say what a generic
  /// function returns, so they are left out where nobody asks.
  private func others(_ rest: [(label: String, start: Int)], alone: Bool) -> [(label: String, value: ScannedValue)] {
    var out: [(label: String, value: ScannedValue)] = []
    for (label, start) in rest.prefix(4) where label != "_" || !alone {
      if let one = given(start) ?? (label == "_" ? ScannedValue(chain: [.unknown], at: start) : nil) { out.append((label, one)) }
    }
    return out
  }

  /// What a function given by its name is called with: one of `rows` in `rows.map(Row.title)`.
  private func applied(from start: Int) -> ScannedValue? {
    guard let call = s.chains.last, call.open == start - 1, let chain = call.chain, let name = chain.last?.name, chain.count > 1,
      Self.maps.contains(name) || name == "forEach"
    else { return nil }
    let one = ClosureParameter(callee: ScannedValue(chain: chain, at: i), argument: 0, labels: ["_"], index: 0, count: 1)
    return ScannedValue(chain: [ChainPart(name: "", value: .parameter(one))], at: i)
  }

  /// Whether a call is a statement of its own, so nobody asks what it returns.
  private func isAlone(from start: Int, to end: Int) -> Bool {
    startsStatement(start) && ((s.token(end).startsLine && !s.token(end).is(".")) || s.token(end).is("}"))
  }

  /// Whether what is read now stands in a list or dictionary written out, not in a call.
  private var isEntry: Bool { around(i).map { $0.chain == nil && s.token($0.open).is("[") } ?? false }

  /// The brackets `at` stands in, of those that are open here, unless a closure or block starts inside them.
  private func around(_ at: Int) -> (chain: [ChainPart]?, open: Int, labels: [String]?)? {
    var n = s.chains.count - 1
    while n >= 0, s.chains[n].open >= at { n -= 1 }
    return n >= 0 && s.chains[n].open > s.opened ? s.chains[n] : nil
  }

  /// What the `.name` whose dot is at `dot` is a member of. The same for any expression that
  /// starts there, of which it is one side.
  private func expected(at dot: Int, depth: Int = 0) -> ChainValue? {
    guard depth < 4 else { return nil }
    var start = dot
    while start > 0 {
      let t = s.token(start - 1)
      if t.isWord("try") || t.isWord("await") { start -= 1 } else if t.is("?") || t.is("!"), s.token(start - 2).isWord("try") { start -= 2 } else { break }
    }
    let before = s.token(start - 1)
    if before.is("?") || before.is(":"), before.spaced {
      // Either side of `a ? .b : .c` is what the whole is.
      return choice(around: start - 1).flatMap { expected(at: $0, depth: depth + 1) } ?? (before.is(":") ? first(before: start - 1) : nil)
    }
    if let list = around(start), list.chain == nil, s.token(list.open).is("["), let whole = lists[list.open]?.whole {
      // One of a list written out, or a key or value of a dictionary: `[.font: font]`.
      func one(_ name: String?) -> ChainValue {
        .like(ScannedValue(chain: [ChainPart(name: "", value: whole), name == nil ? .written : .pairing] + (name.map { [ChainPart(name: $0)] } ?? []), at: dot))
      }
      if before.is(":") { return one("value") }
      if before.is("[") || before.is(",") { return one(isKey(dot) ? "key" : nil) }
    }
    if before.is("("), let open = around(start), open.chain == nil, open.open == start - 1 {
      // In brackets of its own, unless they are a tuple's.
      if starts(start - 1).count == 1 { return expected(at: start - 1, depth: depth + 1) }
    }
    if let tuple = around(start), tuple.chain == nil, s.token(tuple.open).is("("), before.is("(") || before.is(",") || before.is(":") {
      guard let n = starts(tuple.open).firstIndex(where: { $0.start == start }), let whole = expected(at: tuple.open, depth: depth + 1) else { return nil }
      return .like(ScannedValue(chain: [ChainPart(name: "", value: whole), ChainPart(name: String(n))], at: dot))
    }
    if before.is("(") || before.is(",") || before.is(":") { return given(before: start, inside: true).map { .argument($0) } }
    if before.is("+"), before.spaced, added.at == start - 1 {
      // Of a list, whose sum is one like it: `.now() + .seconds(1)` adds something else.
      return .like(ScannedValue(chain: [ChainPart(name: "", value: .sum(ScannedValue(chain: added.chain, at: dot), ScannedValue(chain: [.unknown], at: dot)))], at: dot))
    }
    if depth > 0, before.is("=") || before.is("??") {
      return before.is("=") && assigned.at == start - 1 ? assigned.chain.map { .like(ScannedValue(chain: $0, at: dot)) } : nil
    }
    if before.is("=") || before.is("==") || before.is("!=") || before.is("??") { return against.map { .like(ScannedValue(chain: $0, at: dot)) } }
    if before.isWord("in"), assigned.at == start - 1 { return assigned.chain.map { .like(ScannedValue(chain: $0, at: dot)) } }
    guard before.isWord("return") || (before.is("{") && start > choosing) || (before.isWord("in") && s.scopes.last?.body == start) else { return nil }
    let function = s.scopes.last { $0.result != nil }
    switch function?.result {
    case .symbol: return .returned
    case .written(let type): return .like(ScannedValue(chain: [.typed(type)], at: dot))
    case .nobody: return function?.expects.map { .like(ScannedValue(chain: [ChainPart(name: "", value: $0)], at: dot)) }
    default: return nil
    }
  }

  /// Where the `a ? b : c` starts that the mark at `mark` is part of, when everything before it
  /// on the way there can only be its condition.
  private func choice(around mark: Int) -> Int? {
    var p = mark - 1, level = 0
    while p >= 0, p > mark - 200 {
      let t = s.token(p)
      if t.kind == .mark {
        switch t.text {
        case ")", "]", "}": level += 1
        case "(", "[", "{":
          if level == 0 { return p + 1 }
          level -= 1
        case ",", "=": if level == 0 { return p + 1 }
        case ":": if level == 0, !t.spaced { return p + 1 }
        case ";", "->", "+=", "-=": if level == 0 { return nil }
        default: break
        }
      } else if level == 0, t.isWord("return") {
        return p + 1
      } else if level == 0, isKeyword(p), !Self.within.contains(t.text), !s.token(p - 1).is(".") {
        return nil
      }
      if level == 0, startsStatement(p) { return nil }
      p -= 1
    }
    return nil
  }

  /// What `b` is in `a ? b : .c`, whose `:` is at `mark`.
  private func first(before mark: Int) -> ChainValue? {
    var p = mark - 1, level = 0
    while p >= 0, p > mark - 60 {
      let t = s.token(p)
      if t.is(")") || t.is("]") || t.is("}") { level += 1 } else if t.is("(") || t.is("[") || t.is("{") { level -= 1 }
      if level < 0 || startsStatement(p) { return nil }
      if level == 0, t.is("?"), t.spaced {
        guard let (chain, end) = expression(p + 1), end == mark else { return nil }
        return .like(ScannedValue(chain: chain, at: p + 1))
      }
      p -= 1
    }
    return nil
  }

  /// Whether the line that starts at `p` goes on with nothing from the one before.
  private func startsStatement(_ p: Int) -> Bool {
    let t = s.token(p), before = s.token(p - 1)
    guard t.startsLine, !(t.kind == .mark && Self.continues.contains(t.text)) else { return false }
    return before.kind == .mark ? !Self.binary.contains(before.text) && !["(", "[", "{", ","].contains(before.text) : !before.isWord("return")
  }

  /// Whether what starts at `dot` in a list written out is followed by `:`.
  private func isKey(_ dot: Int) -> Bool {
    var p = dot + 2
    while s.token(p).is("."), s.token(p + 1).kind == .word { p += 2 }
    return s.token(p).is(":")
  }

  private func after(_ p: Int) -> CodeToken { s.token(p + 1) }

  /// Where the body of the `if`, `for` or `switch` whose condition starts at `start` opens. A
  /// closure in a condition has to be in brackets, so it is the first brace outside any.
  private func bodyOpen(_ start: Int) -> Int? {
    var p = start
    while p < s.tokens.count, p < start + 600 {
      let t = s.token(p)
      if t.is("{") { return p }
      if t.is("(") || t.is("[") {
        p = s.closing(p)
      } else if t.is("}") || t.is(")") || t.is("]") || t.is(";") || (p > start && (t.isWord("if") || t.isWord("while") || t.isWord("guard"))) {
        return nil
      } else {
        p += 1
      }
    }
    return nil
  }

  /// What a `do` throws, as Swift infers it: everything it tries has to throw one type. Nil when
  /// something in it is more than a plain chain of calls.
  private func tried(_ body: Range<Int>) -> ScannedValue? {
    guard body.count < 600 else { return nil }
    var out: [ScannedValue] = []
    for p in body where s.token(p).isWord("try") || s.token(p).isWord("throw") {
      let next = s.token(p + 1)
      if next.is("?") || next.is("!") { continue }
      guard out.count < 8, next.kind != .end else { return nil }
      if s.token(p).isWord("throw") {
        guard let one = value(p + 1) else { return nil }
        out.append(ScannedValue(chain: [ChainPart(name: "", value: .of(one))], at: p))
        continue
      }
      guard let (chain, end) = expression(p + 1), chain[0].value == nil || chain[0].call else { return nil }
      let after = s.token(end)
      guard after.startsLine ? !(after.kind == .mark && Self.binary.contains(after.text)) : after.kind == .end || (after.kind == .mark && Self.ends.contains(after.text))
      else { return nil }
      // A call among what a call is given can throw too.
      let calls = (p + 1..<|end).filter { s.token($0 + 1).is("(") && s.token($0).kind == .word && !s.token($0 + 1).startsLine }.count
      guard !(p + 1..<|end).contains(where: { s.token($0).is("{") }), calls == chain.filter(\.call).count else { return nil }
      out.append(ScannedValue(chain: chain, at: p + 1))
    }
    return out.isEmpty ? nil : ScannedValue(chain: [ChainPart(name: "", value: .thrown(out))], at: body.lowerBound)
  }

  // MARK: Patterns

  /// `for x in list`, `for (n, x) in list.enumerated()`, `for case .some(let x) in list`
  private mutating func loop() {
    var p = i + 1
    while p < i + 80, p < s.tokens.count, !s.token(p).isWord("in"), !s.token(p).is("{") { p = s.token(p).is("(") ? s.closing(p) : p + 1 }
    guard s.token(p).isWord("in"), let body = bodyOpen(p + 1) else {
      s.chain = nil
      i += 1
      return
    }
    s.bodies.append(body)
    var start = i + 1
    while ["try", "await"].contains(s.token(start).text) { start += 1 }
    let choice = s.token(start).isWord("case")
    var from = p + 1
    while from < body, !s.token(from).isWord("where") { from = s.token(from).is("(") || s.token(from).is("[") ? s.closing(from) : from + 1 }
    var list = value(p + 1).map { ScannedValue(chain: ScanState.extend($0.chain, .each), at: $0.at) }
    if !choice, s.token(start + 1).is(":"), let type = typeName((start + 2)..<|p) {
      // `for change: (Foo) -> Void in [{ $0.name = "a" }]`
      types((start + 2)..<|p, role: .uses, from: s.owner)
      list = ScannedValue(chain: [.typed(type)], at: start)
      against = [.typed(.list(type))]
      assigned = (p, against)
    }
    var seen: Set<String> = []
    bind((choice ? start + 1 : start)..<|p, list, visible: from..<|s.closing(body), binding: !choice, seen: &seen)
    if choice { mentions(start..<|p) }
    s.chain = nil
    i = p + 1
  }

  /// `case .x(let a), .y(let a) where a > 1:` of a `switch`, or `if case .x(let a) = b`.
  private mutating func matched() {
    var p = i + 1
    var condition: Int?
    while p < s.tokens.count, p < i + 400 {
      let t = s.token(p)
      if t.is(":") || t.is("=") || t.is("}") || t.is(";") { break }
      if t.isWord("where"), condition == nil { condition = p }
      p = t.is("(") || t.is("[") || t.is("{") ? s.closing(p) : p + 1
    }
    let end = condition ?? p
    let pattern = (i + 1)..<|end
    let next = s.token(p).is(":") ? caseEnd(after: p) : p
    guard s.token(p).is(":") || s.token(p).is("="), pattern.contains(where: { s.token($0).isWord("let") || s.token($0).isWord("var") })
    else {
      s.chain = nil
      i += 1
      return
    }
    var seen: Set<String> = []
    if s.token(p).is("=") {
      let from = initializerEnd(p + 1)
      bind(pattern, value(p + 1), visible: from..<|conditionEnd(p), binding: false, seen: &seen)
    } else {
      let subject = s.scopes.last?.subject
      var from = pattern.lowerBound
      for q in pattern where q >= from && (s.token(q).is(",") || q == pattern.upperBound - 1) {
        guard s.token(q).is(",") else {
          bind(from..<|(q + 1), subject, visible: end..<|next, binding: false, seen: &seen)
          break
        }
        if (from..<|q).contains(where: { s.closing($0) > q && s.token($0).is("(") }) { continue }
        bind(from..<|q, subject, visible: end..<|next, binding: false, seen: &seen)
        from = q + 1
      }
    }
    mentions(pattern)
    s.chain = nil
    i = end
  }

  /// Where the `case` or `default` whose `:` is at `colon` ends: what it declares isn't the next one's.
  private mutating func caseEnd(after colon: Int) -> Int {
    var next = colon + 1
    let limit = min(s.tokens.count, colon + 3000)
    while next < limit, !s.token(next).is("}") {
      let t = s.token(next)
      if t.startsLine || s.token(next - 1).is(";") || s.token(next - 1).is(":"), t.isWord("case") || t.isWord("default"), !s.token(next - 1).is(",") { break }
      next = t.is("(") || t.is("[") || t.is("{") ? s.closing(next) : next + 1
    }
    if s.scopes.last?.isSwitch == true { s.scopes[s.scopes.count - 1].caseEnd = next < limit ? next : nil }
    return next
  }

  /// The types a pattern that binds names mentions: the rest of it are names of its own.
  private mutating func mentions(_ pattern: Range<Int>) {
    for p in pattern where s.token(p).kind == .word && s.token(p).text.isCapitalized && !s.token(p - 1).is(".") { _ = refer(type: p, .uses) }
  }

  /// Declares the names a pattern binds, each as the part it stands for of what is matched.
  private mutating func bind(
    _ range: Range<Int>, _ value: ScannedValue?, visible: Range<Int>, binding: Bool, seen: inout Set<String>, depth: Int = 0
  ) {
    guard depth < 8, var p = range.first else { return }
    var binding = binding
    func part(_ name: String) -> ScannedValue? { value.map { ScannedValue(chain: ScanState.extend($0.chain, ChainPart(name: name)), at: $0.at) } }
    if s.token(p).isWord("let") || s.token(p).isWord("var") {
      binding = true
      p += 1
    }
    var inner = value
    var open = p
    if s.token(p).kind == .word || s.token(p).is(".") {
      let first = p
      while p + 1 < range.upperBound, s.token(p).is(".") || s.token(p + 1).is(".") { p += 1 }
      open = p + 1
      if first == p, !s.token(open).is("(") {
        guard binding, !isKeyword(p), seen.insert(s.token(p).text).inserted else { return }
        if s.token(open).isWord("as"), let type = typeName((open + 1)..<|range.upperBound) {
          inner = ScannedValue(chain: [.typed(type)], at: p)
        }
        s.local(s.token(p).text, visible, inner)
        return
      }
      inner = part("." + s.token(p).text)
    }
    guard s.token(open).is("("), open < range.upperBound else { return }
    var from = open + 1, n = 0
    let end = min(s.closing(open) - 1, range.upperBound)
    while from < end {
      var to = from
      while to < end, !s.token(to).is(",") { to = s.token(to).is("(") || s.token(to).is("[") || s.token(to).is("{") ? s.closing(to) : to + 1 }
      if s.token(from).kind == .word, s.token(from + 1).is(":") { from += 2 }
      let one = inner.map { ScannedValue(chain: ScanState.extend($0.chain, ChainPart(name: String(n))), at: $0.at) }
      bind(from..<|min(to, end), one, visible: visible, binding: binding, seen: &seen, depth: depth + 1)
      from = to + 1
      n += 1
    }
  }

  /// Where what is bound in a condition stops being visible: with the body, or for `guard` the block.
  private func conditionEnd(_ at: Int) -> Int {
    guard let body = s.bodies.last, body > at else { return s.blockEnd }
    return min(s.closing(body), s.blockEnd)
  }

  /// Where the expression at `start` stops, and with it the statement or this part of it.
  private func initializerEnd(_ start: Int) -> Int {
    var p = start
    while p < s.tokens.count, p < start + 1000 {
      let t = s.token(p)
      if t.kind == .mark {
        switch t.text {
        case "}", ")", "]", ";", ",": return p
        case "{" where s.bodies.last == p: return p
        case "(", "[", "{":
          if p > start, t.startsLine, !t.is("{") { return p }
          p = s.closing(p)
          continue
        default: break
        }
      } else if t.isWord("else"), !s.token(p - 1).is("}") {
        return p
      } else if t.isWord("let") || t.isWord("var"), p > start, !["if", "case", "while", ",", "guard"].contains(s.token(p - 1).text) {
        return p  // Half-written: another declaration.
      }
      if t.startsLine, p > start, !(t.kind == .mark && Self.continues.contains(t.text)),
        !(s.token(p - 1).kind == .mark && Self.binary.contains(s.token(p - 1).text)), !t.isWord("else")
      { return p }
      p += 1
    }
    return p
  }

  /// The labels of the call whose `(` is at `open`.
  private func arguments(_ open: Int) -> [String] {
    var rest: [(label: String, start: Int)] = []
    return arguments(open, &rest)
  }

  /// The same, and where what is given with a label after the first argument starts.
  private func arguments(_ open: Int, _ rest: inout [(label: String, start: Int)]) -> [String] {
    var out: [String] = []
    guard open >= 0 else { return out }
    let end = s.closing(open) - 1
    var p = open + 1
    // `which(_:path:)`, a function by its full name.
    while p < end, s.token(p).kind == .word, s.token(p + 1).is(":") {
      out.append(s.token(p).text)
      p += 2
    }
    if p == end, !out.isEmpty { return out }
    (out, p) = ([], open + 1)
    while p < end {
      let label = s.token(p).kind == .word && s.token(p + 1).is(":") && !s.token(p + 1).spaced ? s.token(p).text : "_"
      if !out.isEmpty { rest.append((label, label == "_" ? p : p + 2)) }
      out.append(label)
      while p < end, !s.token(p).is(",") {
        let t = s.token(p)
        p = t.is("(") || t.is("[") || t.is("{") ? s.closing(p) : p + 1
      }
      p += 1
    }
    p = s.closing(open)
    if s.token(open).is("("), s.token(p).is("{"), !s.token(p).startsLine, s.bodies.last != p { out += trailing(after: p) }
    return out
  }

  /// One for each closure of `{ … } onEnd: { … }`.
  private func trailing(after open: Int) -> [String] {
    var out = [ScanState.trailing]
    var p = s.closing(open)
    while s.token(p).kind == .word, s.token(p + 1).is(":"), s.token(p + 2).is("{") {
      out.append(ScanState.trailing)
      p = s.closing(p + 2)
    }
    return out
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

  /// Whether what is declared now is in a `private extension`.
  private var inHidden: Bool { s.file.symbols[s.owner].kind == .extension && s.file.symbols[s.owner].hidden }

  /// What the words in front of a declaration say.
  private func modifiers(before at: Int) -> (isStatic: Bool, overrides: Bool) {
    var found = (isStatic: false, overrides: false)
    var p = at - 1
    while p >= at - 6, s.token(p).kind == .word {
      switch s.token(p).text {
      case "static", "class": found.isStatic = true
      case "override": found.overrides = true
      default: break
      }
      p -= 1
    }
    return found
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
    s.scopes.append(.init(symbol: symbol, declares: true, chain: nil, open: i))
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
    } else {
      let said = modifiers(before: start)
      symbol = s.add(
        ScannedSymbol(name: name, kind: .function, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
          hidden: isHidden(start) || inHidden, isStatic: said.isStatic || t.text == "init", overrides: said.overrides))
      if t.text == "init" { s.file.symbols[s.owner].hasInit = true }
    }
    var result: TypeName?, isOptional = false
    let angle = i
    i = s.closingAngle(i)
    let generics = nested ? names((angle + 1)..<|(i - 1)) : []
    var given: [ScannedParameter] = []
    if s.token(i).is("(") {
      let end = s.closing(i)
      given = parameters(i + 1, end - 1)
      if !nested { s.file.symbols[symbol].parameters = given }
      taken((i + 1)..<|(end - 1), by: symbol)
      i = end
    }
    while s.token(i).isWord("async") || s.token(i).isWord("throws") || s.token(i).isWord("rethrows") {
      i += 1
      if !nested, s.token(i - 1).text != "async" { s.file.symbols[symbol].canThrow = true }
      if s.token(i - 1).text == "throws", s.token(i).is("(") {
        if !nested { s.file.symbols[symbol].error = typeName((i + 1)..<|(s.closing(i) - 1)) }
        types(i..<|s.closing(i), role: .uses, from: symbol)
        i = s.closing(i)
      }
    }
    if s.token(i).is("->") {
      let end = typeEnd(i + 1)
      types((i + 1)..<|end, role: .returns, from: symbol)
      result = typeName((i + 1)..<|end)
      isOptional = s.token(end - 1).is("?")
      if !nested { (s.file.symbols[symbol].type, s.file.symbols[symbol].isOptional) = (result, isOptional) }
      i = end
    }
    if s.token(i).isWord("where") {
      while i < s.tokens.count, !s.token(i).is("{"), !s.token(i).is("}") {
        i += 1
        if s.token(i).startsLine, !s.token(i).is("{") { break }
      }
    }
    if !nested { s.file.symbols[symbol].signature = s.text(start..<|i) }
    if nested {
      // Visible in the whole block, before it is declared too.
      let added = s.local(name, (s.opened + 1)..<|s.blockEnd, result.map { ScannedValue(chain: [.typed($0)], at: start) }, isOptional: isOptional)
      if case .local(let owner, let name, let index) = added {
        s.file.symbols[owner].locals[name]?[index].parameters = given
        s.file.symbols[owner].locals[name]?[index].generics = generics
        if !generics.isEmpty { s.file.generic.append(name) }
      }
    }
    if s.token(i).is("{") {
      for one in given { s.local(one.name, i..<|s.closing(i), one.type.map { ScannedValue(chain: [.typed($0)], at: start) }, of: symbol, isOptional: one.isOptional) }
    }
    body(of: symbol, at: i, result: nested ? result.map { .written($0) } ?? .nobody : .symbol(symbol))
  }

  /// `T` and `U` of `<T: Foo, U>`.
  private func names(_ range: Range<Int>) -> [String] {
    var out: [String] = []
    for p in range where s.token(p).kind == .word && (p == range.lowerBound || s.token(p - 1).is(",")) { out.append(s.token(p).text) }
    return out
  }

  /// The types a list of parameters says, and what its defaults mention.
  private mutating func taken(_ range: Range<Int>, by symbol: Int) {
    var p = range.lowerBound
    while p < range.upperBound {
      let first = p
      var equals = p
      while equals < range.upperBound, !s.token(equals).is("="), !s.token(equals).is(",") {
        equals = s.token(equals).is("(") || s.token(equals).is("[") || s.token(equals).is("{") ? s.closing(equals) : max(equals + 1, s.closingAngle(equals))
      }
      types(p..<|min(equals, range.upperBound), role: .takes, from: symbol)
      p = equals + 1
      guard s.token(equals).is("="), equals < range.upperBound else { continue }
      while p < range.upperBound, !s.token(p).is(",") { p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : p + 1 }
      // `= \.name`: of what the parameter takes.
      let colon = (first..<|equals).first { s.token($0).is(":") }
      against = colon.flatMap { typeName(($0 + 1)..<|equals) }.map { [.typed($0)] }
      assigned = (equals, against)
      read((equals + 1)..<|p, as: symbol)
      against = nil
      p += 1
    }
  }

  /// Reads an expression out of turn, as part of a declaration.
  private mutating func read(_ range: Range<Int>, as symbol: Int) {
    guard !range.isEmpty, reading < 3 else { return }
    let kept = (i, s.chain, s.scopes, s.chains, s.bodies, s.initializing, lastOpen)
    reading += 1
    (i, s.chain, s.scopes, s.chains, s.initializing) = (range.lowerBound, nil, [.init(symbol: symbol, declares: false)], [], nil)
    while i < range.upperBound { next() }
    reading -= 1
    (i, s.chain, s.scopes, s.chains, s.bodies, s.initializing, lastOpen) = kept
  }

  private mutating func body(of symbol: Int, at start: Int, result: ScanState.Result) {
    i = start
    guard s.token(i).is("{") else { return }  // A protocol's requirement.
    s.scopes.append(.init(symbol: symbol, declares: false, chain: nil, open: i, result: result))
    s.chain = nil
    i += 1
  }

  private mutating func variable(_ t: CodeToken) {
    let start = i
    i += 1
    guard s.token(i).kind == .word, !isKeyword(i) else {
      // `let (a, b) = …`
      if s.token(i).is("(") {
        let end = s.closing(i)
        let set = s.token(end).is("=")
        var seen: Set<String> = []
        bind(i..<|end, set ? value(end + 1) : nil, visible: (set ? initializerEnd(end + 1) : end)..<|conditionEnd(i), binding: true, seen: &seen)
        i = end
      }
      s.chain = nil
      return
    }
    let name = s.token(i).text
    i += 1
    var type: TypeName?, isOptional = false
    let member = s.declares
    let said = member ? modifiers(before: start) : (isStatic: false, overrides: false)
    let symbol = member
      ? s.add(
        ScannedSymbol(name: name, kind: .value, word: t.text, parent: s.owner, line: t.line, endLine: t.line,
          hidden: isHidden(start) || inHidden, isStatic: said.isStatic, overrides: said.overrides))
      : s.owner
    // `@Environment(AppModel.self) private var model` names its type in the attribute.
    if member || s.token(i).is(":") == false { type = environmentType(before: start) }
    if s.token(i).is(":") {
      let end = typeEnd(i + 1)
      type = typeName((i + 1)..<|end)
      isOptional = s.token(end - 1).is("?")
      types((i + 1)..<|end, role: member ? .holds : .uses, from: symbol)
      i = end
    }
    let before = s.token(start - 1)
    let binds = Self.binding.contains(before.text)
    if !binds, type == nil, s.token(i).is(",") { type = shared(i) }
    var origin = s.token(i).is("=") && type == nil ? value(i + 1) : nil
    if origin == nil, type == nil, let key = environmentKey(before: start) {
      origin = ScannedValue(chain: [.typed(.named("EnvironmentValues", outer: nil)), ChainPart(name: key)], at: start)
    }
    if !member, type == nil, s.token(start - 1).isWord("catch") {
      // `catch let e as Foo where …`, or the only thing a `do throws(Foo)` can throw.
      if s.token(i).isWord("as") { type = typeName((i + 1)..<|typeEnd(i + 1)) } else { origin = thrown[start - 1] }
    }
    guard member else {
      let known = type.map { ScannedValue(chain: [.typed($0)], at: start) } ?? origin
      if s.token(i).is("=") {
        against = type.map { [.typed($0)] }
        s.local(name, initializerEnd(i + 1)..<|conditionEnd(start), known, isOptional: isOptional)
        if !binds { others(after: i) }
      } else if type == nil, binds, !before.isWord("catch") {
        // `if let name {`: what had the name before, no longer optional.
        s.refer(name, [], .uses, at: start + 1)
        s.local(name, i..<|conditionEnd(start), ScannedValue(chain: [ChainPart(name: name)], at: start), same: true)
      } else {
        s.local(name, i..<|conditionEnd(start), known, isOptional: isOptional)
        while !binds, type != nil, s.token(i).is(","), s.token(i + 1).kind == .word, !isKeyword(i + 1) {
          s.local(s.token(i + 1).text, i..<|s.blockEnd, known)
          i += 2
        }
        if s.token(i).is("{") { s.bodies.append(i) }  // A computed one, not a closure.
      }
      return
    }
    s.file.symbols[symbol].type = type
    s.file.symbols[symbol].isOptional = isOptional
    s.file.symbols[symbol].origin = origin
    s.file.symbols[symbol].signature = s.text(start..<|i)
    if s.token(i).is("=") {
      s.initializing = (symbol, s.scopes.count, s.chains.count)
      against = type.map { [.typed($0)] }
      assigned = (i, against)
      s.chain = nil
      i += 1
    } else if s.token(i).is("{") {
      let first = s.token(i + 1).text
      if first != "didSet", first != "willSet" { s.file.symbols[symbol].kind = .function }
      if Self.accessors.contains(first) { observed(symbol, in: i) }
      body(of: symbol, at: i, result: .symbol(symbol))
    } else if s.token(i).is(","), s.token(i + 1).kind == .word, !isKeyword(i + 1) {
      listed = (i, symbol)
    }
  }

  /// `, b` of `let a, b: Foo` and `var a = 1, b = 2`, for a property.
  private mutating func another() {
    let first = s.file.symbols[listed.symbol], n = s.file.symbols.count
    variable(CodeToken(kind: .word, text: first.word, line: s.token(i + 1).line, startsLine: false, spaced: false))
    guard s.file.symbols.indices.contains(n) else { return }
    (s.file.symbols[n].hidden, s.file.symbols[n].isStatic) = (first.hidden, first.isStatic)
  }

  /// What `let a, b: Foo` says `a` is, whose name ends before `at`.
  private func shared(_ at: Int) -> TypeName? {
    var p = at
    while p < at + 60, s.token(p).is(","), s.token(p + 1).kind == .word, !isKeyword(p + 1) { p += 2 }
    return p > at && s.token(p).is(":") ? typeName((p + 1)..<|typeEnd(p + 1)) : nil
  }

  /// The names after the first in `let a = 1, b = 2`.
  private mutating func others(after equals: Int) {
    guard s.bodies.last ?? -1 < equals else { return }
    var p = initializerEnd(equals + 1)
    while s.token(p).is(","), s.token(p + 1).kind == .word, !isKeyword(p + 1), s.token(p + 2).is("=") || s.token(p + 2).is(":") {
      let name = s.token(p + 1).text
      s.local(name, (p + 1)..<(p + 2))
      p += 2
      var known: ScannedValue?
      if s.token(p).is(":") {
        let end = typeEnd(p + 1)
        known = typeName((p + 1)..<|end).map { ScannedValue(chain: [.typed($0)], at: p) }
        p = end
      }
      if s.token(p).is("=") {
        known = known ?? value(p + 1)
        p = initializerEnd(p + 1)
      }
      s.local(name, p..<|s.blockEnd, known)
    }
  }

  /// Where `@Environment(` of the variable at `start` opens.
  private func environment(before start: Int) -> Int? {
    var p = start - 1
    while p > 0, p > start - 12, !s.token(p).is("@") { p -= 1 }
    return s.token(p).is("@") && s.token(p + 1).isWord("Environment") && s.token(p + 2).is("(") ? p + 2 : nil
  }

  private func environmentType(before start: Int) -> TypeName? {
    guard let p = environment(before: start), s.token(p + 2).is("."), s.token(p + 3).isWord("self") else { return nil }
    return .named(s.token(p + 1).text, outer: nil)
  }

  /// `@Environment(\.fileLinks) private var links` is what the environment says that is.
  private func environmentKey(before start: Int) -> String? {
    guard let p = environment(before: start), s.token(p + 1).is("\\"), s.token(p + 2).is("."), s.token(p + 4).is(")") else { return nil }
    return s.token(p + 3).text
  }

  // MARK: Types

  /// What stands in brackets after a function's name. An enum's case can leave out the labels.
  private func parameters(_ start: Int, _ end: Int) -> [ScannedParameter] {
    var out: [ScannedParameter] = []
    var p = start
    while p < end {
      while s.token(p).is("@") { p += s.token(p + 2).is("(") ? s.closing(p + 2) - p : 2 }
      let first = p
      let label = s.token(p).text
      let name = s.token(p + 1).kind == .word ? s.token(p + 1).text : label
      var colon: Int?, equals: Int?
      while p < end, !s.token(p).is(",") {
        if s.token(p).is(":"), colon == nil { colon = p }
        if s.token(p).is("="), equals == nil { equals = p }
        p = s.token(p).is("(") || s.token(p).is("[") || s.token(p).is("{") ? s.closing(p) : max(p + 1, s.closingAngle(p))
      }
      let to = min(equals ?? p, p)
      if let colon {
        let repeats = (colon + 1..<|to).contains { s.token($0).is("...") }
        let type = colon + 1 < to ? typeName(colon + 1..<|to) : nil
        out.append(ScannedParameter(label: label, name: name, type: repeats ? .list(type) : type, repeats: repeats, hasDefault: equals != nil, isOptional: s.token(to - 1).is("?")))
      } else {
        out.append(ScannedParameter(label: "_", name: "_", type: typeName(first..<|to)))
      }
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

  private mutating func types(_ range: Range<Int>, role: CodeLinkRole, from: Int) {
    var p = range.lowerBound
    while p < range.upperBound {
      let t = s.token(p)
      let name = t.kind == .word && t.text.isCapitalized && !s.token(p - 1).is("@")
      if name { p = refer(type: p, role, from: from) }
      p += 1
    }
  }

  /// Mentions the type written at `at`, and returns where its last name is: `Outer.Middle.Inner`
  /// is one type, the last, and only mentions the others.
  private mutating func refer(type at: Int, _ role: CodeLinkRole, from: Int? = nil) -> Int {
    var p = at
    var outer: [ChainPart] = []
    if s.token(p - 1).is("."), s.token(p - 2).is(">"), let name = generic(endingAt: p - 2) { outer = [ChainPart(name: s.token(name).text)] }
    while outer.count < 8, s.token(p + 1).is("."), s.token(p + 2).kind == .word, s.token(p + 2).text.isCapitalized {
      s.refer(s.token(p).text, outer, .uses, at: p, from: from)
      outer.append(ChainPart(name: s.token(p).text))
      p += 2
    }
    s.refer(s.token(p).text, outer, role, at: p, from: from)
    return p
  }

  /// Where the name is whose `<…>` ends here.
  private func generic(endingAt close: Int) -> Int? {
    var p = close, level = 0
    while p > 0, p > close - 60 {
      if s.token(p).is(">") { level += 1 } else if s.token(p).is("<") { level -= 1 }
      p -= 1
      if level == 0 { return s.token(p).kind == .word ? p : nil }
    }
    return nil
  }

  private func typeName(_ range: Range<Int>) -> TypeName? { type(range.lowerBound, range.upperBound).type }

  /// The type at `start`, and where it ends.
  private func type(_ start: Int, _ limit: Int, depth: Int = 0) -> (type: TypeName?, end: Int) {
    guard depth < 8 else { return (nil, limit) }
    var p = start, isAutomatic = false
    while p < limit, s.token(p).is("@") || ["any", "some", "inout", "borrowing", "consuming", "sending", "nonisolated"].contains(s.token(p).text) {
      isAutomatic = isAutomatic || s.token(p + 1).isWord("autoclosure")
      p += s.token(p).is("@") ? 2 : 1
    }
    guard p < limit else { return (nil, limit) }
    // `Swift.Result<Foo, Error>` can't be somebody's own.
    var t = s.token(p)
    if t.text == "Swift", s.token(p + 1).is("."), s.token(p + 2).isWord("Result"), s.token(p + 3).is("<"), p + 3 < limit {
      p += 2
      t = s.token(p)
    }
    var found: TypeName?
    if t.is("[") {
      let end = s.closing(p) - 1
      let key = type(p + 1, end, depth: depth + 1)
      found = s.token(key.end).is(":") && key.end < end ? .map(key.type, type(key.end + 1, end, depth: depth + 1).type) : .list(key.type)
      p = end + 1
    } else if t.is("(") {
      let end = s.closing(p)
      var parts: [TypeName.Part] = []
      var q = p + 1
      while q < end - 1, parts.count < 12 {
        var label = ""
        while s.token(q).kind == .word, s.token(q + 1).is(":") || (s.token(q + 1).kind == .word && s.token(q + 2).is(":")) {
          label = s.token(q).text
          q += s.token(q + 1).is(":") ? 2 : 1
        }
        let one = type(q, end - 1, depth: depth + 1)
        parts.append(.init(name: label, type: one.type))
        q = max(q + 1, one.end)
        while q < end - 1, !s.token(q).is(",") { q = s.token(q).is("(") || s.token(q).is("[") ? s.closing(q) : q + 1 }
        q += 1
      }
      p = end
      while p < limit, s.token(p).isWord("async") || s.token(p).isWord("throws") {
        p += 1
        if s.token(p).is("("), s.token(p - 1).isWord("throws") { p = s.closing(p) }
      }
      if s.token(p).is("->"), p < limit {
        let result = type(p + 1, limit, depth: depth + 1)
        // `@autoclosure () -> Foo` is given a `Foo`.
        if isAutomatic { return result }
        return (.function(parts.map(\.type), result.type), result.end)
      }
      found = parts.count == 1 ? parts[0].type : .parts(parts)
    } else if t.kind == .word {
      var outer = t.text
      let end = s.closingAngle(p + 1)
      if end > p + 1 {
        // What a container holds. A binding stands for what it is of.
        let first = type(p + 2, end - 1, depth: depth + 1)
        let second = { s.token(first.end).is(",") ? type(first.end + 1, end - 1, depth: depth + 1).type : nil }
        func all() -> [TypeName?] {
          var out = [first.type], at = first.end
          while s.token(at).is(","), at < end - 1, out.count < 6 {
            let one = type(at + 1, end - 1, depth: depth + 1)
            out.append(one.type)
            at = max(at + 1, one.end)
          }
          return out
        }
        switch t.text {
        case "Array", "Set", "ArraySlice", "ContiguousArray", "AsyncStream", "AsyncThrowingStream", "ReversedCollection", "Sequence", "Collection":
          found = .list(first.type)
        case "Result", "Task": found = .result(first.type, second())
        case "Dictionary", "NSCache": found = .map(first.type, second())
        case "Binding", "Optional", "Published", "Bindable": found = first.type
        case "KeyPath", "WritableKeyPath", "ReferenceWritableKeyPath": found = .function([first.type], second())
        default: found = .generic(.named(t.text, outer: nil), all())
        }
        p = end
      } else {
        found = .named(t.text, outer: nil)
        p += 1
      }
      while s.token(p).is("."), p + 1 < limit, s.token(p + 1).kind == .word {
        let name = s.token(p + 1).text
        if name != "Type", name != "self" {
          found = .named(name, outer: outer)
          outer += "." + name
        }
        p = max(p + 2, s.closingAngle(p + 2))
      }
    } else {
      return (nil, p)
    }
    while p < limit, s.token(p).is("?") || s.token(p).is("!") { p += 1 }
    return (found, p)
  }

  // MARK: Expressions

  /// What the expression at `start` is, when it is a chain that can be followed, or starts with
  /// one that decides: `a ?? b`, `a as? B`. With `end`, it has to be all there is up to there.
  private func value(_ start: Int, depth: Int = 0, upTo end: Int? = nil) -> ScannedValue? {
    guard depth < 9 else { return nil }
    if s.token(start).is("!") { return chosen(after: start + 1, depth: depth, upTo: end) }
    guard let (chain, p) = expression(start, depth: depth) else { return nil }
    let t = s.token(p)
    if t.isWord("as") {
      let type = s.token(p + 1).is("?") || s.token(p + 1).is("!") ? p + 2 : p + 1
      let found = self.type(type, min(typeEnd(type), end ?? .max))
      if let end, found.end < end { return nil }
      return found.type.map { ScannedValue(chain: [.typed($0)], at: start) }
    }
    if t.is("?"), t.spaced { return either(p, depth: depth, upTo: end) }
    if t.kind == .mark, Self.conditions.contains(t.text) { return chosen(after: p + 1, depth: depth, upTo: end) }
    if t.is("+"), t.spaced, let other = value(p + 1, depth: depth + 1, upTo: end) {
      return ScannedValue(chain: [ChainPart(name: "", value: .sum(ScannedValue(chain: chain, at: start), other))], at: start)
    }
    if t.is("??") {
      let one = ScannedValue(chain: chain, at: start)
      guard let other = value(p + 1, depth: depth + 1, upTo: end) else { return one }
      return ScannedValue(chain: [ChainPart(name: "", value: .either(one, other))], at: start)
    }
    if p == end { return ScannedValue(chain: chain, at: start) }
    guard end == nil else { return nil }
    let ends = t.is(",") || t.is(")") || t.is("]") || t.is("}") || t.is("{") || t.is(";") || t.isWord("else") || t.isWord("where")
      || t.kind == .end || (t.startsLine && !(t.kind == .mark && Self.binary.contains(t.text)))
    return ends ? ScannedValue(chain: chain, at: start) : nil
  }

  /// `a ? b : c` is what `b` is, or `c` when that is nil. The `?` is at `mark`.
  private func either(_ mark: Int, depth: Int, upTo end: Int?) -> ScannedValue? {
    if s.token(mark + 1).isWord("nil"), s.token(mark + 2).is(":") { return value(mark + 3, depth: depth + 1, upTo: end) }
    if s.token(mark + 1).is("["), s.token(mark + 2).is("]"), s.token(mark + 3).is(":") { return value(mark + 4, depth: depth + 1, upTo: end) }
    guard let (chain, q) = expression(mark + 1, depth: depth + 1), s.token(q).is(":") || s.token(q).is("??") else { return nil }
    return ScannedValue(chain: chain, at: mark + 1)
  }

  /// The same when the condition is more than one name: `a == b && !c ? d : e`.
  private func chosen(after start: Int, depth: Int, upTo end: Int?) -> ScannedValue? {
    var p = start
    let limit = min(end ?? .max, start + 120)
    while p < limit {
      let t = s.token(p)
      if t.kind == .mark {
        if t.text == "?", t.spaced { return either(p, depth: depth, upTo: end) }
        if t.text == "(" || t.text == "[" {
          p = s.closing(p)
          continue
        }
        if Self.ends.contains(t.text) { return nil }
      } else if t.kind == .end || (t.kind == .word && isKeyword(p) && !Self.within.contains(t.text) && !s.token(p - 1).is(".")) {
        return nil
      }
      if t.startsLine, startsStatement(p) { return nil }
      p += 1
    }
    return nil
  }

  /// What a chain can start with, and what follows it.
  private func head(_ p: Int, depth: Int = 0) -> (part: ChainPart, end: Int)? {
    guard depth < 9 else { return nil }
    let t = s.token(p)
    if t.kind == .string { return (Self.text, p + 1 + Int(t.inside)) }
    if t.kind == .number { return (.typed(.named(t.text.contains(".") ? "Double" : "Int", outer: nil)), p + 1) }
    if t.kind == .word {
      if t.text == "self" || t.text == "Self" { return (ChainPart(name: t.text, at: Int32(truncatingIfNeeded: p)), p + 1) }
      guard t.text == "super" || !isKeyword(p) else { return nil }
      let isBinding = t.text.hasPrefix("$") && t.text.count > 1 && t.text.dropFirst().first?.isNumber == false
      return (ChainPart(name: isBinding ? String(t.text.dropFirst()) : t.text, at: Int32(truncatingIfNeeded: p)), p + 1)
    }
    let end = s.closing(p)
    if t.is("[") {
      if (s.token(end).is("(") && !s.token(end).startsLine) || (s.token(end).is(".") && s.token(end + 1).isWord("self")) {
        return type(p, end).type.map { (.typed($0), end) }
      }
      if end > p + 2, let (key, colon) = expression(p + 1, depth: depth + 1), s.token(colon).is(":"), let one = value(colon + 1, depth: depth + 1) {
        return (ChainPart(name: "", value: .pairs(ScannedValue(chain: key, at: p + 1), one)), end)
      }
      // `[]` is a list of nobody knows what.
      guard let one = end == p + 2 ? ScannedValue(chain: [.unknown], at: p) : value(p + 1, depth: depth + 1) else { return nil }
      return (ChainPart(name: "", value: .items(one)), end)
    }
    guard t.is("(") else { return nil }
    if ((p + 2)..<|min(end - 1, p + 20)).contains(where: { s.token($0).is("..<") || s.token($0).is("...") }) {
      return (ChainPart(name: "", value: .items(ScannedValue(chain: [.typed(.named("Int", outer: nil))], at: p))), end)
    }
    var parts: [(name: String, value: ScannedValue)] = []
    var from = p + 1
    while from < end - 1, parts.count < 8 {
      let label = s.token(from).kind == .word && s.token(from + 1).is(":")
      let one = value(label ? from + 2 : from, depth: depth + 1)
      parts.append((label ? s.token(from).text : "", one ?? ScannedValue(chain: [.unknown], at: from)))
      while from < end - 1, !s.token(from).is(",") { from = s.token(from).is("(") || s.token(from).is("[") || s.token(from).is("{") ? s.closing(from) : from + 1 }
      from += 1
    }
    guard let one = parts.first else { return nil }
    return (ChainPart(name: "", value: parts.count == 1 ? .of(one.value) : .object(parts)), end)
  }

  /// The chain at `start` and where it ends.
  private func expression(_ start: Int, depth: Int = 0) -> (chain: [ChainPart], end: Int)? {
    var p = start
    while ["try", "await"].contains(s.token(p).text) || (["?", "!"].contains(s.token(p).text) && s.token(p - 1).isWord("try")) { p += 1 }
    guard let first = head(p, depth: depth) else { return nil }
    var parts = [first.part]
    p = first.end
    while parts.count < 13 {
      let t = s.token(p)
      if t.is("("), !t.startsLine {
        if parts.count == 1, parts[0].name == "Array" || parts[0].name == "Set" {
          // A list whatever it is made of: `Array(text.utf8)`.
          let from = value(argumentStart(p), depth: depth + 1)
          parts = [ChainPart(name: "", value: .items(ScannedValue(chain: from.map { ScanState.extend($0.chain, .each) } ?? [.unknown], at: from?.at ?? p)))]
        } else {
          parts = ScanState.called(parts, argument(of: parts, at: p, depth: depth), labels: arguments(p))
        }
        p = s.closing(p)
      } else if t.is("["), !t.spaced {
        parts.append(item(p))
        p = s.closing(p)
      } else if (t.is("?") || t.is("!") || (t.is("??") && s.token(p + 1).is("."))) && !t.spaced {
        p += 1
      } else if t.is("<"), !t.spaced, case let end = s.closingAngle(p),
        s.token(end).is("(") || (s.token(end).is(".") && end > p && parts.count == 1 && (Self.holders.contains(parts[0].name) || s.token(end + 1).isWord("self")))
      {
        // `NSCache<NSString, Entry>()` says what it holds.
        if parts.count == 1, parts[0].name.isCapitalized, let held = type(p - 1, end).type {
          if case .named = held {} else { parts = [.typed(held)] }
        }
        p = end
      } else if t.is(".") || t.is("?."), s.token(p + 1).kind == .word || s.token(p + 1).kind == .number {
        if !s.token(p + 1).isWord("self") { parts.append(ChainPart(name: s.token(p + 1).text, isDirect: isDirect(s.token(p + 1).text, p), at: Int32(truncatingIfNeeded: p + 1))) }
        p += 2
      } else if t.is("{"), !t.startsLine, s.bodies.last != p, !parts[parts.count - 1].name.isEmpty {
        parts = ScanState.called(parts, handed(parts, by: p, depth: depth + 1), labels: parts[parts.count - 1].labels ?? trailing(after: p))
        p = s.closing(p)
        while s.token(p).kind == .word, s.token(p + 1).is(":"), s.token(p + 2).is("{") { p = s.closing(p + 2) }
      } else {
        return (parts, p)
      }
    }
    return nil
  }
}
