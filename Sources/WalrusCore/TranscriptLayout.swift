import Foundation

/// Fixed groups keep messages mounted through streaming and resizing. Cache individual offscreen
/// heights so tall replies don't skew other estimates.
package enum TranscriptLayout {
  package static let pageSize = 16

  /// The empty transcript still needs a page for permission prompts and turn activity.
  package static func pages(rowCount: Int) -> [Range<Int>] {
    guard rowCount > 0 else { return [0..<0] }
    return stride(from: 0, to: rowCount, by: pageSize).map { start in
      start..<(start + min(pageSize, rowCount - start))
    }
  }
}

/// Break layout loops after `limit` returns to known heights in `window` seconds. Ignore growth
/// and resizing. Resume only when the user requests the latest output.
package struct FollowLoopDetector {
  package var window: TimeInterval = 1
  package var limit = 20
  private var follows: [(time: TimeInterval, height: Double)] = []
  private var repeats = 0

  package init() {}

  /// Record one stick-to-bottom scroll to content of `height`. Returns true when it looks
  /// like a loop, and starts counting afresh.
  package mutating func record(height: Double, resized: Bool, at time: TimeInterval) -> Bool {
    if resized { return false }
    follows.removeAll { time - $0.time > window }
    let seen = follows.contains { abs($0.height - height) < 0.5 }
    follows.append((time, height))
    repeats = seen ? repeats + 1 : repeats
    // Only repeats still inside the window count.
    repeats = min(repeats, follows.count - 1)
    guard repeats >= limit else { return false }
    reset()
    return true
  }

  package mutating func reset() {
    follows.removeAll()
    repeats = 0
  }
}

/// Require consecutive busy CPU samples to distinguish hangs from bursts. Double the recovery
/// interval up to maxNeeded while still busy and reset on a quiet sample.
package struct BusyStreak {
  package var threshold = 0.85
  package var needed = 6
  package var maxNeeded = 96
  private var current: Int
  private var run = 0

  package init(needed: Int = 6) {
    self.needed = needed
    current = needed
  }

  package mutating func record(share: Double) -> Bool {
    guard share >= threshold else {
      run = 0
      current = needed
      return false
    }
    run += 1
    guard run >= current else { return false }
    run = 0
    current = min(current * 2, maxNeeded)
    return true
  }
}
