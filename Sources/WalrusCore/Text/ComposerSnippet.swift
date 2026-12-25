import Foundation

/// Insert snippets for user review. Never send them automatically.
public enum ComposerSnippet {
  /// Cap lines and UTF-8 bytes to fit a trace without including a whole build log.
  public static let terminalLines = 200
  public static let terminalBytes = 16_000
  /// Limit each recent error in bytes including its marker. Minified lines can span a bundle.
  public static let consoleErrors = 20
  public static let consoleErrorBytes = 1_000

  /// Use a longer fence than any embedded backtick run so the output can't close it early.
  public static func fenced(_ body: String, title: String, info: String = "") -> String {
    let fence = CIFailures.fence(for: body)
    return "\(title)\n\(fence)\(info)\n\(body)\n\(fence)\n\n"
  }

  // MARK: Terminal

  /// Strip controls, escapes, trailing spaces and blank rows. Keep the last maxLines within maxBytes
  /// of UTF-8 including the trim notice, cutting at line breaks.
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
    // Joined size: every line plus the newlines between them.
    var bytes = lines.reduce(0) { $0 + $1.utf8.count } + max(0, lines.count - 1)
    guard bytes > maxBytes else { return lines.joined(separator: "\n") }
    // Count the marker toward the cap. Prefer the tail if the marker won't fit.
    let marked = maxBytes > trimmedMarker.utf8.count + 1
    let budget = marked ? maxBytes - trimmedMarker.utf8.count - 1 : max(0, maxBytes)
    while bytes > budget, lines.count > 1 {
      bytes -= lines.removeFirst().utf8.count + 1
    }
    // One enormous line (a progress bar that never broke): keep its end.
    if let only = lines.first, lines.count == 1, only.utf8.count > budget {
      lines = [String(suffix(only, maxBytes: budget))]
    }
    if marked { lines.insert(trimmedMarker, at: 0) }
    return lines.joined(separator: "\n")
  }

  static let trimmedMarker = "… (earlier output trimmed)"
  static let cutMarker = " … (cut)"

  /// Respect UTF-8 byte limits without splitting characters.
  package static func prefix(_ s: String, maxBytes: Int) -> Substring {
    var used = 0
    var end = s.startIndex
    while end < s.endIndex {
      let next = s.index(after: end)
      let size = s[end..<next].utf8.count
      if used + size > maxBytes { break }
      used += size
      end = next
    }
    return s[..<end]
  }

  /// The longest end of `s` that fits `maxBytes` of UTF-8 without splitting a character.
  package static func suffix(_ s: String, maxBytes: Int) -> Substring {
    var used = 0
    var start = s.endIndex
    while start > s.startIndex {
      let previous = s.index(before: start)
      let size = s[previous..<start].utf8.count
      if used + size > maxBytes { break }
      used += size
      start = previous
    }
    return s[start...]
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
    // Strip leftover invisible controls before insertion.
    out.unicodeScalars.removeAll { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" || $0.value == 0x7F }
    return out
  }

  /// Remove escapes, controls and invisible characters that hide or reorder page text.
  package static func plain(_ s: String) -> String {
    var out = stripANSI(s)
    out.unicodeScalars.removeAll { c in
      switch c.value {
      case 0x80...0x9F, 0x061C, 0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x206F, 0xFEFF, 0xE0000...0xE007F: return true
      default: return false
      }
    }
    return out
  }

  // MARK: Browser console

  /// Keep recent errors in chronological order.
  public static func consoleErrors(_ errors: [String], url: String?) -> String? {
    pageLog(errors, noun: "browser console error", short: "error", url: url)
  }

  /// The same for whichever of the page's messages or requests the pane's list is showing.
  public static func browserLog(_ lines: [BrowserLogLine], filter: BrowserLogFilter, url: String?) -> String? {
    switch filter {
    case .errors: return consoleErrors(lines.map(\.text), url: url)
    case .network: return pageLog(lines.map(\.text), noun: "browser request", short: "request", url: url)
    case .all:
      return pageLog(lines.map { "\($0.level): \($0.text)" }, noun: "browser console message", short: "message", url: url)
    }
  }

  private static func pageLog(_ errors: [String], noun: String, short: String, url: String?) -> String? {
    let cleaned = errors.map { plain($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !cleaned.isEmpty else { return nil }
    let shown = cleaned.suffix(consoleErrors).map { text -> String in
      guard text.utf8.count > consoleErrorBytes else { return text }
      return String(prefix(text, maxBytes: consoleErrorBytes - cutMarker.utf8.count)) + cutMarker
    }
    var body = shown.joined(separator: "\n")
    let dropped = cleaned.count - shown.count
    if dropped > 0 { body = "… (\(dropped) earlier \(short)\(dropped == 1 ? "" : "s") not shown)\n" + body }
    let page = url.map { BrowserPickedElement.line($0, 2_000) }.flatMap { $0.isEmpty ? nil : " at \($0)" } ?? ""
    let n = cleaned.count
    return fenced(body, title: "\(n) \(noun)\(n == 1 ? "" : "s") from the page\(page):")
  }
}
