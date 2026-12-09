import Foundation

/// A thread as a Markdown document, for the clipboard or a file.
///
/// Written for a reader who wants the conversation: prompts and replies in full, each
/// tool call as one line, thoughts left out. It takes plain items so it works the same
/// for a live session and for a transcript read back from `threads/<id>.json`.
package enum TranscriptMarkdown {
  package static func render(
    items: [ChatItem], title: String, agent: String, date: Date, timeZone: TimeZone = .current
  ) -> String {
    let day = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
    let name = oneLine(title)
    var out = ["# \(name.isEmpty ? "Untitled thread" : name)", "\(agent) · \(date.formatted(day))"]
    var tools: [String] = []
    var speaker: ChatItem.Kind?

    func flushTools() {
      if !tools.isEmpty { out.append(tools.joined(separator: "\n")) }
      tools = []
    }
    /// One heading per turn, not per message: a reply split by tool calls stays one section.
    func heading(_ kind: ChatItem.Kind) {
      guard speaker != kind else { return }
      speaker = kind
      out.append(kind == .user ? "## User" : "## \(agent)")
    }

    for item in items {
      switch item.kind {
      case .thought:
        continue
      case .tool:
        guard let tool = item.tool else { continue }
        heading(.assistant)
        tools.append(summary(of: tool))
      case .user:
        flushTools()
        heading(.user)
        let names = (item.attachments ?? []).map { "`\(oneLine($0.name))`" }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { out.append(text) }
        if !names.isEmpty { out.append("Attached: " + names.joined(separator: ", ")) }
      case .assistant:
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { continue }
        flushTools()
        heading(.assistant)
        out.append(text)
      case .plan:
        guard let plan = item.plan, !plan.isEmpty else { continue }
        flushTools()
        heading(.assistant)
        out.append(
          plan.map { "- [\($0.status == "completed" ? "x" : " ")] \(oneLine($0.content))" }.joined(separator: "\n"))
      case .error:
        flushTools()
        out.append(quote("**Error:** " + item.text))
      case .info:
        flushTools()
        out.append("*\(oneLine(item.text))*")
      }
    }
    flushTools()
    return out.joined(separator: "\n\n") + "\n"
  }

  /// A file name for the save panel: the title without path separators.
  package static func fileName(title: String) -> String {
    let cleaned = String(oneLine(title).map { "/:\\".contains($0) ? "-" : $0 }.prefix(80))
    let name = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    return (name.isEmpty ? "Transcript" : name) + ".md"
  }

  private static func summary(of tool: ToolInfo) -> String {
    var title = oneLine(tool.title)
    if title.count > 160 { title = String(title.prefix(159)) + "…" }
    if title.isEmpty { title = tool.kind ?? "tool" }
    // A backtick in a command would end the code span early.
    let ticks = title.contains("`") ? "``" : "`"
    let pad = title.contains("`") ? " " : ""
    var line = "- \(ticks)\(pad)\(title)\(pad)\(ticks)"
    switch tool.status {
    case "failed": line += " (failed)"
    case "completed": break
    default: line += " (not finished)"
    }
    return line
  }

  private static func oneLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  private static func quote(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
  }
}
