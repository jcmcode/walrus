import Foundation

/// The few transcript facts that cards, headers and the island show. Published only when one
/// changes, so their readers don't re-run on every ~24 ms streaming flush.
public struct TranscriptSummary: Equatable, Sendable {
  public private(set) var toolCount = 0
  public private(set) var userTurnCount = 0
  public private(set) var lastToolTitle: String?
  public private(set) var lastUserPrompt: String?
  /// First non-blank line (at most `replyLineLimit` characters) of the reply since the newest user
  /// message.
  public private(set) var replyLine: String?
  /// `IslandActivity.liveSummary` for the phases that read the transcript. Each is bounded (the
  /// current turn's last 16 items, 512 characters), so a refresh per flush is cheap.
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

  /// `IslandActivity.liveSummary` for `phase` (without a permission prompt).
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

  /// Everything except the counts. Stays O(turn) rather than O(transcript).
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

  /// The first non-blank line, trimmed and cut at `limit`, without reading the rest of a long
  /// message.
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
