import Foundation
import WalrusCore

func statusSummaryTests(_ t: T) {
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  let recent = now.addingTimeInterval(-10 * 60)
  let elapsed = now.addingTimeInterval(-30 * 60)

  func summary(
    _ settings: StatusSettings, open: Bool, lastRun: Date? = nil, covered: Bool = false
  ) -> String {
    StatusSchedule.summary(
      settings, lastRun: lastRun, waitingForActivity: covered, hasOpenThreads: open, now: now,
      time: { "+\(Int($0.timeIntervalSince(now) / 60))m" })
  }

  for onlyWhenActive in [false, true] {
    let manual = StatusSettings(onlyWhenActive: onlyWhenActive)
    t.eq(summary(manual, open: false), "Runs only when you click Run.")
    t.eq(summary(manual, open: true, lastRun: recent, covered: true), "Runs only when you click Run.")

    let scheduled = StatusSettings(intervalMinutes: 30, onlyWhenActive: onlyWhenActive)
    let cadence = "Runs every 30 minutes" + (onlyWhenActive ? " while threads are changing" : "")
    let waiting = cadence + "; waiting for an open thread."
    let soon = cadence + "; next run within a minute."
    let later = cadence + "; next run about +20m."
    t.eq(summary(scheduled, open: false), waiting)
    t.eq(summary(scheduled, open: false, lastRun: recent, covered: true), waiting)
    t.eq(summary(scheduled, open: true), soon)
    t.eq(summary(scheduled, open: true, lastRun: recent), later)
    t.eq(summary(scheduled, open: true, lastRun: elapsed), soon)
    t.eq(
      summary(scheduled, open: true, lastRun: elapsed, covered: true),
      onlyWhenActive ? cadence + "; next run after new thread activity." : soon)
  }
}
