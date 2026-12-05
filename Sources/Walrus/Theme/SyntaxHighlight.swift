import Foundation
import SwiftUI

/// Lightweight, cached syntax highlighter for code blocks and the Files panel.
/// Designed to stay fast while streaming and never depend on external libraries.
enum SyntaxHighlight {
  private final class Box {
    let value: AttributedString
    init(_ v: AttributedString) { value = v }
  }
  nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
    let c = NSCache<NSString, Box>()
    c.countLimit = 600
    return c
  }()

  /// Token colors for the active theme. Dark themes keep the original pastels (tuned to
  /// Theme.raised / Theme.bg); light themes get deeper, GitHub-light-style tones.
  struct Colors {
    let keyword, string, comment, number, type, attr, key: Color
    /// Foreground for inline `code` spans in markdown.
    let inlineCode: Color

    static let dark = Colors(
      keyword: Color(hex: 0xE0C2F3), string: Color(hex: 0xA1DC95), comment: Color(hex: 0xC8CDD6),
      number: Color(hex: 0xF8C38F), type: Color(hex: 0x8ED5FF), attr: Color(hex: 0xEEC5A7),
      key: Color(hex: 0x89DDFF), inlineCode: Color(hex: 0xD8DEE9))
    static let light = Colors(
      keyword: Color(hex: 0x7535A5), string: Color(hex: 0x14622A), comment: Color(hex: 0x4E5661),
      number: Color(hex: 0x864300), type: Color(hex: 0x0A5792), attr: Color(hex: 0x884119),
      key: Color(hex: 0x0550AE), inlineCode: Color(hex: 0x3A3A44))

    static var current: Colors { Theme.isLight ? light : dark }
  }

  static func language(forPath path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "swift": return "swift"
    case "ts", "tsx", "mts", "cts": return "ts"
    case "js", "jsx", "mjs", "cjs": return "js"
    case "py": return "python"
    case "rs": return "rust"
    case "go": return "go"
    case "json", "jsonl": return "json"
    case "sh", "bash", "zsh": return "sh"
    case "yml", "yaml": return "yaml"
    case "c", "h", "cpp", "cc", "hpp", "m", "mm": return "c"
    case "html", "xml", "svg": return "html"
    case "css", "scss": return "css"
    case "sql": return "sql"
    case "md", "markdown": return "md"
    default: return ext
    }
  }

  static func highlight(_ code: String, language rawLang: String, cacheResult: Bool = true) -> AttributedString {
    // Avoid expensive work on massive files
    if code.isEmpty || code.utf8.count > 80_000 {
      var a = AttributedString(code)
      a.foregroundColor = Theme.text
      return a
    }
    let lang = normalize(rawLang)
    if !cacheResult { return render(code, lang: lang) }
    // Colors are baked into the result, so key by theme too (no stale colors after a switch).
    let cacheKey = "\(Theme.palette.id)|\(lang)|\(code.hashValue)|\(code.utf8.count)" as NSString
    if let hit = cache.object(forKey: cacheKey) { return hit.value }

    let out = render(code, lang: lang)
    cache.setObject(Box(out), forKey: cacheKey)
    return out
  }

  /// Highlights a code block that is still streaming (its fence hasn't closed).
  ///
  /// The message is re-parsed on every flush, and highlighting the whole open block each
  /// time made a long code block quadratic. Only the completed lines are highlighted, and
  /// that result is reused until another line completes; the partial last line is
  /// appended plain. The closed block is highlighted (and cached) as a whole.
  static func highlightStreaming(_ lines: [String], language: String) -> AttributedString {
    guard let partial = lines.last else { return AttributedString() }
    let complete = lines.dropLast().joined(separator: "\n")
    let key = "\(Theme.palette.id)|\(normalize(language))|\(complete.hashValue)|\(complete.utf8.count)" as NSString
    var out: AttributedString
    if complete.isEmpty {
      out = AttributedString()
    } else if let hit = streamingCache.object(forKey: key) {
      out = hit.value
    } else {
      out = highlight(complete, language: language, cacheResult: false)
      streamingCache.setObject(Box(out), forKey: key)
    }
    // By line count, not `complete.isEmpty`: a first completed line that is blank still
    // needs its newline before the partial line.
    var tail = AttributedString((lines.count > 1 ? "\n" : "") + partial)
    tail.foregroundColor = Theme.text
    out.append(tail)
    return out
  }

  /// Completed lines of open code blocks. Each new line supersedes the last entry, so a
  /// few slots cover the blocks streaming at once without keeping every prefix.
  nonisolated(unsafe) private static let streamingCache: NSCache<NSString, Box> = {
    let c = NSCache<NSString, Box>()
    c.countLimit = 16
    return c
  }()

  private static func normalize(_ raw: String) -> String {
    let l = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch l {
    case "typescript", "tsx", "ts": return "ts"
    case "javascript", "jsx", "js": return "js"
    case "py", "python", "python3": return "python"
    case "rs", "rust": return "rust"
    case "golang", "go": return "go"
    case "bash", "zsh", "shell", "sh": return "sh"
    case "yml", "yaml": return "yaml"
    case "c", "cpp", "c++", "objc", "h": return "c"
    default: return l
    }
  }

  private static func keywords(for lang: String) -> Set<String> {
    switch lang {
    case "swift":
      return [
        "import", "struct", "class", "enum", "protocol", "extension", "actor", "func", "var",
        "let", "if", "else", "guard", "switch", "case", "default", "for", "in", "while", "repeat",
        "return", "throw", "throws", "try", "catch", "do", "break", "continue", "where", "as",
        "is", "nil", "true", "false", "self", "Self", "super", "init", "deinit", "public",
        "private", "fileprivate", "internal", "open", "static", "final", "override", "mutating",
        "async", "await", "some", "any", "typealias", "associatedtype", "defer", "weak", "unowned",
        "inout", "nonisolated", "isolated",
      ]
    case "ts", "js":
      return [
        "import", "export", "from", "default", "const", "let", "var", "function", "return", "if",
        "else", "switch", "case", "for", "of", "in", "while", "do", "break", "continue", "class",
        "extends", "implements", "interface", "type", "enum", "new", "this", "super", "try",
        "catch", "finally", "throw", "async", "await", "yield", "true", "false", "null",
        "undefined", "typeof", "instanceof", "as", "readonly", "public", "private", "protected",
      ]
    case "python":
      return [
        "import", "from", "as", "def", "class", "return", "if", "elif", "else", "for", "in",
        "while", "break", "continue", "pass", "try", "except", "finally", "raise", "with",
        "yield", "lambda", "and", "or", "not", "is", "None", "True", "False", "async", "await",
        "global", "nonlocal", "assert", "del", "match", "case",
      ]
    case "rust":
      return [
        "use", "mod", "pub", "fn", "let", "mut", "const", "static", "struct", "enum", "trait",
        "impl", "for", "in", "if", "else", "match", "while", "loop", "break", "continue",
        "return", "where", "as", "ref", "move", "async", "await", "unsafe", "extern", "crate",
        "self", "Self", "super", "true", "false", "type", "dyn",
      ]
    case "go":
      return [
        "package", "import", "func", "var", "const", "type", "struct", "interface", "map", "chan",
        "if", "else", "switch", "case", "default", "for", "range", "return", "defer", "go",
        "select", "break", "continue", "fallthrough", "true", "false", "nil",
      ]
    case "sh":
      return [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
        "esac", "function", "local", "export", "return", "exit", "set", "unset", "true", "false",
      ]
    case "c":
      return [
        "include", "define", "if", "else", "for", "while", "do", "switch", "case", "default",
        "break", "continue", "return", "struct", "enum", "union", "typedef", "const", "static",
        "extern", "void", "int", "char", "float", "double", "bool", "long", "short", "unsigned",
        "signed", "sizeof", "class", "namespace", "template", "typename", "public", "private",
        "protected", "virtual", "override", "auto", "nullptr", "true", "false", "NULL",
      ]
    case "sql":
      return [
        "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON", "AS", "AND",
        "OR", "NOT", "IN", "IS", "NULL", "ORDER", "BY", "GROUP", "HAVING", "LIMIT", "INSERT",
        "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "ALTER", "DROP", "INDEX",
        "select", "from", "where", "join", "on", "as", "and", "or", "not", "in", "is", "null",
        "order", "by", "group", "limit", "insert", "into", "values", "update", "set", "delete",
      ]
    case "json":
      return ["true", "false", "null"]
    default:
      return [
        "if", "else", "for", "while", "return", "func", "function", "def", "class", "struct",
        "enum", "let", "var", "const", "import", "true", "false", "null", "nil",
      ]
    }
  }

  private static func render(_ code: String, lang: String) -> AttributedString {
    var result = AttributedString(code)
    result.foregroundColor = Theme.text
    let colors = Colors.current
    let keywordColor = colors.keyword, stringColor = colors.string, commentColor = colors.comment
    let numberColor = colors.number, typeColor = colors.type, attrColor = colors.attr
    let keyColor = colors.key

    let kw = keywords(for: lang)
    let hashComments = ["python", "sh", "yaml", "toml", "ruby"].contains(lang)
    let slashComments = !["python", "sh", "yaml", "json"].contains(lang)
    let dashComments = lang == "sql"
    let isJSON = lang == "json"

    // Work directly on String.Index for Unicode safety
    var idx = code.startIndex
    let endIdx = code.endIndex

    func colorRange(_ r: Range<String.Index>, _ color: Color) {
      if let lo = AttributedString.Index(r.lowerBound, within: result),
        let hi = AttributedString.Index(r.upperBound, within: result)
      {
        result[lo..<hi].foregroundColor = color
      }
    }

    while idx < endIdx {
      let c = code[idx]

      // Line comment //
      if slashComments, c == "/", code.index(after: idx) < endIdx, code[code.index(after: idx)] == "/" {
        let start = idx
        while idx < endIdx, code[idx] != "\n" { idx = code.index(after: idx) }
        colorRange(start..<idx, commentColor)
        continue
      }

      // Block comment /* ... */
      if slashComments, c == "/", code.index(after: idx) < endIdx, code[code.index(after: idx)] == "*" {
        let start = idx
        idx = code.index(idx, offsetBy: 2)
        while idx < endIdx {
          if code[idx] == "*", code.index(after: idx) < endIdx, code[code.index(after: idx)] == "/" {
            idx = code.index(idx, offsetBy: 2)
            break
          }
          idx = code.index(after: idx)
        }
        colorRange(start..<idx, commentColor)
        continue
      }

      // Hash comment #
      if hashComments, c == "#" {
        let start = idx
        while idx < endIdx, code[idx] != "\n" { idx = code.index(after: idx) }
        colorRange(start..<idx, commentColor)
        continue
      }

      // SQL -- comment
      if dashComments, c == "-", code.index(after: idx) < endIdx, code[code.index(after: idx)] == "-" {
        let start = idx
        while idx < endIdx, code[idx] != "\n" { idx = code.index(after: idx) }
        colorRange(start..<idx, commentColor)
        continue
      }

      // Strings ("...", '...', `...`); skip single quotes in Rust (lifetimes) and Markdown (apostrophes)
      let allowSingleQuote = lang != "rust" && lang != "md"
      if c == "\"" || (c == "'" && allowSingleQuote) || (c == "`" && (lang == "ts" || lang == "js" || lang == "go")) {
        let quote = c
        let start = idx
        idx = code.index(after: idx)
        while idx < endIdx {
          let ch = code[idx]
          if ch == "\\" {
            idx = code.index(after: idx)
            if idx < endIdx { idx = code.index(after: idx) }
            continue
          }
          if ch == quote {
            idx = code.index(after: idx)
            break
          }
          if ch == "\n" && quote != "`" { break }
          idx = code.index(after: idx)
        }
        if isJSON {
          // Peek ahead for ':' to distinguish JSON keys from string values
          var peek = idx
          while peek < endIdx, code[peek] == " " || code[peek] == "\t" {
            peek = code.index(after: peek)
          }
          let isKey = peek < endIdx && code[peek] == ":"
          colorRange(start..<idx, isKey ? keyColor : stringColor)
        } else {
          colorRange(start..<idx, stringColor)
        }
        continue
      }

      // Attributes / decorators / preprocessor (@MainActor, #if)
      if c == "@" || (c == "#" && (lang == "swift" || lang == "c")) {
        let start = idx
        idx = code.index(after: idx)
        while idx < endIdx, code[idx].isLetter || code[idx].isNumber || code[idx] == "_" {
          idx = code.index(after: idx)
        }
        if code.distance(from: start, to: idx) > 1 {
          colorRange(start..<idx, attrColor)
        }
        continue
      }

      // Numbers
      if c.isNumber {
        let start = idx
        while idx < endIdx,
          code[idx].isNumber || code[idx] == "." || code[idx] == "_" || code[idx] == "x"
            || code[idx] == "X" || ("a"..."f").contains(code[idx]) || ("A"..."F").contains(code[idx])
        {
          idx = code.index(after: idx)
        }
        colorRange(start..<idx, numberColor)
        continue
      }

      // Identifiers & keywords
      if c.isLetter || c == "_" {
        let start = idx
        while idx < endIdx, code[idx].isLetter || code[idx].isNumber || code[idx] == "_" {
          idx = code.index(after: idx)
        }
        let word = String(code[start..<idx])
        if kw.contains(word) {
          colorRange(start..<idx, keywordColor)
        } else if let first = word.first, first.isUppercase, word.count > 1,
          word.contains(where: { $0.isLowercase })
        {
          colorRange(start..<idx, typeColor)
        }
        continue
      }

      idx = code.index(after: idx)
    }
    return result
  }
}
