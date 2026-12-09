import AppKit
import SwiftUI
import WalrusCore

/// Part of `WALRUS_SNAPSHOT_ONLY=LayoutSoak`: prompt jumps and find against the soak's
/// long transcript, in a real scroll view.
///
/// Both land on rows whose pages are unmeasured placeholders, which is where a jump can
/// miss (the page mounts at a different height than its estimate) or fight the reading
/// anchor. Each step checks where the row actually ended up, and the find bar is left
/// open over a marked row while the idle main thread is measured.
@MainActor
enum TranscriptToolsSoak {
  static func check(
    scroll: NSScrollView, session: ThreadSession, idleBudget: Double, cpu: (TimeInterval) -> Double
  ) {
    func fail(_ message: String) -> Never {
      print("layout-soak: \(message)")
      exit(1)
    }
    func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    guard let controller = TranscriptCommands.shared.controller(for: session.thread.id) else {
      fail("the transcript never registered for commands")
    }
    let scrolling = controller.scrollState
    let rows = session.rows
    let viewport = scroll.contentView.bounds.height
    func offset(_ index: Int) -> CGFloat? {
      scrolling.visibleOffset(
        ofRow: rows[index].id, in: TranscriptNavigation.location(of: index, rowCount: rows.count).page)
    }
    func top() -> Int? { scrolling.topRow(in: rows.map(\.id))?.index }

    // Previous prompt, from the latest output back across several pages.
    scrolling.jumpToLatest()
    spin(0.4)
    var last = rows.count
    var worst: CGFloat = 0
    for step in 1...12 {
      controller.jumpToPrompt(.previous)
      spin(0.75)
      guard let index = top(), rows[index].item.kind == .user, index < last else {
        fail("previous prompt \(step) landed on row \(top().map(String.init) ?? "?") after \(last)")
      }
      guard let shift = offset(index), abs(shift) <= 2 else {
        fail("previous prompt \(step) left its row \(offset(index).map { "\(Int($0)) pt" } ?? "unmounted") from the top")
      }
      guard !scrolling.following else { fail("a prompt jump kept following the latest output") }
      worst = max(worst, abs(shift))
      last = index
    }
    // Next prompt retraces the same rows, then returns to the latest output.
    var forward = 0
    while !scrolling.following {
      controller.jumpToPrompt(.next)
      spin(0.75)
      forward += 1
      if scrolling.following { break }
      guard let index = top(), index > last else {
        fail("next prompt \(forward) didn't move forward from row \(last)")
      }
      if rows[index].item.kind == .user, let shift = offset(index) { worst = max(worst, abs(shift)) }
      last = index
      guard forward <= 40 else { fail("next prompt never reached the latest output") }
    }
    print(String(format: "layout-soak: 12 prompt jumps back and %d forward landed within %.1f pt, then followed again",
      forward, worst))

    // Find: a phrase that only an early stretch of the transcript contains, searched
    // from the bottom, so the first match is some twenty pages away.
    let query = "of reply 3"
    let expected = TranscriptSearch.matches(items: rows.map(\.item), query: query)
    guard expected.count > 1 else {
      // A real transcript (`WALRUS_SOAK_TRANSCRIPT`) has its own text.
      print("layout-soak: find skipped, the transcript has no test phrase")
      return
    }
    controller.openFind()
    controller.find.query = query
    spin(1.2)
    guard controller.find.matches == expected else {
      fail("find reported \(controller.find.matches.count) matching rows, expected \(expected.count)")
    }
    func checkCurrent(_ label: String) {
      guard let match = controller.find.currentMatch else { fail("find has no current match after \(label)") }
      guard let shift = offset(match.index) else { fail("find \(label) left its row unmounted") }
      // The row may start above the viewport when the occurrence is far into it.
      guard shift < viewport - 60 else { fail("find \(label) left its row \(Int(shift)) pt down, below the pane") }
      guard controller.find.mark(for: match.id).state == .current(expand: match.inDetail) else {
        fail("find \(label) didn't mark its row")
      }
    }
    checkCurrent("typing")
    for step in 1..<expected.count {
      controller.step(-1)
      spin(0.75)
      checkCurrent("previous \(step)")
    }
    let idle = cpu(2)
    print(String(format: "layout-soak: find stepped through %d rows; idle main-thread CPU with the bar open %.1f%%",
      expected.count, idle * 100))
    if idle > idleBudget { fail("the find bar keeps the main thread busy") }
    let marked = controller.find.currentMatch
    controller.closeFind()
    spin(0.3)
    if let marked, controller.find.mark(for: marked.id).state != .none { fail("closing find left a row marked") }

    // Prompt jumps under an open bar. A jump lands its row below the bar, so the row
    // "under the top edge" has to be read there too, or Next Prompt finds the same one.
    controller.openFind()
    controller.find.query = ""
    scrolling.jumpToLatest()
    spin(0.4)
    var under: [Int] = []
    for step in 1...3 {
      controller.jumpToPrompt(.previous)
      spin(0.75)
      guard let index = controller.topRow()?.index, rows[index].item.kind == .user, index < under.last ?? rows.count else {
        fail("previous prompt \(step) under the find bar landed on row \(controller.topRow().map { String($0.index) } ?? "?")")
      }
      under.append(index)
    }
    for expected in [under[1], under[0]] {
      controller.jumpToPrompt(.next)
      spin(0.75)
      guard controller.topRow()?.index == expected else {
        fail("next prompt under the find bar stayed on row \(controller.topRow().map { String($0.index) } ?? "?"), expected \(expected)")
      }
    }

    // Output streaming into the last row is found though the row count doesn't change.
    let saved = session.items
    defer {
      controller.closeFind()
      session.items = saved
      spin(0.3)
    }
    controller.find.query = "zebra crossing"
    spin(0.8)
    guard controller.find.matches.isEmpty else { fail("the transcript already has the streaming test phrase") }
    session.items.append(ChatItem(id: "soak-find-reply", kind: .assistant, text: "A reply in progress."))
    spin(1.0)
    for word in [" It", " mentions", " a zebra", " crossing."] {
      session.items[session.items.count - 1].text += word
      spin(0.05)
    }
    spin(1.2)
    guard controller.find.matches.map(\.id) == ["soak-find-reply"] else {
      fail("find missed text streamed into the last row (\(controller.find.matches.count) matches)")
    }

    // A tool row opened to show the match inside it closes again when the match moves on.
    let ids = ["soak-find-tool-0", "soak-find-tool-1"]
    session.items = saved + ids.map { id in
      ChatItem(id: id, kind: .tool, tool: ToolInfo(
        id: id, title: "Run a step", kind: "execute", status: "completed",
        content: [.text("first line\nokapi sighting\nthird line\nlast line")]))
    } + [ChatItem(id: "soak-find-end", kind: .assistant, text: "Done.")]
    spin(0.5)
    func height(_ id: String) -> CGFloat {
      scrolling.height(ofRow: id, in: TranscriptNavigation.location(of: session.rows.firstIndex { $0.id == id } ?? 0, rowCount: session.rows.count).page) ?? -1
    }
    let closed = ids.map(height)
    guard closed.allSatisfy({ $0 > 0 }) else { fail("the tool rows for the find test never mounted") }
    controller.find.query = "okapi sighting"
    spin(1.2)
    guard let first = controller.find.currentMatch?.id, let a = ids.firstIndex(of: first), controller.find.matches.count == 2 else {
      fail("find didn't land on a tool row's output (\(controller.find.matches.count) matches)")
    }
    let b = 1 - a
    guard height(ids[a]) > closed[a] + 20, abs(height(ids[b]) - closed[b]) <= 1 else {
      fail("find didn't open the tool row holding its match")
    }
    controller.step(1)
    spin(0.75)
    guard controller.find.currentMatch?.id == ids[b], height(ids[b]) > closed[b] + 20 else {
      fail("find didn't open the next tool row")
    }
    guard abs(height(ids[a]) - closed[a]) <= 1 else { fail("a tool row find opened stayed open after the match moved on") }
    controller.closeFind()
    spin(0.5)
    guard abs(height(ids[b]) - closed[b]) <= 1 else { fail("a tool row find opened stayed open after the bar closed") }
    print("layout-soak: find kept up with a streaming reply and closed the tool rows it opened; prompt jumps moved under the bar")
  }
}
