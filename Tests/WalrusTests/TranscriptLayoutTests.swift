import Foundation
import WalrusCore

func transcriptLayoutTests(_ t: T) throws {
  let size = TranscriptLayout.pageSize
  t.eq(TranscriptLayout.pages(rowCount: 0), [0..<0])
  t.eq(TranscriptLayout.pages(rowCount: 1), [0..<1])
  t.eq(TranscriptLayout.pages(rowCount: size), [0..<size])
  t.eq(TranscriptLayout.pages(rowCount: size + 1), [0..<size, size..<(size + 1)])
  // Starting a third page leaves both older groups, and their scroll anchors, intact.
  let twoPages = TranscriptLayout.pages(rowCount: size * 2)
  t.eq(twoPages, [0..<size, size..<(2 * size)])
  t.eq(TranscriptLayout.pages(rowCount: size * 2 + 1), twoPages + [(2 * size)..<(2 * size + 1)])

  // Following growing output or a resize is never a loop, however fast.
  var detector = FollowLoopDetector()
  for i in 0..<500 {
    t.expect(!detector.record(height: Double(1000 + i * 7), resized: false, at: Double(i) * 0.001))
    t.expect(!detector.record(height: 900, resized: true, at: Double(i) * 0.001))
  }

  // A height that keeps returning to the same values trips it once `limit` repeats land in
  // a window, then starts afresh.
  detector = FollowLoopDetector()
  var tripped = 0
  for i in 0..<(detector.limit + 5) {
    if detector.record(height: i % 2 == 0 ? 4000 : 4012, resized: false, at: Double(i) * 0.005) { tripped += 1 }
  }
  t.eq(tripped, 1)

  // ...but not when they are spread out (an occasional row settling its height).
  detector = FollowLoopDetector()
  for i in 0..<200 { t.expect(!detector.record(height: 4000, resized: false, at: Double(i) * 0.2)) }

  // Reset forgets what it has seen.
  detector = FollowLoopDetector()
  for i in 0..<detector.limit { _ = detector.record(height: 4000, resized: false, at: Double(i) * 0.01) }
  detector.reset()
  t.expect(!detector.record(height: 4000, resized: false, at: 0.5))
}

func outputPreviewTests(_ t: T) throws {
  // Short output is shown as is.
  let short = OutputPreview("a\nb\nc")
  t.eq(short.text, "a\nb\nc")
  t.eq(short.totalLines, 3)
  t.expect(!short.truncated)

  // Long output keeps the first and last lines and counts what it left out.
  let log = (1...1000).map { "line \($0)" }.joined(separator: "\n")
  let p = OutputPreview(log, maxLines: 300)
  t.expect(p.truncated)
  t.eq(p.totalLines, 1000)
  let lines = p.text.components(separatedBy: "\n")
  t.eq(lines.first, "line 1")
  t.eq(lines[149], "line 150")
  t.eq(lines[150], "… 700 more lines …")
  t.eq(lines[151], "line 851")
  t.eq(lines.last, "line 1000")

  // One enormous line (a whole file as escaped JSON) is cut by size, never mid-character.
  let wide = String(repeating: "é", count: 40_000)
  let w = OutputPreview(wide, maxBytes: 1000)
  t.expect(w.truncated)
  t.expect(w.text.utf8.count < 1200, "bounded: \(w.text.utf8.count)")
  t.expect(!w.text.contains("\u{FFFD}"), "no split scalars")
  t.expect(w.text.hasPrefix("éé") && w.text.hasSuffix("éé"))
}

func busyStreakTests(_ t: T) throws {
  var s = BusyStreak(needed: 3)
  // Busy spells shorter than the streak, broken by a quiet sample, never trigger.
  for _ in 0..<10 {
    t.expect(!s.record(share: 1)); t.expect(!s.record(share: 1)); t.expect(!s.record(share: 0.2))
  }
  // A solid streak triggers, then backs off: 3, then 6, then 12 more busy samples.
  var fired: [Int] = []
  for i in 1...21 where s.record(share: 0.99) { fired.append(i) }
  t.eq(fired, [3, 9, 21])
  // A quiet sample resets the backoff.
  t.expect(!s.record(share: 0))
  t.expect(!s.record(share: 1)); t.expect(!s.record(share: 1)); t.expect(s.record(share: 1))
  // The backoff is capped.
  s = BusyStreak(needed: 1)
  s.maxNeeded = 4
  var gaps: [Int] = [], last = 0
  for i in 1...40 where s.record(share: 1) { gaps.append(i - last); last = i }
  t.eq(Array(gaps.prefix(5)), [1, 2, 4, 4, 4])
}
