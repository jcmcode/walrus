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

  /// Join args into a command line, single-quoting any that need it.
  public static func join(_ args: [String]) -> String {
    args.map(quoteArg).joined(separator: " ")
  }

  static func quoteArg(_ a: String) -> String {
    if a.isEmpty { return "''" }
    let special = CharacterSet(charactersIn: " \t\n'\"\\")
    guard a.unicodeScalars.contains(where: { special.contains($0) }) else { return a }
    return "'" + a.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
