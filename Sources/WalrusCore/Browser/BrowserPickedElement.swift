import Foundation

/// An element the user picked in the browser pane, described for the message they are writing.
/// The strings come from the page, so they are cut and kept to one line here; form values are
/// left out where they are read (`W.pickDetails`).
public struct BrowserPickedElement: Equatable, Sendable {
  public var selector: String
  /// Set when the element is inside an open shadow root, where `selector` applies.
  public var host: String?
  public var role: String
  public var name: String
  /// In CSS pixels, from the top left of the viewport.
  public var frame: CGRect
  public var viewport: CGSize
  /// `display: flex`, `padding: 8px`, …
  public var styles: [String]
  public var html: String

  public init(
    selector: String, host: String? = nil, role: String, name: String, frame: CGRect, viewport: CGSize,
    styles: [String], html: String
  ) {
    self.selector = selector
    self.host = host
    self.role = role
    self.name = name
    self.frame = frame
    self.viewport = viewport
    self.styles = styles
    self.html = html
  }

  public init?(message: [String: Any]) {
    func number(_ key: String) -> CGFloat? {
      guard let v = (message[key] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
      return CGFloat(min(max(v, -1_000_000), 1_000_000))
    }
    func text(_ key: String, _ limit: Int) -> String { Self.line(message[key] as? String ?? "", limit) }
    guard let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height"),
      let viewWidth = number("viewWidth"), let viewHeight = number("viewHeight"), !text("selector", 500).isEmpty
    else { return nil }
    self.init(
      selector: text("selector", 500), host: text("host", 500).isEmpty ? nil : text("host", 500),
      role: text("role", 60), name: text("name", 160),
      frame: CGRect(x: x, y: y, width: width, height: height), viewport: CGSize(width: viewWidth, height: viewHeight),
      styles: ((message["styles"] as? [String]) ?? []).prefix(16).map { Self.line($0, 160) },
      html: String((message["html"] as? String ?? "").prefix(4_000)))
  }

  static func line(_ s: String, _ limit: Int) -> String {
    let flat = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
  }
}

extension ComposerSnippet {
  /// The composer text for a picked element: what the agent needs to find it on the page and in
  /// the code. `url` is the page's address.
  public static func element(_ e: BrowserPickedElement, url: String?) -> String {
    func px(_ v: CGFloat) -> String { String(Int(v.rounded())) }
    var lines = ["Element on " + (url.flatMap { $0.isEmpty ? nil : BrowserPickedElement.line($0, 2_000) } ?? "the page") + ":"]
    lines.append("- Selector: \(code(e.selector))" + (e.host.map { ", inside the shadow root of \(code($0))" } ?? ""))
    lines.append("- Role: " + (e.role.isEmpty ? "none" : e.role) + (e.name.isEmpty ? "" : " “\(e.name)”"))
    lines.append(
      "- Size: \(px(e.frame.width))×\(px(e.frame.height)) at \(px(e.frame.minX)), \(px(e.frame.minY))"
        + " in a \(px(e.viewport.width))×\(px(e.viewport.height)) page")
    if !e.styles.isEmpty { lines.append("- Styles: \(code(e.styles.joined(separator: "; ")))") }
    let html = stripANSI(e.html).trimmingCharacters(in: .whitespacesAndNewlines)
    return fenced(html, title: lines.joined(separator: "\n"), info: "html")
  }

  /// Inline code that a backtick in `s` can't end early.
  static func code(_ s: String) -> String {
    var longest = 0
    var run = 0
    for ch in s {
      run = ch == "`" ? run + 1 : 0
      longest = max(longest, run)
    }
    let mark = String(repeating: "`", count: longest + 1)
    let pad = longest > 0 ? " " : ""
    return mark + pad + s + pad + mark
  }
}
