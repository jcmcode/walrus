import Foundation

/// Loads the user's Ghostty config so embedded terminals look like their Ghostty.
///
/// The libghostty package points GHOSTTY_RESOURCES_DIR at its own bundle, so theme
/// names like `theme = Ayu` won't resolve. We rewrite theme values to absolute paths
/// (user themes dir first, then Ghostty.app's bundled themes).
enum GhosttyUserConfig {
  static func load() -> String {
    let home = NSHomeDirectory()
    let dir = home + "/.config/ghostty"
    let fm = FileManager.default
    let candidates = [
      dir + "/config.ghostty", dir + "/config",
      home + "/Library/Application Support/com.mitchellh.ghostty/config",
    ]
    guard let path = candidates.first(where: { fm.fileExists(atPath: $0) }),
      let text = try? String(contentsOfFile: path, encoding: .utf8)
    else { return "" }
    return rewrite(text, dir: dir)
  }

  /// First `font-family` from the user's Ghostty config (used for the app's mono text).
  static func fontFamily() -> String? {
    for line in load().split(separator: "\n") {
      let t = line.trimmingCharacters(in: .whitespaces)
      guard t.hasPrefix("font-family"), let eq = t.firstIndex(of: "=") else { continue }
      let v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
      if !v.isEmpty { return v }
    }
    return nil
  }

  static func rewrite(_ text: String, dir: String) -> String {
    let fm = FileManager.default
    func resolve(_ name: String) -> String {
      let n = name.trimmingCharacters(in: .whitespaces).trimmingCharacters(
        in: CharacterSet(charactersIn: "\""))
      if n.hasPrefix("/") { return n }
      let user = dir + "/themes/" + n
      if fm.fileExists(atPath: user) { return user }
      return "/Applications/Ghostty.app/Contents/Resources/ghostty/themes/" + n
    }
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
      let line = String(raw)
      let t = line.trimmingCharacters(in: .whitespaces)
      guard t.hasPrefix("theme"), let eq = t.firstIndex(of: "="),
        t[..<eq].trimmingCharacters(in: .whitespaces) == "theme"
      else { return line }
      var value = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
        value = String(value.dropFirst().dropLast())
      }
      let parts = value.split(separator: ",").map { p -> String in
        let s = String(p)
        if let c = s.firstIndex(of: ":") {
          let k = s[..<c].trimmingCharacters(in: .whitespaces)
          if k == "light" || k == "dark" {
            return k + ":" + resolve(String(s[s.index(after: c)...]))
          }
        }
        return resolve(s)
      }
      return "theme = " + parts.joined(separator: ",")
    }.joined(separator: "\n")
  }
}
