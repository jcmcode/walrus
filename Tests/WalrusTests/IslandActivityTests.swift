import Foundation
import WalrusCore

func islandActivityTests(_ t: T) throws {
  let project = UUID()
  let now = Date(timeIntervalSince1970: 1_000)
  func thread(_ title: String) -> ThreadInfo { ThreadInfo(projectID: project, agent: "test", title: title, cwd: "/tmp") }
  let running = thread("A"), waiting = thread("B"), finished = thread("C"), starting = thread("D")
  var child = thread("E"), archived = thread("F"), hidden = thread("G"), terminal = thread("H")
  child.parentThreadID = running.id
  archived.archived = true
  hidden.isStatusAgent = true
  terminal.terminalHandoff = true
  let threads = [finished, starting, child, running, archived, hidden, waiting, terminal]
  var states: [UUID: ThreadStatus] = [finished.id: .idle, starting.id: .starting, child.id: .working,
    running.id: .working, archived.id: .working, hidden.id: .needsInput, waiting.id: .needsInput, terminal.id: .working]

  func activity(_ seconds: TimeInterval, replying: UUID? = nil) -> IslandActivity {
    IslandActivity(threads: threads, completions: [finished.id: now], replyingTo: replying,
      now: now.addingTimeInterval(seconds)) { states[$0] }
  }

  let busy = activity(0)
  t.eq(busy.rows.count, 5)
  t.eq(busy.rows.first?.id, waiting.id)
  t.eq(busy.rows.last?.id, finished.id)
  t.eq(IslandActivity.owner(of: child, in: threads), running.id)
  var terminalParent = running
  terminalParent.terminalHandoff = true
  t.eq(IslandActivity.owner(of: child, in: [child, terminalParent]), running.id)
  t.eq(busy.needsInput, 1)
  t.eq(busy.running, 3)
  t.eq(busy.peek, nil)
  t.expect(busy.visible(expanded: false, showWhenIdle: false))

  states[waiting.id] = .working
  t.eq(activity(0).peek?.id, finished.id)
  states = [finished.id: .idle]
  t.expect(activity(7).visible(expanded: false, showWhenIdle: false))
  let retracted = activity(IslandActivity.peekDuration)
  t.eq(retracted.rows.map(\.id), [finished.id])
  t.expect(!retracted.visible(expanded: false, showWhenIdle: false))
  t.expect(retracted.visible(expanded: true, showWhenIdle: false))
  t.expect(retracted.visible(expanded: false, showWhenIdle: true))
  t.expect(activity(IslandActivity.recentDuration).rows.isEmpty)
  t.eq(activity(IslandActivity.recentDuration, replying: finished.id).rows.first?.phase, .ready)

  states[finished.id] = .starting
  t.eq(activity(1).peek, nil)
  t.eq(activity(1).rows.first?.phase, .starting)
  states[finished.id] = .error
  t.expect(activity(1).rows.isEmpty)
  t.eq(activity(1, replying: finished.id).rows.first?.phase, .failed)
  states[finished.id] = nil
  t.expect(activity(1).rows.isEmpty)

  for parent in [archived.id, hidden.id, child.id, UUID()] {
    child.parentThreadID = parent
    let retired = IslandActivity(threads: [archived, hidden, child], completions: [:], replyingTo: nil, now: now) { _ in .working }
    t.expect(retired.rows.isEmpty)
  }

  child.parentThreadID = running.id
  var grandchild = thread("I")
  grandchild.parentThreadID = child.id
  t.eq(IslandActivity.owner(of: grandchild, in: [running, child, grandchild]), running.id)
  states = [waiting.id: .needsInput]
  t.expect(activity(500).visible(expanded: false, showWhenIdle: false))
}

func islandLayoutTests(_ t: T) throws {
  let thread = ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp")
  let now = Date()
  let live = IslandActivity(threads: [thread], completions: [:], replyingTo: nil, now: now) { _ in .working }
  let finish = IslandActivity(threads: [thread], completions: [thread.id: now], replyingTo: nil, now: now) { _ in .idle }
  let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
  let visible = CGRect(x: 0, y: 80, width: 1728, height: 1005)
  let left = CGRect(x: 0, y: 1085, width: 771, height: 32)
  let right = CGRect(x: 956, y: 1085, width: 772, height: 32)
  func layout(_ activity: IslandActivity, _ l: CGRect?, _ r: CGRect?, expanded: Bool = false,
    composing: Bool = false, hovered: Bool = false) -> IslandLayout
  {
    IslandLayout(screenFrame: screen, visibleFrame: visible, safeTop: 32, left: l, right: r,
      activity: activity, expanded: expanded, composing: composing, hovered: hovered)
  }

  // An odd-width camera on a Retina display puts the true anchor half a point off center.
  // Every state, including the hover and reply frames, must leave that same camera clear.
  for notch in [true, false] {
    let l = notch ? left : nil, r = notch ? right : nil
    let center = notch ? (left.maxX + right.minX) / 2 : visible.midX
    let top = notch ? screen.maxY : visible.maxY - 6
    let compact = layout(live, l, r)
    let hover = layout(live, l, r, hovered: true)
    let peek = layout(finish, l, r)
    let open = layout(live, l, r, expanded: true)
    let reply = layout(live, l, r, expanded: true, composing: true)
    for mode in [compact, hover, peek, open, reply] {
      t.eq(mode.frame.midX, center)
      t.eq(mode.frame.maxY, top)
      t.eq(mode.expandedWidth, open.frame.width)
      t.eq(mode.peekWidth, peek.frame.width)
      if notch {
        t.eq(mode.frame.minX + mode.notchWingWidth(at: mode.frame.width), left.maxX)
        t.eq(mode.frame.maxX - mode.notchWingWidth(at: mode.frame.width), right.minX)
        t.eq(mode.cutout, 185)
        t.eq(mode.notchWingWidth(at: mode.cutout - 1), 0)
      } else {
        t.eq(mode.notchWingWidth(at: mode.frame.width), 0)
      }
    }
    for (smaller, larger) in [(compact, hover), (hover, peek), (peek, open)] {
      t.expect(larger.frame.minX < smaller.frame.minX)
      t.expect(larger.frame.maxX > smaller.frame.maxX)
      t.expect(larger.frame.minY < smaller.frame.minY)
    }
    t.eq(hover.frame.width - compact.frame.width, 12)
    t.eq(hover.frame.height - compact.frame.height, 3)
    t.eq(peek.frame.height, peek.headerHeight + IslandLayout.peekHeight)
    t.eq(reply.frame.height, reply.headerHeight + IslandLayout.composerHeight)
    t.eq(open, layout(live, l, r, expanded: true, hovered: true))
  }

  let flat = layout(live, nil, nil)
  t.eq(layout(live, right, left), flat)
  t.eq(layout(live, left, nil), flat)
  t.eq(layout(live, .zero, right), flat)

  // On flat displays the pill must also fit double-digit counts in the monospaced
  // themes. A camera display uses its fixed-width count wing for both.
  let many = (0..<12).map { _ in ThreadInfo(projectID: thread.projectID, agent: "fake", cwd: "/tmp") }
  for status in [ThreadStatus.working, .needsInput] {
    func compactActivity(_ threads: [ThreadInfo]) -> IslandActivity {
      IslandActivity(threads: threads, completions: [:], replyingTo: nil, now: now) { _ in status }
    }
    let single = compactActivity([thread]), dozen = compactActivity(many)
    let wider = layout(dozen, nil, nil).frame
    t.expect(wider.width > layout(single, nil, nil).frame.width)
    t.eq(wider.midX, flat.frame.midX)
    t.eq(layout(dozen, left, right).frame, layout(single, left, right).frame)
  }

  // Keep the island completely on screen with an off-center notch, even when the
  // remaining space on the narrower side is too small for the requested open width.
  let smallScreen = CGRect(x: -850, y: -80, width: 410, height: 140)
  let smallVisible = smallScreen.insetBy(dx: 0, dy: 8)
  let leftEdge = CGRect(x: -850, y: 32, width: 30, height: 28)
  let rightEdge = CGRect(x: -710, y: 32, width: 270, height: 28)
  let constrained = IslandLayout(screenFrame: smallScreen, visibleFrame: smallVisible, safeTop: 28,
    left: leftEdge, right: rightEdge, activity: live, expanded: true, composing: true)
  t.expect(smallScreen.contains(constrained.frame))
  t.eq(constrained.frame.minX + constrained.notchWingWidth(at: constrained.frame.width), leftEdge.maxX)
  t.eq(constrained.frame.maxX - constrained.notchWingWidth(at: constrained.frame.width), rightEdge.minX)
  t.eq(constrained.frame.minY, smallVisible.minY)
  t.eq(constrained.frame.maxY, smallScreen.maxY)
}
