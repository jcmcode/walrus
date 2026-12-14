import Foundation
import WalrusCore

func threadNavigationTests(_ t: T) throws {
  let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
  let order = [a, b, c]

  // Stepping wraps at both ends.
  t.eq(ThreadNavigation.step(from: a, in: order, by: 1), b)
  t.eq(ThreadNavigation.step(from: c, in: order, by: 1), a)
  t.eq(ThreadNavigation.step(from: a, in: order, by: -1), c)
  t.eq(ThreadNavigation.step(from: b, in: order, by: -4), a)
  // A selection outside the list (a terminal pane, or none) enters at the nearer end.
  t.eq(ThreadNavigation.step(from: d, in: order, by: 1), a)
  t.eq(ThreadNavigation.step(from: nil, in: order, by: -1), c)
  // Nowhere to go.
  t.eq(ThreadNavigation.step(from: a, in: [a], by: 1), nil)
  t.eq(ThreadNavigation.step(from: a, in: [], by: 1), nil)
  t.eq(ThreadNavigation.step(from: a, in: order, by: 0), nil)
  t.eq(ThreadNavigation.step(from: a, in: order, by: 3), nil)

  // Permissions outrank errors, which outrank unread; ties keep sidebar order.
  typealias C = ThreadNavigation.Candidate
  let candidates = [
    C(id: a, status: .idle, unread: true),
    C(id: b, status: .error),
    C(id: c, status: .working),
    C(id: d, status: .needsInput),
    C(id: e, status: .needsInput, unread: true),
  ]
  t.eq(ThreadNavigation.attentionQueue(candidates), [d, e, b, a])
  t.eq(C(id: a, status: .working, unread: true).attention, .unread)
  t.eq(C(id: a, status: .starting).attention, nil)
  // From a quiet thread: the most urgent. From a waiting one: the next, wrapping.
  t.eq(ThreadNavigation.nextAttention(from: c, in: candidates), d)
  t.eq(ThreadNavigation.nextAttention(from: nil, in: candidates), d)
  t.eq(ThreadNavigation.nextAttention(from: d, in: candidates), e)
  t.eq(ThreadNavigation.nextAttention(from: e, in: candidates), b)
  t.eq(ThreadNavigation.nextAttention(from: a, in: candidates), d)
  // An unread thread leaves the queue once opened; the walk carries on from where it stood.
  let afterRead = [
    C(id: a, status: .idle), C(id: b, status: .needsInput), C(id: c, status: .idle, unread: true),
  ]
  t.eq(ThreadNavigation.nextAttention(from: a, in: afterRead), b)
  t.eq(ThreadNavigation.nextAttention(from: a, in: afterRead, arrivedAs: .unread), c)
  t.eq(ThreadNavigation.nextAttention(from: c, in: afterRead, arrivedAs: .unread), b)
  // Arrived for an error since cleared: later errors first, then unread, then wrap.
  let cleared = [
    C(id: a, status: .needsInput), C(id: b, status: .idle), C(id: c, status: .error),
    C(id: d, status: .idle, unread: true),
  ]
  t.eq(ThreadNavigation.nextAttention(from: b, in: cleared, arrivedAs: .error), c)
  t.eq(ThreadNavigation.nextAttention(from: b, in: cleared, arrivedAs: .unread), d)
  t.eq(ThreadNavigation.nextAttention(from: e, in: cleared, arrivedAs: .unread), a)  // not listed
  // The only waiting thread is already selected, or nothing waits.
  t.eq(ThreadNavigation.nextAttention(from: d, in: [C(id: d, status: .needsInput), C(id: c, status: .idle)]), nil)
  t.eq(ThreadNavigation.nextAttention(from: c, in: [C(id: c, status: .idle)]), nil)

  // Unread threads: per thread, not per notification, and thread-less entries don't count.
  var feed = NotificationFeed()
  t.expect(feed.unreadThreadIDs.isEmpty)
  feed.add(AppNotification(kind: .finished, title: "one", threadID: a))
  feed.add(AppNotification(kind: .error, title: "two", threadID: a))
  feed.add(AppNotification(kind: .finished, title: "three", threadID: b))
  feed.add(AppNotification(kind: .usage, title: "limits"))
  t.eq(feed.unreadThreadIDs, [a, b])
  feed.markRead(feed.items.first { $0.title == "one" }!.id)
  t.eq(feed.unreadThreadIDs, [a, b])  // "two" is still unread
  feed.markRead(thread: a)
  t.eq(feed.unreadThreadIDs, [b])
  feed.markAllRead()
  t.expect(feed.unreadThreadIDs.isEmpty)

  // A subagent blocked on a permission puts its owner at permission priority: whatever the
  // owner's own status, and even after the owner was opened and its entry read.
  let owner = UUID(), quietOne = UUID(), failed = UUID()
  let withChild = [
    ThreadNavigation.Candidate(id: quietOne, status: .idle),
    ThreadNavigation.Candidate(id: failed, status: .error),
    ThreadNavigation.Candidate(id: owner, status: .working, unread: false, subagentWaiting: true),
  ]
  t.eq(withChild[2].attention, .permission)
  t.eq(ThreadNavigation.attentionQueue(withChild), [owner, failed])
  t.eq(ThreadNavigation.nextAttention(from: quietOne, in: withChild), owner)
  // It stays in the queue while the child waits, so the walk continues past it and wraps.
  t.eq(ThreadNavigation.nextAttention(from: owner, in: withChild), failed)
  t.eq(ThreadNavigation.nextAttention(from: failed, in: withChild), owner)
  t.eq(ThreadNavigation.Candidate(id: owner, status: .error, subagentWaiting: true).attention, .permission)
  t.eq(ThreadNavigation.Candidate(id: owner, status: .working).attention, nil)

  // One rule for the menu items, the key monitor and the palette.
  typealias Gate = NavigationGate
  let front = Gate.State(mainWindowKey: true)
  t.expect(Gate.allows(.attention, possible: true, from: .shortcut, state: front))
  // Nothing to do: the key is left alone (⌃Tab with one thread), from anywhere.
  t.expect(!Gate.allows(.attention, possible: false, from: .shortcut, state: front))
  t.expect(!Gate.allows(.attention, possible: false, from: .palette, state: front))
  // Another window has the keyboard, a sheet is up, or the palette is open.
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: false)))
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, sheetAttached: true)))
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, paletteOpen: true)))
  // The palette's own entries run with the palette open.
  t.expect(Gate.allows(.attention, possible: true, from: .palette, state: Gate.State(mainWindowKey: true, paletteOpen: true)))
  // ⌃Tab switches threads from the composer, and is left to any other text being edited.
  for focus in [Gate.Focus.composer, .other] {
    t.expect(Gate.allows(.cycleThreads, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, focus: focus)))
  }
  let renaming = Gate.State(mainWindowKey: true, focus: .otherText)
  t.expect(!Gate.allows(.cycleThreads, possible: true, from: .shortcut, state: renaming))
  // Only ⌃Tab: the other chords mean nothing to a text field.
  t.expect(Gate.allows(.attention, possible: true, from: .shortcut, state: renaming))
  t.expect(Gate.allows(.cycleThreads, possible: true, from: .palette, state: renaming))
  t.expect(!Gate.allows(.cycleThreads, possible: false, from: .shortcut, state: Gate.State(mainWindowKey: true, focus: .composer)))

  // `possible` is worked out only when the window state would allow the action.
  var asked = 0
  let probe: () -> Bool = { asked += 1; return true }
  t.expect(!Gate.allows(.attention, from: .shortcut, state: Gate.State(mainWindowKey: false), possible: probe))
  t.expect(!Gate.allows(.attention, from: .shortcut, state: Gate.State(mainWindowKey: true, sheetAttached: true), possible: probe))
  t.expect(!Gate.allows(.cycleThreads, from: .shortcut, state: renaming, possible: probe))
  t.eq(asked, 0)
  t.expect(Gate.allows(.attention, from: .shortcut, state: front, possible: probe))
  t.expect(Gate.allows(.cycleThreads, from: .palette, state: renaming, possible: probe))
  t.eq(asked, 2)
  t.expect(!Gate.allows(.attention, from: .shortcut, state: front, possible: { false }))

  // The only thing waiting is a subagent of the thread already in front: it is its own
  // destination while that subagent is still to be opened, and nowhere once it is.
  let alone = [
    ThreadNavigation.Candidate(id: quietOne, status: .idle),
    ThreadNavigation.Candidate(id: owner, status: .working, subagentWaiting: true),
  ]
  t.eq(ThreadNavigation.nextAttention(from: owner, in: alone), nil)
  t.eq(ThreadNavigation.nextAttention(from: owner, in: alone, currentHasMore: true), owner)
  // With somewhere else to go, the walk still moves on.
  t.eq(ThreadNavigation.nextAttention(from: owner, in: withChild, currentHasMore: true), failed)
  t.eq(ThreadNavigation.nextAttention(from: quietOne, in: alone, currentHasMore: true), owner)
}
