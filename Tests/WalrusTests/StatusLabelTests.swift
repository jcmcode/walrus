import Foundation
import WalrusCore

/// A reply whose `walrus-status` block lists `entries`.
private func reply(_ entries: [String]) -> String {
  "Summary line.\n\n```\(StatusFeature.fence)\n{\"items\": [\(entries.joined(separator: ","))]}\n```"
}

func statusLabelTests(_ t: T) throws {
  let work = #"{"category":"needs_work","title":"Fix it"}"#
  let done = #"{"category":"done","title":"Shipped"}"#

  // A list cut at the item cap keeps its rows and is labelled partial, not "no readable list".
  let capped = StatusParser.parse(reply(Array(repeating: work, count: StatusParser.maxItems + 5)), refs: [:])
  t.eq(capped.note, .partial)
  t.eq(capped.note?.heading, "Partial list")
  t.eq(capped.outcomeLabel, "\(StatusParser.maxItems) open · partial list")
  t.expect(!capped.isAllClear)

  // Every scanned entry done, but the scan stopped: still partial, never an all-clear.
  let allDone = StatusParser.parse(
    reply(Array(repeating: done, count: StatusParser.maxScanned + 1)), refs: [:], threadCount: 3)
  t.eq(allDone.items.count, 0)
  t.eq(allDone.note, .partial)
  t.eq(allDone.outcomeLabel, "partial list")
  t.expect(!allDone.isAllClear)

  // Partial and with unreadable entries: the skip count survives the note.
  var partialSkipped = capped
  partialSkipped.skippedItems = 2
  t.eq(partialSkipped.note, .partial)
  t.eq(partialSkipped.skippedLabel, "2 more entries in the agent's reply couldn't be read.")

  // Prose-only reply.
  let prose = StatusParser.parse("Everything looks fine, no block.", refs: [:])
  t.eq(prose.note, .prose("Everything looks fine, no block."))
  t.eq(prose.outcomeLabel, "reply not structured")
  t.expect(prose.note?.heading.contains("no readable list") == true)

  // A list of only unreadable entries: prose fallback plus a count without "more".
  let junk = StatusParser.parse(reply(["1", "2"]), refs: [:])
  t.eq(junk.items.count, 0)
  if case .prose = junk.note {} else { t.fail("expected prose note, got \(String(describing: junk.note))") }
  t.eq(junk.skippedLabel, "2 entries in the agent's reply couldn't be read.")

  // Saved report that couldn't be read, explicit or only a surviving skip count.
  t.eq(StatusReport(fallbackText: StatusReport.unreadableNote).note, .unreadable)
  t.eq(StatusReport(skippedItems: 1).note, .unreadable)
  t.eq(StatusReport(skippedItems: 1).outcomeLabel, "report unreadable")
  t.eq(StatusReport(skippedItems: 1).skippedLabel, "1 entry in the agent's reply couldn't be read.")

  // A genuine all-clear versus a run that had nothing to review.
  let clear = StatusParser.parse(reply([done]), refs: [:], threadCount: 4)
  t.eq(clear.note, nil)
  t.expect(clear.isAllClear && !clear.reviewedNothing)
  t.eq(clear.outcomeLabel, "nothing open")
  t.eq(clear.skippedLabel, nil)
  let empty = StatusReport(summary: "No open threads with activity yet.")
  t.expect(empty.isAllClear && empty.reviewedNothing)
  t.eq(empty.outcomeLabel, "no open threads")

  // Rows and no note.
  let rows = StatusParser.parse(reply([work, done]), refs: [:])
  t.eq(rows.note, nil)
  t.eq(rows.outcomeLabel, "1 open")
}
