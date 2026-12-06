import Foundation

/// Fixed groups keep a message in the same container as output arrives or the pane
/// resizes. The transcript mounts nearby groups and retains each offscreen group's
/// height, so measuring a tall reply cannot change the estimate for every other group.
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

/// Spots the transcript's stick-to-bottom scrolling feeding a layout loop.
///
/// The transcript scrolls to the bottom whenever its content height changes while the user
/// is there. Growing output keeps reaching new heights and a resize is the pane changing,
/// so neither counts. An oscillation keeps coming back to the same few heights (a shrink
/// usually lands at the bottom on its own, so the follow scrolls it causes are all on the
/// way back up), and scrolling again is what keeps it going. So once `limit` follow scrolls
/// within `window` seconds have gone to a height already seen in that window, the
/// transcript stops following until the user asks for the latest output again.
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

/// Decides when the main thread has been pinned long enough to step in (`MainThreadWatchdog`).
///
/// Fed the main thread's CPU share once per sample. A streak of `needed` busy samples in a
/// row is a hang rather than work: streaming, a big diff or a thread switch costs seconds,
/// not half a minute of solid CPU. Each recovery that doesn't end the streak doubles the
/// wait (up to `maxNeeded`) so a loop the recovery can't fix isn't poked forever; a quiet
/// sample starts over.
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

  /// Returns true when it's time to recover.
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
