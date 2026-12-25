import Foundation

/// An element the user picked in the browser pane, described for the message they are writing.
/// The strings come from the page, so they are cut and kept to one line here; form values are
/// left out where they are read (`W.pickDetails`).
public struct BrowserPickedElement: Equatable, Sendable {
  public var selector: String
  /// The shadow hosts around the element, outermost first: `selector` applies inside the last one.
  public var hosts: [String]
  /// The page's address, less anything typed into the page.
  public var url: String
  public var role: String
  public var name: String
  /// In CSS pixels, from the top left of the viewport.
  public var frame: CGRect
  public var viewport: CGSize
  /// `display: flex`, `padding: 8px`, …
  public var styles: [String]
  public var html: String
  /// Why there is no picture, when there can't be a safe one.
  public var noPicture: String?

  public init(
    selector: String, hosts: [String] = [], url: String = "", role: String, name: String, frame: CGRect, viewport: CGSize,
    styles: [String], html: String, noPicture: String? = nil
  ) {
    self.selector = selector
    self.hosts = hosts
    self.url = url
    self.role = role
    self.name = name
    self.frame = frame
    self.viewport = viewport
    self.styles = styles
    self.html = html
    self.noPicture = noPicture
  }

  public init?(message: [String: Any]) {
    func number(_ key: String) -> CGFloat? {
      guard let v = (message[key] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
      return CGFloat(min(max(v, -1_000_000), 1_000_000))
    }
    func text(_ key: String, _ limit: Int) -> String { Self.line(message[key] as? String ?? "", limit) }
    guard let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height"),
      let viewWidth = number("viewWidth"), let viewHeight = number("viewHeight")
    else { return nil }
    let selector = text("selector", 500)
    guard !selector.isEmpty else { return nil }
    let noPicture = text("noPicture", 200)
    self.init(
      selector: selector, hosts: ((message["hosts"] as? [String]) ?? []).prefix(10).map { Self.line($0, 500) },
      url: text("url", 2_000),
      role: text("role", 60), name: text("name", 160),
      frame: CGRect(x: x, y: y, width: width, height: height), viewport: CGSize(width: viewWidth, height: viewHeight),
      styles: ((message["styles"] as? [String]) ?? []).prefix(16).map { Self.line($0, 160) },
      html: String((message["html"] as? String ?? "").prefix(4_000)),
      noPicture: noPicture.isEmpty ? nil : noPicture)
  }

  static func line(_ s: String, _ limit: Int) -> String {
    let flat = ComposerSnippet.plain(s).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
  }
}

extension ComposerSnippet {
  /// The composer text for a picked element: what the agent needs to find it on the page and in
  /// the code.
  public static func element(_ e: BrowserPickedElement) -> String {
    func px(_ v: CGFloat) -> String { String(Int(v.rounded())) }
    var lines = ["Element on " + (e.url.isEmpty ? "the page" : e.url) + ":"]
    lines.append("- Selector: \(code(e.selector))" + Self.nesting(e.hosts))
    lines.append("- Role: " + (e.role.isEmpty ? "none" : e.role) + (e.name.isEmpty ? "" : " “\(e.name)”"))
    lines.append(
      "- Size: \(px(e.frame.width))×\(px(e.frame.height)) at \(px(e.frame.minX)), \(px(e.frame.minY))"
        + " in a \(px(e.viewport.width))×\(px(e.viewport.height)) page")
    if !e.styles.isEmpty { lines.append("- Styles: \(code(e.styles.joined(separator: "; ")))") }
    if let reason = e.noPicture { lines.append("- Picture: left out, because \(reason)") }
    let html = plain(e.html).trimmingCharacters(in: .whitespacesAndNewlines)
    return fenced(html, title: lines.joined(separator: "\n"), info: "html")
  }

  private static func nesting(_ hosts: [String]) -> String {
    hosts.reversed().enumerated().map { i, host in
      i == 0 ? ", inside the shadow root of \(code(host))" : ", inside that of \(code(host))"
    }.joined()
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
