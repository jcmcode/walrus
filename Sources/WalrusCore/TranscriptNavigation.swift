/// Base prompt jumps on the row at the viewport's top edge.
package enum TranscriptNavigation {
  package enum Direction: Sendable { case previous, next }

  /// Unknown top means transcript end. Previous revisits a partially clipped prompt but skips an
  /// aligned one. Nil means no target, so Next returns to live output.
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

  /// Estimate an unmeasured row by its page's first index and fractional position.
  package static func location(of index: Int, rowCount: Int) -> (page: Int, fraction: Double) {
    let size = TranscriptLayout.pageSize
    let page = index / size * size
    let count = max(1, min(size, rowCount - page))
    return (page, Double(index - page) / Double(count))
  }
}
