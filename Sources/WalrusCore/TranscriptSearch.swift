import Foundation

/// Find in transcript: searches the model, never the views.
///
/// Offscreen history is placeholders (`TranscriptLayout`), so a search that needed mounted
/// rows would have to lay the whole conversation out. Matches come back as row ids and
/// the view mounts only the page of the match it is showing.
package enum TranscriptSearch {
  package struct Match: Equatable, Sendable {
    /// `ChatItem.id`, which is also the transcript row's id.
    package let id: String
    /// Position in the searched items.
    package let index: Int
    /// The text is only in a tool's output, which a collapsed tool row hides.
    package let inDetail: Bool
    /// How far into the message the first occurrence starts, 0...1. A long reply is
    /// several screens tall; this is what lets the view aim near the occurrence.
    package let fraction: Double
    /// Occurrences in this row.
    package let count: Int
  }

  /// Case- and diacritic-insensitive. Searches prompts, replies, errors, plans and each
  /// tool's title and output. Thoughts are skipped: they are collapsed and never exported.
  /// `shouldStop` is polled between rows so a superseded search of a long transcript ends.
  package static func matches(
    items: [ChatItem], query: String, shouldStop: () -> Bool = { false }
  ) -> [Match] {
    let query = query.trimmingCharacters(in: .newlines)
    guard !query.isEmpty else { return [] }
    var out: [Match] = []
    for (index, item) in items.enumerated() {
      if shouldStop() { return out }
      switch item.kind {
      case .user, .assistant, .error, .info:
        let found = occurrences(of: query, in: item.text)
        if found.count > 0 {
          out.append(Match(id: item.id, index: index, inDetail: false, fraction: found.fraction, count: found.count))
        }
      case .plan:
        let count = (item.plan ?? []).reduce(0) { $0 + occurrences(of: query, in: $1.content).count }
        if count > 0 { out.append(Match(id: item.id, index: index, inDetail: false, fraction: 0, count: count)) }
      case .tool:
        guard let tool = item.tool else { continue }
        let title = occurrences(of: query, in: tool.title).count
        // A subagent launch renders as a card with its own transcript, not as output.
        let detail = tool.subagent == nil ? tool.displayedContent.reduce(0) { $0 + occurrences(of: query, in: $1) } : 0
        if title + detail > 0 {
          out.append(Match(id: item.id, index: index, inDetail: title == 0, fraction: 0, count: title + detail))
        }
      case .thought:
        continue
      }
    }
    return out
  }

  /// The match to show first: the first one at or below the row the reader is on, so
  /// typing doesn't throw them to the top of a long conversation. Falls back to the last.
  package static func initial(in matches: [Match], from top: Int?) -> Int? {
    guard !matches.isEmpty else { return nil }
    guard let top else { return matches.count - 1 }
    return matches.firstIndex { $0.index >= top } ?? matches.count - 1
  }

  /// Next / previous match, wrapping at either end.
  package static func step(from current: Int?, by delta: Int, count: Int) -> Int? {
    guard count > 0 else { return nil }
    guard let current else { return delta < 0 ? count - 1 : 0 }
    return ((current + delta) % count + count) % count
  }

  private static func occurrences(of query: String, in content: ToolContent) -> Int {
    switch content {
    case .text(let text): return occurrences(of: query, in: text).count
    case .diff(let path, let old, let new):
      let count = occurrences(of: query, in: path).count + occurrences(of: query, in: new).count
      guard let old, !old.isEmpty, old != new, occurrences(of: query, in: old).count > 0 else { return count }
      // Only removed ranges contribute extra matches. Terminate both last lines so
      // appending a line doesn't also count the previous last line as a replacement.
      let before = old + "\n"
      let lines = LineChanges.split(before)
      return LineChanges.between(before, new + "\n").reduce(count) { total, change in
        guard !change.old.isEmpty else { return total }
        let removed = String(decoding: lines[change.old].joined(), as: UTF8.self)
        return total + occurrences(of: query, in: removed).count
      }
    case .terminal: return 0
    }
  }

  private static func occurrences(of query: String, in text: String) -> (count: Int, fraction: Double) {
    guard !text.isEmpty else { return (0, 0) }
    // Searching the Swift String re-bridges it to NSString on every call, which makes a
    // large tool output with many hits quadratic. Bridge once and walk UTF-16 offsets.
    let ns = text as NSString
    var count = 0
    var fraction = 0.0
    var from = 0
    while from < ns.length {
      let range = ns.range(
        of: query, options: [.caseInsensitive, .diacriticInsensitive],
        range: NSRange(location: from, length: ns.length - from))
      guard range.location != NSNotFound else { break }
      if count == 0 { fraction = Double(range.location) / Double(max(1, ns.length)) }
      count += 1
      from = range.length == 0 ? range.location + 1 : range.location + range.length
    }
    return (count, fraction)
  }
}
