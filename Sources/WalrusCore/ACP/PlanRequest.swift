import Foundation

/// A finished plan waiting for approval (Claude's ExitPlanMode), so it can be read as Markdown
/// instead of escaped JSON. As in `CommandRequest`, whatever else the request says is kept.
public struct PlanRequest: Equatable, Sendable {
  /// With characters that wouldn't show written out.
  public let plan: String
  /// The request's other fields, then the link addresses formatting hides.
  public let fields: [CommandRequest.Field]
  /// Formatting might leave something out, so the plan opens as its source. Errs that way.
  public let needsSource: Bool

  private let original: String

  /// Nil unless `tool` leaves plan mode with a plan: another tool's "plan" can mean something else.
  public init?(_ tool: ToolInfo) {
    guard tool.kind == "switch_mode", let raw = tool.rawInput?.data(using: .utf8),
      let input = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
      let plan = input["plan"] as? String, plan.contains(where: { !$0.isWhitespace })
    else { return nil }
    original = plan.trimmingCharacters(in: .whitespacesAndNewlines)
    self.plan = CommandRequest.visible(plan.replacingOccurrences(of: "\r\n", with: "\n"))
    let hidden = Self.scan(self.plan)
    fields = CommandRequest.fields(of: input, except: ["plan"])
      + hidden.links.map { CommandRequest.Field(name: "link", value: $0) }
    needsSource = hidden.unsure
  }

  /// The agent sent `text` as the request's content, but it is only the plan again.
  public func repeats(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines) == original
  }

  /// More links than anyone would check in a list.
  static let maxLinks = 30
  /// Code and tables don't wrap: the end of a longer line is easy to miss off the side.
  static let maxLine = 160

  /// One pass over the plan. `links` are the plain addresses that differ from their text. Anything
  /// the renderer could drop that isn't one of those makes it `unsure`, with no attempt to work out
  /// what would show: a link definition (`]:`), a title or unusual address, a character entity.
  private static func scan(_ plan: String) -> (links: [String], unsure: Bool) {
    var links: [String] = []
    var seen: Set<String> = []
    var fence: MarkdownFence?
    for line in plan.split(separator: "\n", omittingEmptySubsequences: false) {
      if let open = fence {
        if open.isClosed(by: line) { fence = nil } else if line.count > maxLine { return ([], true) }
        continue
      }
      fence = MarkdownFence(opening: line)
      if fence != nil {
        // Under a table, the renderer takes this for a row and what follows for text.
        if line.contains("|") { return ([], true) }
        continue
      }
      if line.contains("|"), line.count > maxLine { return ([], true) }
      guard let found = addresses(in: line) else { return ([], true) }
      for link in found where seen.insert(link).inserted { links.append(link) }
      if links.count > maxLinks { return ([], true) }
    }
    return (links, false)
  }

  /// The hidden addresses of a line of text, nil when unsure. Never looks at a character twice.
  private static func addresses(in line: Substring) -> [String]? {
    var out: [String] = []
    var label = line.startIndex
    var i = line.startIndex
    while i < line.endIndex {
      let c = line[i], next = line.index(after: i)
      i = next
      if c == "[" { label = next }
      if c == "&", next < line.endIndex, line[next] == "#" || line[next].isLetter {
        while i < line.endIndex, line[i] == "#" || line[i].isLetter || line[i].isNumber { i = line.index(after: i) }
        if i < line.endIndex, line[i] == ";" { return nil }
      }
      guard c == "]", next < line.endIndex else { continue }
      if line[next] == ":" { return nil }
      guard line[next] == "(" else { continue }
      let text = line[label..<line.index(before: next)]
      let start = line.index(after: next)
      i = start
      while i < line.endIndex, line[i] != ")" {
        if line[i].isWhitespace || "(<>\"'\\&".contains(line[i]) { return nil }
        i = line.index(after: i)
      }
      guard i < line.endIndex else { return nil }
      let address = line[start..<i]
      if !address.isEmpty, address != text { out.append(String(address)) }
      label = i
    }
    return out
  }
}
