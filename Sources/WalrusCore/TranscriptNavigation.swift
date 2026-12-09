import Foundation

/// Picks the row a "previous / next prompt" jump lands on.
///
/// The transcript only knows which row sits under the top edge of its viewport, so the
/// rule is written in those terms and kept out of the view, where it can be tested.
package enum TranscriptNavigation {
  package enum Direction: Sendable { case previous, next }

  /// - Parameters:
  ///   - isPrompt: one flag per transcript row, true for the user's messages.
  ///   - top: index of the row under the viewport's top edge (nil when unknown, which is
  ///     treated as reading the end of the transcript).
  ///   - aligned: that row starts at the edge, as it does right after a jump. A prompt
  ///     whose start has scrolled out of view is its own "previous" target, so the first
  ///     press returns to where the reader's current exchange began.
  /// - Returns: the row to reveal. Nil means there is none in that direction; for `next`
  ///   the caller goes back to the latest output.
  package static func prompt(_ direction: Direction, isPrompt: [Bool], top: Int?, aligned: Bool) -> Int? {
    guard !isPrompt.isEmpty else { return nil }
    let top = min(max(top ?? isPrompt.count, 0), isPrompt.count)
    switch direction {
    case .previous:
      if top < isPrompt.count, isPrompt[top], !aligned { return top }
      return isPrompt[..<top].lastIndex(of: true)
    case .next:
      guard top + 1 < isPrompt.count else { return nil }
      return isPrompt[(top + 1)...].firstIndex(of: true)
    }
  }

  /// The page (by its first row, as `TranscriptLayout.pages` keys them) holding `index`,
  /// and how far down that page the row starts as a fraction of its rows: the estimate
  /// used to aim at a row whose page is still an unmeasured placeholder.
  package static func location(of index: Int, rowCount: Int) -> (page: Int, fraction: Double) {
    let size = TranscriptLayout.pageSize
    let page = index / size * size
    let count = max(1, min(size, rowCount - page))
    return (page, Double(index - page) / Double(count))
  }
}
