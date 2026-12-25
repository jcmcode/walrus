import Foundation
import UniformTypeIdentifiers

/// The user's editor for "Open in Editor" (`WalrusConfig.externalEditor`): an application (name,
/// bundle id or `.app` path) or a command template such as `zed {path}:{line}`. A template is split
/// into arguments *before* the path is filled in and runs without a shell, so nothing in a file
/// name can add an argument or run a command.
package enum ExternalEditor {
  package enum Launch: Equatable, Sendable {
    /// A name, bundle id or `.app` path.
    case application(String)
    /// The first element is the program, still to be found on PATH.
    case command([String])
    /// Unreadable (an unmatched quote, a trailing backslash). Nothing is run: a guess would start
    /// the editor with the wrong arguments.
    case invalid
  }

  /// Nil when no editor is set (the default app opens it).
  ///
  /// A setting with a `{path}` placeholder is a command. Anything else names an application; when
  /// none exists `commandFallback` makes it a command, so a bare `zed` or `code -g` works.
  package static func launch(setting: String?, path: String, line: Int? = nil) -> Launch? {
    guard let setting = normalized(setting) else { return nil }
    if isCommandTemplate(setting) {
      return command(template: setting, path: path, line: line).map(Launch.command) ?? .invalid
    }
    return .application(setting)
  }

  /// The setting as a program plus arguments, with the path appended.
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

  /// Expand a template into argv. With no line known, a `:{line}` / `:{column}` suffix is dropped
  /// and a bare `{line}` becomes 1. Nil for an empty or malformed template.
  package static func command(template: String, path: String, line: Int? = nil, column: Int? = nil)
    -> [String]?
  {
    guard let words = split(template), !words.isEmpty else { return nil }
    return words.enumerated().map { i, word in
      // The program itself is never built from the file's path.
      i == 0 ? word : expand(word, path: path, line: line, column: column)
    }
  }

  /// One pass, so a path that itself contains `{line}` is left as it is.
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
        if value == nil, rest.hasPrefix(":" + name) {
          rest = rest.dropFirst(name.count + 1)
          continue scan
        }
      }
      out.append(rest.removeFirst())
    }
    return out
  }

  /// Split on whitespace, honouring quotes and backslash escapes. No variables, globs or
  /// substitutions. Nil for an unclosed quote or a trailing backslash.
  package static func split(_ template: String) -> [String]? {
    var words: [String] = []
    var current = ""
    var started = false
    var quote: Character?
    var chars = template.makeIterator()
    while let c = chars.next() {
      if let q = quote {
        if c == q {
          quote = nil
        } else if c == "\\", q == "\"" {
          guard let next = chars.next() else { return nil }
          if next != "\"" && next != "\\" { current.append(c) }
          current.append(next)
        } else {
          current.append(c)
        }
      } else if c == "'" || c == "\"" {
        quote = c
        started = true
      } else if c == "\\" {
        guard let next = chars.next() else { return nil }
        current.append(next)
        started = true
      } else if c.isWhitespace {
        if started || !current.isEmpty { words.append(current) }
        current = ""
        started = false
      } else {
        current.append(c)
      }
    }
    guard quote == nil else { return nil }
    if started || !current.isEmpty { words.append(current) }
    return words
  }

  // MARK: Without an editor

  /// What "open this file" may do when no editor takes it.
  package enum DefaultOpen: Equatable, Sendable {
    /// A document, which its default app only displays.
    case defaultApp
    /// Runnable text: its default app could run it (Terminal runs a `.command`), so the system's
    /// plain-text editor shows it instead.
    case textEditor
    /// Opening it would start it (an app, an installer, a binary) and it isn't text.
    case refuse
  }

  /// Their default app runs them or what they point at, whatever type this Mac declares.
  private static let runnableExtensions: Set<String> = [
    "command", "tool", "terminal", "app", "pkg", "mpkg", "jar", "workflow", "action", "scpt", "scptd",
    "applescript", "osascript", "inetloc", "fileloc", "webloc", "url", "prefpane", "saver", "shortcut",
  ]

  /// Text, whatever this Mac declares their type as.
  private static let scriptExtensions: Set<String> = ["command", "tool", "applescript", "osascript"]

  /// From the file's name and `stat` alone: this runs on the main thread, and a "script" can be a
  /// pipe that never delivers a byte.
  ///
  /// `path` is judged as the file it resolves to: a link named `Guide.txt` that points at an app is
  /// an app. Open `resolved(path)`, the file that was judged, not the link.
  package static func defaultOpen(path: String) -> DefaultOpen {
    let real = resolved(path)
    let ext = (real as NSString).pathExtension.lowercased()
    let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
    let named = runnableExtensions.contains(ext)
    var st = stat()
    // Whatever turns up there later isn't opened blind.
    guard lstat(real, &st) == 0 else { return named ? .refuse : .defaultApp }
    switch st.st_mode & S_IFMT {
    case S_IFDIR:
      // A plain folder opens in Finder; a bundle starts.
      let starts = named
        || type.map { $0.conforms(to: .application) || $0.conforms(to: .bundle) || $0.conforms(to: .executable) } == true
      return starts ? .refuse : .defaultApp
    case S_IFREG:
      break
    default:
      // A pipe, socket, device or unresolved link is not a document.
      return .refuse
    }
    let declared = type.map {
      $0.conforms(to: .executable) || $0.conforms(to: .script) || $0.conforms(to: .application)
    } == true
    // Without a known extension, the system runs an executable file in Terminal.
    let bareExecutable = (ext.isEmpty || type?.isDynamic == true) && st.st_mode & 0o111 != 0
    guard named || declared || bareExecutable else { return .defaultApp }
    // A bare executable usually is a script (`gradlew`, a git hook), and a text editor never runs a
    // binary. Installers, archives of code and location files are not text.
    let textual = scriptExtensions.contains(ext)
      || type.map { $0.conforms(to: .text) || $0.conforms(to: .script) || $0.conforms(to: .sourceCode) } == true
    return textual || (bareExecutable && !named) ? .textEditor : .refuse
  }

  /// With every link followed, or as given when it doesn't exist.
  package static func resolved(_ path: String) -> String {
    guard let real = realpath(path, nil) else { return path }
    defer { free(real) }
    return String(cString: real)
  }
}
