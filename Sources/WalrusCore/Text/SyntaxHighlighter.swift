import Foundation

/// A tiny regex-free-ish tokenizer for common languages: keywords, strings, comments,
/// numbers, (types, function calls). Good enough for chat code blocks, fast, and pure.
public enum SyntaxHighlighter {
  public enum Kind: Sendable { case plain, keyword, string, comment, number, type, function }
  public struct Token: Equatable, Sendable {
    public var kind: Kind
    public var text: String
    public init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }
  }

  struct Lang {
    var keywords: Set<String>
    var lineComment: [String]
    var blockComment: (String, String)?
    var quotes: [Character]
    var tripleQuote: Bool = false
    var typesCapitalized = true
    var functions = true
  }

  static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

  static let langs: [String: Lang] = {
    let swift = Lang(
      keywords: words("import let var func class struct enum protocol extension if else guard switch case default for while repeat return break continue in is as try catch throw throws rethrows async await actor init deinit self Self super nil true false static private public internal fileprivate open final override where some any inout defer typealias associatedtype subscript lazy weak unowned mutating nonisolated @MainActor @State @Binding @Environment @Observable"),
      lineComment: ["//"], blockComment: ("/*", "*/"), quotes: ["\""], tripleQuote: true)
    let ts = Lang(
      keywords: words("import export from const let var function class interface type enum extends implements new return if else for while do switch case default break continue try catch finally throw async await yield typeof instanceof in of delete void null undefined true false this super static public private protected readonly as default declare namespace abstract"),
      lineComment: ["//"], blockComment: ("/*", "*/"), quotes: ["\"", "'", "`"])
    let py = Lang(
      keywords: words("import from as def class return if elif else for while in not and or is None True False try except finally raise with lambda yield pass break continue global nonlocal async await del assert self"),
      lineComment: ["#"], blockComment: nil, quotes: ["\"", "'"], tripleQuote: true)
    let rust = Lang(
      keywords: words("fn let mut const static struct enum impl trait pub use mod crate self Self super if else match for while loop return break continue in as ref move where async await dyn unsafe type true false Some None Ok Err"),
      lineComment: ["//"], blockComment: ("/*", "*/"), quotes: ["\""])
    let go = Lang(
      keywords: words("package import func var const type struct interface map chan go defer return if else for range switch case default break continue select fallthrough nil true false make new len cap append"),
      lineComment: ["//"], blockComment: ("/*", "*/"), quotes: ["\"", "`"])
    let sh = Lang(
      keywords: words("if then else elif fi for while do done case esac in function return exit export local set unset echo cd source alias"),
      lineComment: ["#"], blockComment: nil, quotes: ["\"", "'"], typesCapitalized: false, functions: false)
    let json = Lang(
      keywords: words("true false null"), lineComment: [], blockComment: nil, quotes: ["\""],
      typesCapitalized: false, functions: false)
    var m: [String: Lang] = [:]
    m["swift"] = swift
    for k in ["ts", "typescript", "tsx", "js", "javascript", "jsx", "mjs"] { m[k] = ts }
    for k in ["py", "python"] { m[k] = py }
    for k in ["rs", "rust"] { m[k] = rust }
    for k in ["go", "golang"] { m[k] = go }
    for k in ["sh", "bash", "zsh", "shell", "console"] { m[k] = sh }
    for k in ["json", "jsonc"] { m[k] = json }
    return m
  }()

  public static func supports(_ lang: String) -> Bool { langs[lang.lowercased()] != nil }

  public static func tokenize(_ code: String, lang: String) -> [Token] {
    guard let l = langs[lang.lowercased()] else { return [Token(.plain, code)] }
    let s = Array(code)
    var out: [Token] = []
    var plain = ""
    func flush() { if !plain.isEmpty { out.append(Token(.plain, plain)); plain = "" } }
    func emit(_ k: Kind, _ t: String) { flush(); out.append(Token(k, t)) }
    /// Patterns are split into characters once up front: converting one per position
    /// allocated an array for every character of every code block.
    func has(_ a: [Character], at i: Int) -> Bool {
      guard i + a.count <= s.count else { return false }
      for j in 0..<a.count where s[i + j] != a[j] { return false }
      return true
    }
    let lineComments = l.lineComment.map(Array.init)
    let blockComment = l.blockComment.map { (Array($0.0), Array($0.1)) }
    var i = 0
    while i < s.count {
      let c = s[i]
      // comments
      if lineComments.contains(where: { has($0, at: i) }) {
        var j = i
        while j < s.count, s[j] != "\n" { j += 1 }
        emit(.comment, String(s[i..<j]))
        i = j
        continue
      }
      if let (open, close) = blockComment, has(open, at: i) {
        var j = i + open.count
        while j < s.count, !has(close, at: j) { j += 1 }
        j = min(s.count, j + close.count)
        emit(.comment, String(s[i..<j]))
        i = j
        continue
      }
      // strings
      if l.quotes.contains(c) {
        let q = [Character](repeating: c, count: 3)
        if l.tripleQuote, has(q, at: i) {
          var j = i + 3
          while j < s.count, !has(q, at: j) { j += 1 }
          j = min(s.count, j + 3)
          emit(.string, String(s[i..<j]))
          i = j
          continue
        }
        var j = i + 1
        while j < s.count, s[j] != c {
          if s[j] == "\\" { j += 1 }
          if c != "`", j < s.count, s[j] == "\n" { break }
          j += 1
        }
        j = min(s.count, j + 1)
        emit(.string, String(s[i..<j]))
        i = j
        continue
      }
      // numbers
      if c.isNumber, i == 0 || !(s[i - 1].isLetter || s[i - 1] == "_") {
        var j = i
        while j < s.count, s[j].isNumber || s[j].isLetter || s[j] == "." || s[j] == "_" { j += 1 }
        emit(.number, String(s[i..<j]))
        i = j
        continue
      }
      // identifiers
      if c.isLetter || c == "_" || c == "@" {
        var j = i + 1
        while j < s.count, s[j].isLetter || s[j].isNumber || s[j] == "_" { j += 1 }
        let w = String(s[i..<j])
        if l.keywords.contains(w) {
          emit(.keyword, w)
        } else if l.typesCapitalized, c.isUppercase {
          emit(.type, w)
        } else if l.functions, j < s.count, s[j] == "(" {
          emit(.function, w)
        } else {
          plain += w
        }
        i = j
        continue
      }
      plain.append(c)
      i += 1
    }
    flush()
    return out
  }
}
