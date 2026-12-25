import Foundation

/// One token of source, enough to find declarations and references. Comments are dropped.
struct CodeToken: Sendable {
  enum Kind: Sendable {
    case word, mark, string, number
    /// The name of a component in markup: `<Sidebar`.
    case tag
    /// Past the last one. No loop over tokens of some kind can go on into it.
    case end
  }
  var kind: Kind
  var text: String
  /// 1-based.
  var line: Int
  /// First on its line, which is what ends a statement in Swift and in script without `;`.
  var startsLine: Bool
  /// Whitespace before it: tells `a ? .b` from `a?.b`.
  var spaced: Bool
  /// How many tokens of the same string follow a Swift string: what it interpolates.
  var inside: Int32 = 0

  func `is`(_ mark: String) -> Bool { kind == .mark && text == mark }
  func isWord(_ word: String) -> Bool { kind == .word && text == word }
}

/// Splits Swift, TypeScript and JavaScript into tokens. Unlike `Syntax`, which colors with
/// regular expressions, it follows string interpolation, template strings, regex literals and
/// JSX: one brace taken from the wrong side of a string would shift every scope after it.
struct CodeLexer {
  enum Dialect { case swift, script, markup }

  private let source: [UInt8]
  private let dialect: Dialect
  /// `<` can open an element (`.tsx`, `.jsx`, `.js`).
  private let jsx: Bool
  private var i = 0
  private var line = 1
  private var fresh = true
  private var spaced = false
  /// Broken input can nest without end, and this recurses.
  private var depth = 0
  private var out: [CodeToken] = []
  /// For each open `(`, whether it follows `if`, `while` or `for`: a value can start after its `)`.
  private var heads: [Bool] = []
  private var closedHead = false
  /// A `<` was taken for an element that never ended, so the rest of the file has none.
  private var noElements = false

  static func tokens(_ text: String, dialect: Dialect, jsx: Bool = false) -> [CodeToken] {
    var lexer = CodeLexer(source: Array(text.utf8), dialect: dialect, jsx: jsx)
    if dialect == .markup { lexer.markup() } else { lexer.run(until: nil) }
    return lexer.out
  }

  private init(source: [UInt8], dialect: Dialect, jsx: Bool) {
    self.source = source
    self.dialect = dialect
    self.jsx = jsx
    out.reserveCapacity(source.count / 5)
  }

  // MARK: Reading

  private func at(_ offset: Int = 0) -> UInt8 {
    let p = i + offset
    return p >= 0 && p < source.count ? source[p] : 0
  }

  private func has(_ s: StaticString) -> Bool {
    let n = s.utf8CodeUnitCount
    guard i + n <= source.count else { return false }
    for k in 0..<n where source[i + k] != s.utf8Start[k] { return false }
    return true
  }

  private mutating func step() {
    if at() == 10 {
      line += 1
      fresh = true
    }
    i += 1
  }

  private mutating func skip(_ n: Int) { for _ in 0..<n where i < source.count { step() } }

  private mutating func emit(_ kind: CodeToken.Kind, _ text: String) {
    out.append(CodeToken(kind: kind, text: text, line: line, startsLine: fresh, spaced: spaced || fresh))
    fresh = false
    spaced = false
  }

  private static func isStart(_ c: UInt8) -> Bool {
    (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c == 36 || c >= 128
  }
  private static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
  private static func isPart(_ c: UInt8) -> Bool { isStart(c) || isDigit(c) }

  private mutating func word() -> String {
    let start = i
    while i < source.count, Self.isPart(source[i]) { i += 1 }
    return String(decoding: source[start..<i], as: UTF8.self)
  }

  // MARK: Code

  /// Reads up to the unmatched `close`, left for the caller, or to the end.
  private mutating func run(until close: UInt8?) {
    depth += 1
    defer { depth -= 1 }
    guard depth < 200 else {
      i = source.count
      return
    }
    let open: UInt8 = close == 41 ? 40 : 123
    var nested = 0
    while i < source.count {
      let c = at()
      if c == 10 || c == 32 || c == 9 || c == 13 {
        spaced = true
        step()
        continue
      }
      if let close {
        if c == open { nested += 1 }
        if c == close {
          if nested == 0 { return }
          nested -= 1
        }
      }
      if c == 47, at(1) == 47 {
        while i < source.count, at() != 10 { i += 1 }
        continue
      }
      if c == 47, at(1) == 42 {
        blockComment()
        continue
      }
      if Self.isDigit(c) {
        let start = i
        while Self.isPart(at()) || (at() == 46 && Self.isDigit(at(1))) { i += 1 }
        emit(.number, String(decoding: source[start..<i], as: UTF8.self))
        continue
      }
      if Self.isStart(c) {
        emit(.word, word())
        continue
      }
      if dialect == .swift ? swiftLiteral(c) : scriptLiteral(c) { continue }
      mark()
    }
  }

  private mutating func blockComment() {
    var level = 0
    repeat {
      if has("/*") {
        // Only Swift nests them.
        level = dialect == .swift ? level + 1 : 1
        skip(2)
      } else if has("*/") {
        level -= 1
        skip(2)
      } else {
        step()
      }
    } while level > 0 && i < source.count
    spaced = true
  }

  private static let marks: [StaticString] = [
    "===", "!==", "...", "..<", "**=", "&&=", "||=", "??=", "=>", "->", "==", "!=", "<=", "&&", "||", "??", "?.", "+=",
    "-=", "*=", "/=", "::",
  ]

  private static let headKeywords: Set<String> = ["if", "while", "for", "with"]
  private static let beforeRegex: Set<String> = ["=", "(", ",", ":"]

  private mutating func mark() {
    // The second character of any of them, so most are told by one look.
    let next = at(1)
    let long = next == 61 || next == 46 || next == 60 || next == 62 || next == 38 || next == 124 || next == 63 || next == 58 || next == 42
    for m in Self.marks where long && has(m) {
      emit(.mark, m.description)
      i += m.utf8CodeUnitCount
      return
    }
    if at() == 40 {
      heads.append(out.last.map { $0.kind == .word && Self.headKeywords.contains($0.text) } ?? false)
    } else if at() == 41 {
      closedHead = heads.popLast() ?? false
    }
    emit(.mark, String(UnicodeScalar(at())))
    step()
  }

  // MARK: Swift literals

  private mutating func swiftLiteral(_ c: UInt8) -> Bool {
    if c == 96 {  // `name`
      i += 1
      emit(.word, word())
      if at() == 96 { i += 1 }
      return true
    }
    var hashes = 0
    while at(hashes) == 35 { hashes += 1 }
    if hashes > 0, at(hashes) == 47 {  // #/regex/#
      skip(hashes + 1)
      while i < source.count, !(at() == 47 && closes(hashes, 1)) { step() }
      skip(1 + hashes)
      emit(.string, "")
      return true
    }
    // `/[{"]/`: a bare regex, where a value starts and with no space after the slash.
    if c == 47, at(1) != 32, let last = out.last, last.kind == .mark, Self.beforeRegex.contains(last.text) { return regex() }
    guard at(hashes) == 34 else { return false }
    let long = at(hashes + 1) == 34 && at(hashes + 2) == 34
    let quotes = long ? 3 : 1
    let first = out.count
    var last: Int?
    emit(.string, "")
    skip(hashes + quotes)
    while i < source.count {
      if at() == 34, !long || has("\"\"\""), closes(hashes, quotes) {
        skip(quotes + hashes)
        break
      }
      if at() == 92, closes(hashes, 1) {
        if at(1 + hashes) == 40 {
          skip(2 + hashes)
          run(until: 41)
          skip(1)
          last = out.count
          emit(.string, "")
        } else {
          skip(2 + hashes)
        }
        continue
      }
      if at() == 10, !long { break }
      step()
    }
    if let last { out[first].inside = Int32(clamping: last - first) }
    return true
  }

  private func closes(_ hashes: Int, _ offset: Int) -> Bool {
    for k in 0..<hashes where at(offset + k) != 35 { return false }
    return true
  }

  // MARK: Script literals

  private static let beforeValue: Set<String> = [
    "return", "typeof", "case", "in", "of", "delete", "void", "throw", "new", "else", "do", "await", "yield", "default",
    "extends", "instanceof",
  ]

  /// Whether a value can start here: `/` is then a regex, not a division, and `<` an element,
  /// not a comparison.
  private var expectsValue: Bool {
    guard let last = out.last else { return true }
    switch last.kind {
    case .word: return Self.beforeValue.contains(last.text)
    case .mark: return last.text == ")" ? closedHead : last.text != "]" && last.text != "}"
    case .string, .number, .tag, .end: return false
    }
  }

  private mutating func scriptLiteral(_ c: UInt8) -> Bool {
    switch c {
    case 34, 39:
      let start = i + 1
      i += 1
      while i < source.count, at() != c, at() != 10 { skip(at() == 92 ? 2 : 1) }
      emit(.string, String(decoding: source[min(start, i)..<i], as: UTF8.self))
      if at() == c { i += 1 }
      return true
    case 96:
      emit(.string, "")
      i += 1
      while i < source.count, at() != 96 {
        if at() == 92 {
          skip(2)
        } else if has("${") {
          skip(2)
          // A value starts here, whatever came before.
          emit(.mark, "(")
          run(until: 125)
          emit(.mark, ")")
          skip(1)
        } else {
          step()
        }
      }
      skip(1)
      emit(.string, "")
      return true
    case 47 where expectsValue:
      return regex()
    case 60 where jsx && !noElements && expectsValue && opensElement():
      // Generics can look like an element. One that never ends wasn't, and would take the rest
      // of the file with it.
      let start = (i, line, fresh, spaced, out.count, heads)
      if !element() {
        noElements = true
        (i, line, fresh, spaced) = (start.0, start.1, start.2, start.3)
        out.removeLast(out.count - start.4)
        heads = start.5
        return false
      }
      return true
    case 35 where i == 0 && at(1) == 33:  // #!
      while i < source.count, at() != 10 { i += 1 }
      return true
    case 35 where Self.isStart(at(1)):  // #private
      i += 1
      emit(.word, "#" + word())
      return true
    default: return false
    }
  }

  private mutating func regex() -> Bool {
    var p = i + 1
    var inClass = false
    while p < source.count, source[p] != 10 {
      let c = source[p]
      if c == 92 { p += 1 } else if c == 91 { inClass = true } else if c == 93 { inClass = false } else if c == 47, !inClass {
        i = p + 1
        while Self.isPart(at()) { i += 1 }
        emit(.string, "")
        return true
      }
      p += 1
    }
    return false
  }

  // MARK: JSX

  private func opensElement() -> Bool {
    var p = i + 1
    guard p < source.count else { return false }
    if source[p] == 62 { return true }
    guard Self.isStart(source[p]) else { return false }
    while p < source.count, Self.isPart(source[p]) { p += 1 }
    // `<T,>(x: T)`, `<T extends U>(…)` and `<T>(x: T)` are generic functions.
    while p < source.count, source[p] == 32 { p += 1 }
    guard p < source.count else { return false }
    if source[p] == 44 || source[p] == 61 { return false }
    if source[p] == 62, p + 1 < source.count, source[p + 1] == 40 { return false }
    if source[(i + 1)...].starts(with: Self.constPrefix) { return false }
    return !source[p...].starts(with: Self.extendsPrefix)
  }

  private static let constPrefix = Array("const ".utf8)
  private static let extendsPrefix = Array("extends ".utf8)

  /// Reads an element, and says whether it ended.
  private mutating func element() -> Bool {
    depth += 1
    defer { depth -= 1 }
    guard depth < 200 else { return false }
    i += 1
    tagName()
    if at() == 60 { typeArguments() }
    // Attributes. Their names refer to nothing here; their values can.
    while i < source.count, at() != 62 {
      if has("/>") {
        i += 2
        emit(.string, "")
        return true
      }
      switch at() {
      case 34, 39:
        let quote = at()
        step()
        while i < source.count, at() != quote { step() }
        step()
      case 123: braces()
      case 47 where at(1) == 42: blockComment()
      case 47 where at(1) == 47:
        while i < source.count, at() != 10 { i += 1 }
      default: step()
      }
    }
    i += 1
    while i < source.count {
      if at() == 123 {
        braces()
      } else if has("</") {
        while i < source.count, at() != 62 { step() }
        guard i < source.count else { return false }
        i += 1
        // The whole element is one value, so what follows isn't read as another.
        emit(.string, "")
        return true
      } else if at() == 60, at(1) == 62 || Self.isStart(at(1)) {
        guard element() else { return false }
      } else {
        step()
      }
    }
    return false
  }

  /// `<Select<Option> value={…}>`
  private mutating func typeArguments() {
    var level = 0
    repeat {
      if at() == 60 { level += 1 } else if at() == 62, at(-1) != 61 { level -= 1 }
      step()
    } while level > 0 && i < source.count
  }

  private mutating func tagName() {
    guard Self.isStart(at()) else { return }
    let name = word()
    if name.isCapitalized || at() == 46 { emit(.tag, name) }
    while at() == 46 {
      emit(.mark, ".")
      i += 1
      emit(.word, word())
    }
  }

  private mutating func braces(markup: Bool = false) {
    emit(.mark, "{")
    i += 1
    if markup, [35, 58, 47, 64].contains(at()) {  // {#if …}, {:else}, {/if}, {@html …}
      i += 1
      _ = word()
    }
    run(until: 125)
    emit(.mark, "}")
    skip(1)
  }

  // MARK: Svelte and Vue

  /// A component file: its `<script>` is code, and its markup refers to components and to
  /// whatever is in braces.
  private mutating func markup() {
    while i < source.count {
      if has("<!--") {
        while i < source.count, !has("-->") { step() }
        skip(3)
      } else if has("<style") {
        while i < source.count, !has("</style") { step() }
        skip(7)
      } else if has("<script") {
        while i < source.count, at() != 62 { step() }
        skip(1)
        var end = i
        while end < source.count, !source[end...].starts(with: Self.scriptEnd) { end += 1 }
        let text = String(decoding: source[i..<end], as: UTF8.self)
        for var token in Self.tokens(text, dialect: .script) {
          token.line += line - 1
          out.append(token)
        }
        while i < end { step() }
        skip(8)
        fresh = true
        emit(.mark, ";")
      } else if at() == 60, Self.isStart(at(1)) {
        i += 1
        tagName()
      } else if at() == 123 {
        braces(markup: true)
      } else {
        step()
      }
    }
  }

  private static let scriptEnd = Array("</script".utf8)
}
