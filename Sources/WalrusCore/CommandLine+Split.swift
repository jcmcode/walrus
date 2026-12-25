import Foundation

/// Shell-like split/join for editable command lines (Settings → Agents).
/// `split(join(args)) == args` for any args.
extension CommandLine {
  /// Split a command line into args. Supports 'single quotes' (literal),
  /// "double quotes" (backslash escapes \" and \\) and backslash escapes outside quotes.
  public static func split(_ s: String) -> [String] {
    var args: [String] = []
    var cur = ""
    var has = false  // current arg started (so "" yields an empty arg)
    var quote: Character?
    var escape = false
    for c in s {
      if escape {
        if quote == "\"", c != "\"", c != "\\" { cur.append("\\") }
        cur.append(c)
        escape = false
        has = true
        continue
      }
      if let q = quote {
        if c == q {
          quote = nil
        } else if c == "\\" && q == "\"" {
          escape = true
        } else {
          cur.append(c)
        }
        continue
      }
      switch c {
      case "\\":
        escape = true
        has = true
      case "'", "\"":
        quote = c
        has = true
      case " ", "\t", "\n":
        if has { args.append(cur) }
        cur = ""
        has = false
      default:
        cur.append(c)
        has = true
      }
    }
    if escape { cur.append("\\") }
    if has { args.append(cur) }
    return args
  }

  /// Where the first word of a command line ends, by `split`'s quoting rules, so options can
  /// be inserted after an executable whose quoted path has spaces.
  static func firstWordEnd(_ s: String) -> String.Index {
    var quote: Character?
    var escape = false
    var started = false
    for i in s.indices {
      let c = s[i]
      if escape {
        escape = false
      } else if let q = quote {
        if c == q { quote = nil } else if c == "\\", q == "\"" { escape = true }
      } else if c == " " || c == "\t" || c == "\n" {
        if started { return i }
      } else {
        started = true
        if c == "\\" { escape = true } else if c == "'" || c == "\"" { quote = c }
      }
    }
    return s.endIndex
  }

  /// `command` with `options` right after its executable.
  package static func inserting(_ options: String, afterFirstWordOf command: String) -> String {
    let end = firstWordEnd(command)
    return "\(command[..<end]) \(options)\(command[end...])"
  }

  /// Join args into a command line, single-quoting any that need it.
  public static func join(_ args: [String]) -> String {
    args.map(quoteArg).joined(separator: " ")
  }

  private static let specialQuoteChars = CharacterSet(charactersIn: " \t\n'\"\\")

  static func quoteArg(_ a: String) -> String {
    if a.isEmpty { return "''" }
    guard a.unicodeScalars.contains(where: { specialQuoteChars.contains($0) }) else { return a }
    return "'" + a.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
