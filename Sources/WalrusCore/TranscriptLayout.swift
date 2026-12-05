import Foundation

/// How the transcript splits its rows between a lazy history and an eager tail, and how it
/// notices that its stick-to-bottom scrolling has turned into a loop.
///
/// Every "Walrus is at 100% CPU" report so far (the sidebar in 603b094, the subagent drawer
/// in 85f4a80, then the transcript) was a SwiftUI `LazyVStack` of variable-height rows that
/// never settled: samples show `LazyLayoutViewCache.updateItemPhases` flipping a row's phase
/// on every pass. A row near the viewport edge lands at one position when it is realized
/// (its real height) and another when it isn't (the stack's estimate), so each layout undoes
/// the last, with nothing streaming and the window not even on screen. An eager stack has no
/// phases, but laying out a 700-row transcript eagerly takes about a second.
///
/// So the newest rows, where an idle transcript sits, are eager: the viewport and both its
/// edges stay inside them, and no lazy row is near an edge to flip. Only older history is
/// lazy. The boundary moves in whole chunks, so a row changes container (and remounts) once
/// per `chunk` new rows rather than on every new row.
package enum TranscriptLayout {
  /// Fallback for surfaces that don't supply their viewport size.
  package static let eagerTail = 100
  /// The boundary advances this many rows at a time.
  package static let chunk = 50

  /// Even a collapsed tool row occupies about 26 points. Budget one eager row per
  /// 16 points of pane height, leaving the lazy boundary well above the viewport.
  /// Round the boundary in batches so streaming and small resizes keep rows mounted.
  package static func historySplit(rowCount: Int, paneHeight: Double = .infinity) -> Int {
    guard rowCount > 0 else { return 0 }
    if paneHeight.isFinite, paneHeight > 0 {
      guard paneHeight / 16 < Double(rowCount) else { return 0 }
      let tail = max(32, Int(ceil(paneHeight / 16)))
      return max(0, (rowCount - tail) / 16 * 16)
    }
    return max(0, (rowCount - eagerTail) / chunk * chunk)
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
