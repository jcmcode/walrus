import Foundation

/// The few transcript facts that cards, headers and the island show: counts and one-line
/// previews. `ThreadSession.summary` keeps them current incrementally and publishes them only
/// when one actually changes. A view that reads `items` re-runs on every ~24 ms streaming
/// flush and usually scans the whole transcript again; one that reads `summary` re-runs only
/// when what it displays changes.
public struct TranscriptSummary: Equatable, Sendable {
  public private(set) var toolCount = 0
  public private(set) var userTurnCount = 0
  /// Title of the newest tool call.
  public private(set) var lastToolTitle: String?
  /// Full text of the newest user message.
  public private(set) var lastUserPrompt: String?
  /// First non-blank line (at most `replyLineLimit` characters) of the reply since the
  /// newest user message: the first line of `SubagentCoordinator.latestAssistantOutput`.
  public private(set) var replyLine: String?
  /// `IslandActivity.liveSummary` for the phases that read the transcript. Each is bounded
  /// (the current turn's last 16 items, 512 scanned characters), so refreshing them per flush
  /// is cheap, and they settle once a streaming line passes the preview length.
  private var islandWorking: String?
  private var islandFinished: String?
  private var islandFailed: String?

  static let replyLineLimit = 240

  /// From scratch (O(n)). The session's incremental copy must always equal this.
  public init(items: [ChatItem] = []) {
    recount(items)
    refreshTail(
      items,
      lastUserIndex: items.lastIndex { $0.kind == .user } ?? -1,
      lastToolIndex: items.lastIndex { $0.kind == .tool } ?? -1)
  }

  /// The island's one-line detail for a row in `phase`, as `IslandActivity.liveSummary`
  /// computes it over the full transcript (without a permission prompt).
  package func islandDetail(phase: IslandActivity.Phase) -> String? {
    switch phase {
    case .working: return islandWorking
    case .finished: return islandFinished
    case .failed: return islandFailed
    case .needsInput, .starting, .ready: return IslandActivity.liveSummary(items: [], permission: nil, phase: phase)
    }
  }

  mutating func recount(_ items: [ChatItem]) {
    toolCount = 0
    userTurnCount = 0
    for item in items { count(item.kind, by: 1) }
  }

  mutating func count(_ kind: ChatItem.Kind, by delta: Int) {
    switch kind {
    case .tool: toolCount += delta
    case .user: userTurnCount += delta
    default: break
    }
  }

  /// Everything except the counts. Reads only the indexed rows and the current turn, so it
  /// stays O(turn) rather than O(transcript).
  mutating func refreshTail(_ items: [ChatItem], lastUserIndex: Int, lastToolIndex: Int) {
    lastToolTitle = items.indices.contains(lastToolIndex) ? items[lastToolIndex].tool?.title : nil
    lastUserPrompt = items.indices.contains(lastUserIndex) ? items[lastUserIndex].text : nil
    replyLine = nil
    for item in items[max(0, lastUserIndex + 1)...] where item.kind == .assistant {
      if let line = Self.firstLine(item.text, limit: Self.replyLineLimit) {
        replyLine = line
        break
      }
    }
    islandWorking = IslandActivity.liveSummary(items: items, permission: nil, phase: .working)
    islandFinished = IslandActivity.liveSummary(items: items, permission: nil, phase: .finished)
    islandFailed = IslandActivity.liveSummary(items: items, permission: nil, phase: .failed)
  }

  /// The first line with any non-whitespace, trimmed and cut at `limit` characters, without
  /// splitting (or even reading) the rest of a long streaming message.
  package static func firstLine(_ text: String, limit: Int) -> String? {
    var line = ""
    var length = 0
    for ch in text {
      if ch.isNewline {
        if length > 0 { break }
        continue
      }
      if length == 0 && ch.isWhitespace { continue }
      line.append(ch)
      length += 1
      if length >= limit { break }
    }
    guard length > 0 else { return nil }
    while let last = line.last, last.isWhitespace { line.removeLast() }
    return line
  }
}
