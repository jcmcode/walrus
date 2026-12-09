import Foundation

/// The user's editor for "Open in Editor" (`WalrusConfig.externalEditor`).
///
/// The setting is either an application (a name such as `Zed`, a bundle id such as
/// `dev.zed.Zed`, or a path to a `.app`) or a command template such as `zed {path}:{line}`.
/// A template is split into arguments *before* the file path is filled in and is run
/// without a shell, so nothing in a file name (spaces, quotes, `;`, `$(…)`) can add an
/// argument or run a command.
package enum ExternalEditor {
  package enum Launch: Equatable, Sendable {
    /// Open the file with this application (name, bundle id or `.app` path).
    case application(String)
    /// Run this argv. The first element is the program, still to be found on PATH.
    case command([String])
  }

  /// What to launch for `path`, or nil when no editor is set (the default app opens it).
  ///
  /// A setting with a `{path}` placeholder is a command. Anything else names an application;
  /// `commandFallback` turns it into a command for when no such application exists, so a bare
  /// `zed` or `code -g` also works.
  package static func launch(setting: String?, path: String, line: Int? = nil) -> Launch? {
    guard let setting = normalized(setting) else { return nil }
    if isCommandTemplate(setting) {
      return command(template: setting, path: path, line: line).map(Launch.command)
    }
    return .application(setting)
  }

  /// The setting read as a program plus arguments, with the path appended.
  package static func commandFallback(setting: String?, path: String, line: Int? = nil) -> [String]? {
    guard let setting = normalized(setting) else { return nil }
    return command(template: isCommandTemplate(setting) ? setting : setting + " {path}", path: path, line: line)
  }

  package static func isCommandTemplate(_ setting: String) -> Bool {
    setting.contains("{path}")
  }

  static func normalized(_ setting: String?) -> String? {
    guard let s = setting?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return s
  }

  /// Expand a template into argv. `{path}`, `{line}` and `{column}` are replaced inside each
  /// argument; with no line known, a `:{line}` / `:{column}` suffix is dropped (so
  /// `{path}:{line}` becomes just the path) and a bare `{line}` becomes 1.
  package static func command(template: String, path: String, line: Int? = nil, column: Int? = nil)
    -> [String]?
  {
    let words = split(template)
    guard !words.isEmpty else { return nil }
    let argv = words.enumerated().map { i, word in
      // The program itself is never built from the file's path.
      i == 0 ? word : expand(word, path: path, line: line, column: column)
    }
    return argv
  }

  /// One pass over the argument, so a path that itself contains `{line}` is left as it is.
  static func expand(_ word: String, path: String, line: Int?, column: Int?) -> String {
    var out = ""
    var rest = word[...]
    let placeholders: [(String, String?, String)] = [
      ("{path}", path, path),
      ("{line}", line.map(String.init), "1"),
      ("{column}", line == nil ? nil : column.map(String.init) ?? "1", "1"),
    ]
    scan: while !rest.isEmpty {
      for (name, value, fallback) in placeholders {
        if rest.hasPrefix(name) {
          out += value ?? fallback
          rest = rest.dropFirst(name.count)
          continue scan
        }
        // `:{line}` with no line: drop the separator too.
        if value == nil, rest.hasPrefix(":" + name) {
          rest = rest.dropFirst(name.count + 1)
          continue scan
        }
      }
      out.append(rest.removeFirst())
    }
    return out
  }

  /// Split on whitespace, honouring single quotes, double quotes and backslash escapes, so a
  /// program path with spaces can be written. No variables, globs or substitutions.
  package static func split(_ template: String) -> [String] {
    var words: [String] = []
    var current = ""
    var started = false
    var quote: Character?
    var chars = template.makeIterator()
    while let c = chars.next() {
      if let q = quote {
        if c == q {
          quote = nil
        } else if c == "\\", q == "\"", let next = chars.next() {
          if next != "\"" && next != "\\" { current.append(c) }
          current.append(next)
        } else {
          current.append(c)
        }
      } else if c == "'" || c == "\"" {
        quote = c
        started = true
      } else if c == "\\" {
        if let next = chars.next() { current.append(next) }
        started = true
      } else if c.isWhitespace {
        if started || !current.isEmpty { words.append(current) }
        current = ""
        started = false
      } else {
        current.append(c)
      }
    }
    if started || !current.isEmpty { words.append(current) }
    return words
  }
}
