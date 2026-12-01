import Foundation

/// Regex-based syntax tokenizer (good enough for highlighting, not a parser).
public enum SyntaxKind: Sendable { case keyword, string, comment, number, type, function, key }

public struct SyntaxToken: Equatable, Sendable {
  public var range: NSRange
  public var kind: SyntaxKind
  public init(_ range: NSRange, _ kind: SyntaxKind) {
    self.range = range
    self.kind = kind
  }
}

public enum Language: String, Sendable, CaseIterable {
  case swift, typescript, javascript, python, rust, go, shell, json, markdown, yaml, toml, plain

  public static func detect(path: String) -> Language {
    let name = (path as NSString).lastPathComponent.lowercased()
    switch (name as NSString).pathExtension {
    case "swift": return .swift
    case "ts", "tsx", "mts", "cts": return .typescript
    case "js", "jsx", "mjs", "cjs": return .javascript
    case "py": return .python
    case "rs": return .rust
    case "go": return .go
    case "sh", "bash", "zsh": return .shell
    case "json", "jsonc": return .json
    case "md", "markdown": return .markdown
    case "yml", "yaml": return .yaml
    case "toml": return .toml
    default:
      if ["zshrc", "bashrc", ".zshrc", ".bashrc", ".profile"].contains(name) { return .shell }
      return .plain
    }
  }

  /// Indent width (spaces) for the Tab key.
  public var indentWidth: Int {
    switch self {
    case .go: 4
    case .python, .rust, .swift: 4
    default: 2
    }
  }
  public var usesHardTabs: Bool { self == .go }
}

public enum Syntax {
  private struct Rule {
    let re: NSRegularExpression
    let kind: SyntaxKind
    let group: Int
  }

  private static func rx(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
    try! NSRegularExpression(pattern: p, options: o)
  }

  private static func words(_ w: String) -> String {
    "\\b(?:" + w.split(separator: " ").joined(separator: "|") + ")\\b"
  }

  private static let number = "\\b(?:0x[0-9a-fA-F_]+|\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)\\b"
  private static let dq = "\"(?:[^\"\\\\\\n]|\\\\.)*\""
  private static let sq = "'(?:[^'\\\\\\n]|\\\\.)*'"
  private static let slashComment = "//[^\\n]*|/\\*[\\s\\S]*?\\*/"
  private static let hashComment = "#[^\\n]*"

  // Order matters: earlier rules win overlaps (comments/strings first).
  private static let rules: [Language: [Rule]] = {
    func r(_ p: String, _ k: SyntaxKind, _ o: NSRegularExpression.Options = [], group: Int = 0) -> Rule {
      Rule(re: rx(p, o), kind: k, group: group)
    }
    let swiftKW = words(
      "import func var let if else guard return switch case default for while in do try catch throw throws rethrows class struct enum protocol extension init deinit self Self super static private fileprivate internal public open final override mutating nonisolated async await actor some any where is as nil true false typealias associatedtype subscript defer break continue inout lazy weak unowned"
    )
    let jsKW = words(
      "import export from default function const let var if else return switch case for while do break continue try catch finally throw new class extends super this async await yield typeof instanceof in of void delete null undefined true false static get set interface type enum implements readonly public private protected abstract as"
    )
    let pyKW = words(
      "def class return if elif else for while in not and or is import from as with try except finally raise pass break continue lambda yield global nonlocal None True False async await assert del"
    )
    let rustKW = words(
      "fn let mut if else match for while loop in return struct enum impl trait pub use mod crate self Self super const static ref move async await dyn where as break continue type unsafe true false"
    )
    let goKW = words(
      "package import func var const type struct interface map chan if else for range switch case default return go defer select break continue fallthrough nil true false"
    )
    let shKW = words(
      "if then else elif fi for while do done case esac function in return exit export local readonly echo cd set unset source"
    )
    let typeRule = r("\\b[A-Z][A-Za-z0-9_]*\\b", .type)
    let fnRule = r("\\b([a-z_][A-Za-z0-9_]*)(?=\\()", .function, group: 1)
    func cLike(_ kw: String, extra: [Rule] = []) -> [Rule] {
      [
        r(slashComment, .comment), r(dq + "|" + sq + "|`(?:[^`\\\\]|\\\\.)*`", .string),
        r(kw, .keyword), r(number, .number), typeRule, fnRule,
      ] + extra
    }
    return [
      .swift: [
        r(slashComment, .comment), r("\"\"\"[\\s\\S]*?\"\"\"|" + dq, .string),
        r(swiftKW, .keyword), r(number, .number), typeRule, fnRule,
      ],
      .typescript: cLike(jsKW),
      .javascript: cLike(jsKW),
      .rust: [
        r(slashComment, .comment), r(dq, .string), r("'[^'\\\\\\n]'", .string),
        r(rustKW, .keyword), r(number, .number), typeRule, fnRule,
      ],
      .go: cLike(goKW),
      .python: [
        r(hashComment, .comment), r("\"\"\"[\\s\\S]*?\"\"\"|'''[\\s\\S]*?'''|" + dq + "|" + sq, .string),
        r(pyKW, .keyword), r(number, .number), typeRule, fnRule,
      ],
      .shell: [
        r(hashComment, .comment), r(dq + "|" + sq, .string), r(shKW, .keyword),
        r("\\$\\{?[A-Za-z_][A-Za-z0-9_]*\\}?", .type), r(number, .number),
      ],
      .json: [
        r("\"(?:[^\"\\\\\\n]|\\\\.)*\"(?=\\s*:)", .key), r(dq, .string),
        r("\\b(?:true|false|null)\\b", .keyword), r("-?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?", .number),
      ],
      .yaml: [
        r(hashComment, .comment), r("^\\s*-?\\s*([A-Za-z0-9_.\\-\"']+)(?=\\s*:)", .key, .anchorsMatchLines, group: 1),
        r(dq + "|" + sq, .string), r("\\b(?:true|false|null|yes|no)\\b", .keyword), r(number, .number),
      ],
      .toml: [
        r(hashComment, .comment), r("^\\s*\\[[^\\]\\n]+\\]", .type, .anchorsMatchLines),
        r("^\\s*([A-Za-z0-9_.\\-]+)(?=\\s*=)", .key, .anchorsMatchLines, group: 1),
        r(dq + "|" + sq, .string), r("\\b(?:true|false)\\b", .keyword), r(number, .number),
      ],
      .markdown: [
        r("```[\\s\\S]*?```", .string), r("^#{1,6} [^\\n]*", .keyword, .anchorsMatchLines),
        r("`[^`\\n]+`", .string), r("\\*\\*[^*\\n]+\\*\\*", .type), r("^\\s*(?:[-*+]|\\d+\\.) ", .number, .anchorsMatchLines),
        r("\\[[^\\]\\n]+\\]\\([^)\\n]+\\)", .function),
      ],
      .plain: [],
    ]
  }()

  private struct Compiled {
    let primary: NSRegularExpression?  // comments + strings, lexed left to right in one pass
    let primaryKinds: [SyntaxKind]
    let secondary: [Rule]
  }

  private static let compiled: [Language: Compiled] = {
    var res: [Language: Compiled] = [:]
    for (lang, rs) in rules {
      let isPrim = { (r: Rule) in r.kind == .comment || r.kind == .string || (lang == .json && r.kind == .key) }
      let prim = rs.filter(isPrim)
      let pattern = prim.map { "(" + $0.re.pattern + ")" }.joined(separator: "|")
      // Multi-line rules (e.g. markdown headings) carry options; primary ones don't need any.
      res[lang] = Compiled(
        primary: prim.isEmpty ? nil : rx(pattern), primaryKinds: prim.map(\.kind),
        secondary: rs.filter { !isPrim($0) })
    }
    return res
  }()

  /// Tokenize `text`, only reporting tokens inside `range` (full text when nil).
  /// Comments/strings are lexed left to right; other rules fill the gaps. Sorted by location.
  public static func tokenize(_ text: String, language: Language, range: NSRange? = nil) -> [SyntaxToken] {
    guard let c = compiled[language] else { return [] }
    let ns = text as NSString
    let scan = range ?? NSRange(location: 0, length: ns.length)
    var covered = [Bool](repeating: false, count: scan.length)
    var out: [SyntaxToken] = []
    func add(_ r: NSRange, _ k: SyntaxKind) {
      let lo = r.location - scan.location, hi = lo + r.length
      guard r.length > 0, lo >= 0, hi <= covered.count else { return }
      if covered[lo..<hi].contains(true) { return }
      for i in lo..<hi { covered[i] = true }
      out.append(SyntaxToken(r, k))
    }
    if let p = c.primary {
      p.enumerateMatches(in: text, options: [], range: scan) { m, _, _ in
        guard let m else { return }
        for (i, k) in c.primaryKinds.enumerated() where m.range(at: i + 1).location != NSNotFound {
          add(m.range(at: i + 1), k)
          break
        }
      }
    }
    for rule in c.secondary {
      rule.re.enumerateMatches(in: text, options: [], range: scan) { m, _, _ in
        if let m { add(m.range(at: rule.group), rule.kind) }
      }
    }
    return out.sorted { $0.range.location < $1.range.location }
  }
}
