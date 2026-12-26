import Foundation

/// Regex-based: good enough for highlighting, not a parser.
public enum SyntaxKind: Sendable { case keyword, string, comment, number, type, function, key }

public struct SyntaxToken: Equatable, Sendable {
  public var range: NSRange
  public var kind: SyntaxKind
}

public enum Language: String, Sendable, CaseIterable {
  case swift, typescript, javascript, python, rust, go, shell, json, markdown, yaml, toml, plain
  case c, java, kotlin, csharp, php, ruby, css, html, sql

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
    case "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "metal": return .c
    case "java", "groovy", "gradle": return .java
    case "kt", "kts": return .kotlin
    case "cs": return .csharp
    case "php": return .php
    case "rb", "rake", "gemspec": return .ruby
    case "css", "scss", "less": return .css
    case "html", "htm", "xml", "svg", "plist", "vue", "svelte": return .html
    case "sql": return .sql
    default:
      if ["dockerfile", "makefile", "gnumakefile", ".env", ".gitignore", ".dockerignore"].contains(name) { return .shell }
      if ["gemfile", "rakefile", "podfile", "brewfile"].contains(name) { return .ruby }
      if ["zshrc", "bashrc", ".zshrc", ".bashrc", ".profile"].contains(name) { return .shell }
      return .plain
    }
  }

  /// In spaces, for the Tab key.
  public var indentWidth: Int {
    switch self {
    case .go, .python, .rust, .swift, .c, .java, .kotlin, .csharp, .php: 4
    default: 2
    }
  }
  public var usesHardTabs: Bool { self == .go }

  /// For ⌘/. `close` is empty for a comment that runs to the line's end.
  package var commentMarks: (open: String, close: String)? {
    switch self {
    case .swift, .typescript, .javascript, .rust, .go, .c, .java, .kotlin, .csharp, .php: ("//", "")
    case .python, .shell, .yaml, .toml, .ruby: ("#", "")
    case .sql: ("--", "")
    case .css: ("/*", "*/")
    case .html, .markdown: ("<!--", "-->")
    case .json, .plain: nil
    }
  }

  package var title: String {
    switch self {
    case .typescript: "TypeScript"
    case .javascript: "JavaScript"
    case .c: "C / C++"
    case .csharp: "C#"
    case .json, .yaml, .toml, .php, .css, .html, .sql: rawValue.uppercased()
    case .plain: "Plain text"
    default: rawValue.capitalized
    }
  }
}

public enum Syntax {
  private struct Compiled {
    let primary: NSRegularExpression?
    let primaryKinds: [SyntaxKind]
    let secondary: [(re: NSRegularExpression, kind: SyntaxKind, group: Int)]
  }

  private static func words(_ w: String) -> String {
    "\\b(?:" + w.split(separator: " ").joined(separator: "|") + ")\\b"
  }

  private static let number = "\\b(?:0x[0-9a-fA-F_]+|\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)\\b"
  private static let dq = "\"(?:[^\"\\\\\\n]|\\\\.)*\""
  private static let sq = "'(?:[^'\\\\\\n]|\\\\.)*'"
  private static let slashComment = "//[^\\n]*|/\\*[\\s\\S]*?\\*/"
  private static let hashComment = "#[^\\n]*"

  private static let compiled: [Language: Compiled] = {
    typealias Rule = (pattern: String, kind: SyntaxKind, options: NSRegularExpression.Options, group: Int)
    func r(_ p: String, _ k: SyntaxKind, _ o: NSRegularExpression.Options = [], group: Int = 0) -> Rule {
      (p, k, o, group)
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
    func cLike(_ kw: String) -> [Rule] {
      [
        r(slashComment, .comment), r(dq + "|" + sq + "|`(?:[^`\\\\]|\\\\.)*`", .string),
        r(kw, .keyword), r(number, .number), typeRule, fnRule,
      ]
    }
    let rules: [Language: [Rule]] = [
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
        r(dq + "(?=\\s*:)", .key), r(dq, .string),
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
        r("```[\\s\\S]*?```|~~~[\\s\\S]*?~~~", .string),
        r("^ {0,3}#{1,6}(?:[ \\t][^\\n]*)?$", .keyword, .anchorsMatchLines),
        r("(?m)^ {0,3}>[^\\n]*", .comment, .anchorsMatchLines),
        r("`[^`\\n]+`", .string),
        r("(\\*\\*|__)(?=\\S)[^\\n]*?\\S\\1", .type),
        r("(?<![*\\w])([*_])(?=\\S)[^*_\\n]*?\\S\\1(?![*\\w])", .type),
        r("^\\s*(?:[-*+]\\s+\\[[ xX]\\]|[-*+]|\\d+[.)])\\s", .number, .anchorsMatchLines),
        r("!?\\[[^\\]\\n]*\\]\\([^)\\n]+\\)", .function),
      ],
      .c: [r("^[ \\t]*#[ \\t]*[a-z]+", .key, .anchorsMatchLines)] + cLike(words(
        "if else for while do switch case default break continue return goto struct enum union typedef const static extern inline volatile register void int char float double bool long short unsigned signed sizeof class namespace template typename public private protected virtual override final auto constexpr using new delete this try catch throw operator nullptr true false NULL self super id nil YES NO"
      )),
      .java: cLike(words(
        "import package class interface enum record extends implements public private protected static final abstract synchronized volatile transient native void int long short byte char float double boolean if else for while do switch case default break continue return new this super try catch finally throw throws instanceof var def true false null"
      )),
      .kotlin: cLike(words(
        "import package class interface object enum data sealed open abstract override public private protected internal fun val var if else when for while do break continue return this super try catch finally throw is as in by companion init constructor suspend inline lateinit true false null"
      )),
      .csharp: cLike(words(
        "using namespace class interface struct enum record public private protected internal static readonly const abstract sealed virtual override partial async await void int long short byte char float double decimal bool string object var if else for foreach in while do switch case default break continue return new this base try catch finally throw is as get set out ref params true false null"
      )),
      .php: [r(hashComment, .comment)] + cLike(words(
        "namespace use class interface trait extends implements public private protected static final abstract function fn return if else elseif for foreach as while do switch case default break continue new try catch finally throw echo print require require_once include include_once global const true false null match readonly"
      )) + [r("\\$[A-Za-z_][A-Za-z0-9_]*", .key)],
      .ruby: [
        r(hashComment, .comment), r(dq + "|" + sq, .string),
        r(words(
          "def class module end if elsif else unless case when then while until for in do begin rescue ensure raise return yield break next redo retry self super nil true false and or not require require_relative include extend attr_accessor attr_reader attr_writer lambda proc puts"
        ), .keyword), r(":[a-zA-Z_][A-Za-z0-9_]*", .key), r(number, .number), typeRule, fnRule,
      ],
      .css: [
        r("/\\*[\\s\\S]*?\\*/", .comment), r(dq + "|" + sq, .string), r("@[a-z-]+", .keyword),
        r("([a-z-]+)(?=\\s*:[^{}\\n]*;)", .key, group: 1), r("[.#][A-Za-z_][A-Za-z0-9_-]*(?=[^;{}\\n]*[,{])", .type),
        r("#[0-9a-fA-F]{3,8}\\b|-?\\b\\d+(?:\\.\\d+)?(?:[a-z]+|%)?", .number),
      ],
      .html: [
        r("<!--[\\s\\S]*?-->", .comment), r(dq + "|'[^'<>\\n]*'(?=[\\s/>])", .string),
        r("</?([A-Za-z][A-Za-z0-9:-]*)", .keyword, group: 1), r("\\b([A-Za-z_:@][A-Za-z0-9_:.-]*)(?==)", .key, group: 1),
      ],
      .sql: [
        r("--[^\\n]*|/\\*[\\s\\S]*?\\*/", .comment), r(sq + "|" + dq, .string),
        r(words(
          "select from where join left right inner outer full cross on as and or not in is null order by group having limit offset insert into values update set delete create table alter drop index view primary key foreign references unique default constraint if exists between like distinct union all case when then else end with returning begin commit rollback true false"
        ), .keyword, .caseInsensitive), r(number, .number), fnRule,
      ],
      .plain: [],
    ]

    // Many languages share patterns, so share the compiled expressions. Comments and strings
    // compile together to match the leftmost token.
    var shared: [String: NSRegularExpression] = [:]
    func rx(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
      if options.isEmpty, let re = shared[pattern] { return re }
      let re = try! NSRegularExpression(pattern: pattern, options: options)
      if options.isEmpty { shared[pattern] = re }
      return re
    }
    var res: [Language: Compiled] = [:]
    for (lang, rs) in rules {
      func isPrimary(_ rule: Rule) -> Bool {
        rule.kind == .comment || rule.kind == .string || (lang == .json && rule.kind == .key)
      }
      let primary = rs.filter(isPrimary)
      let pattern = primary.map { "(" + $0.pattern + ")" }.joined(separator: "|")
      let secondary = rs.filter { !isPrimary($0) }
      res[lang] = Compiled(
        primary: primary.isEmpty ? nil : rx(pattern), primaryKinds: primary.map(\.kind),
        secondary: secondary.map { (rx($0.pattern, $0.options), $0.kind, $0.group) })
    }
    return res
  }()

  /// Only reports tokens inside `range` (full text when nil), sorted by location. Comments and
  /// strings are lexed left to right; other rules fill the gaps.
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
      out.append(SyntaxToken(range: r, kind: k))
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
