import Foundation

/// Text the user hands to an agent from another pane (a terminal's scrollback, a page's
/// console errors), formatted for the composer. It is only ever inserted, never sent: the
/// user reads it and adds their question first.
public enum ComposerSnippet {
  /// Terminal scrollback is capped at this many lines and bytes: enough for a stack trace or
  /// a failing test, without one click costing the agent a whole build log.
  public static let terminalLines = 200
  public static let terminalBytes = 16_000
  /// Console errors: the newest few, each cut short (a minified bundle logs whole lines).
  public static let consoleErrors = 20
  public static let consoleErrorBytes = 1_000

  /// `body` in a fenced block under a one-line `title`, ending with a blank line so typing
  /// continues below it. The fence is longer than any run of backticks in the body, so
  /// output that itself contains a fence can't close the block early.
  public static func fenced(_ body: String, title: String, info: String = "") -> String {
    var longest = 0
    var run = 0
    for ch in body {
      run = ch == "`" ? run + 1 : 0
      longest = max(longest, run)
    }
    let fence = String(repeating: "`", count: max(3, longest + 1))
    return "\(title)\n\(fence)\(info)\n\(body)\n\(fence)\n\n"
  }

  // MARK: Terminal

  /// A raw `capture-pane` dump made presentable: escape sequences and stray control
  /// characters removed, trailing spaces and the blank rows below the prompt dropped, then
  /// the last `maxLines` lines, cut further (from the top, at a line break) to `maxBytes`.
  public static func cleanTerminal(
    _ raw: String, maxLines: Int = terminalLines, maxBytes: Int = terminalBytes
  ) -> String {
    var lines = stripANSI(raw).replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { line -> String in
        var s = Substring(line)
        while let last = s.last, last == " " || last == "\t" || last == "\r" { s.removeLast() }
        return String(s)
      }
    while lines.last?.isEmpty == true { lines.removeLast() }
    while lines.first?.isEmpty == true { lines.removeFirst() }
    if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    var bytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
    var trimmed = false
    while bytes > maxBytes, lines.count > 1 {
      bytes -= lines.removeFirst().utf8.count + 1
      trimmed = true
    }
    // One enormous line (a progress bar that never broke): keep its end.
    if let only = lines.first, lines.count == 1, only.utf8.count > maxBytes {
      lines = [String(only.suffix(maxBytes / 4))]
      trimmed = true
    }
    if trimmed { lines.insert("… (earlier output trimmed)", at: 0) }
    return lines.joined(separator: "\n")
  }

  /// The composer text for a terminal's recent output, or nil when there is nothing to send.
  public static func terminal(_ raw: String, name: String = "Terminal") -> String? {
    let body = cleanTerminal(raw)
    guard !body.isEmpty else { return nil }
    let count = body.split(separator: "\n", omittingEmptySubsequences: false).count
    return fenced(body, title: "\(name) output (last \(count) line\(count == 1 ? "" : "s")):")
  }

  private static let ansi: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      // OSC (titles, hyperlinks) up to BEL or ST; CSI (colors, cursor moves); then charset
      // selection and the other two-character escapes.
      "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)?"
      + "|\u{1B}\\[[0-?]*[ -/]*[@-~]"
      + "|\u{1B}[()*+][0-9A-Za-z]"
      + "|\u{1B}[@-Z\\\\^_=>78]")

  package static func stripANSI(_ s: String) -> String {
    var out = s
    if let ansi {
      out = ansi.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
    }
    // Whatever control characters are left (a bell, a lone escape, backspaces) would be
    // invisible noise in the composer.
    out.unicodeScalars.removeAll { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" || $0.value == 0x7F }
    return out
  }

  // MARK: Browser console

  /// The composer text for a page's console errors (oldest first), or nil when there are none.
  /// `url` is the page they came from; the newest `consoleErrors` are kept.
  public static func consoleErrors(_ errors: [String], url: String?) -> String? {
    let cleaned = errors.map { stripANSI($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !cleaned.isEmpty else { return nil }
    let shown = cleaned.suffix(consoleErrors).map { text -> String in
      guard text.utf8.count > consoleErrorBytes else { return text }
      return String(text.prefix(consoleErrorBytes / 2)) + " … (cut)"
    }
    var body = shown.joined(separator: "\n")
    let dropped = cleaned.count - shown.count
    if dropped > 0 { body = "… (\(dropped) earlier error\(dropped == 1 ? "" : "s") not shown)\n" + body }
    let page = url.flatMap { $0.isEmpty ? nil : " on \($0)" } ?? ""
    let n = cleaned.count
    return fenced(body, title: "\(n) browser console error\(n == 1 ? "" : "s")\(page):")
  }
}
