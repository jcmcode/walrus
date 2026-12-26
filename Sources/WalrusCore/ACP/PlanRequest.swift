import Foundation

/// A finished plan waiting for approval (Claude's ExitPlanMode), so it can be read as Markdown
/// instead of escaped JSON. As in `CommandRequest`, whatever else the request says is kept.
public struct PlanRequest: Equatable, Sendable {
  /// With characters that wouldn't show written out.
  public let plan: String
  /// The request's other fields, then what Markdown would hide.
  public let fields: [CommandRequest.Field]
  /// Formatting drops link definitions (`[x]: address "text"`), so such a plan opens as its source.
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
    fields = CommandRequest.fields(of: input, except: ["plan"])
      + Self.hiddenLinks(in: self.plan).map { CommandRequest.Field(name: "link", value: $0) }
    needsSource = Self.prose(self.plan).contains {
      $0.range(of: #"^[\s>*+\-\d.)]*\[[^\]]+\]:"#, options: .regularExpression) != nil
    }
  }

  /// The agent sent `text` as the request's content, but it is only the plan again.
  public func repeats(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines) == original
  }

  /// Link addresses the plan gives nowhere else: formatted, only the link's text shows.
  private static func hiddenLinks(in plan: String) -> [String] {
    let text = prose(plan).joined(separator: "\n")
    guard let regex = try? NSRegularExpression(pattern: #"\]\(\s*(<[^>]*>|[^)]*)\)"#) else { return [] }
    let whole = NSRange(text.startIndex..., in: text)
    let shown = regex.stringByReplacingMatches(in: text, range: whole, withTemplate: "]")
    var out: [String] = []
    for match in regex.matches(in: text, range: whole) {
      guard let range = Range(match.range(at: 1), in: text) else { continue }
      let link = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
      if !link.isEmpty, !shown.contains(link), !out.contains(link) { out.append(link) }
    }
    return out
  }

  /// The lines outside code blocks, which show as they are.
  private static func prose(_ plan: String) -> [Substring] {
    var fence: MarkdownFence?
    return plan.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
      if let open = fence {
        if open.isClosed(by: line) { fence = nil }
        return false
      }
      fence = MarkdownFence(opening: line)
      return fence == nil
    }
  }
}
