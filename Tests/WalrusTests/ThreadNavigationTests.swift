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

  // One rule for the key monitor, the menu items and the palette.
  typealias Gate = NavigationGate
  let front = Gate.State(mainWindowKey: true)
  t.expect(Gate.allows(.attention, possible: true, from: .shortcut, state: front))
  t.expect(Gate.allows(.pane, possible: true, from: .shortcut, state: front))
  // Nothing to do: the key is left alone (⌃Tab with one thread), from anywhere.
  t.expect(!Gate.allows(.attention, possible: false, from: .shortcut, state: front))
  t.expect(!Gate.allows(.attention, possible: false, from: .palette, state: front))
  // Another window has the keyboard, a sheet is up, or the palette is open.
  t.expect(!Gate.allows(.pane, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: false)))
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: false)))
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, sheetAttached: true)))
  t.expect(!Gate.allows(.attention, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, paletteOpen: true)))
  // The palette's own entries run with the palette open.
  t.expect(Gate.allows(.attention, possible: true, from: .palette, state: Gate.State(mainWindowKey: true, paletteOpen: true)))
  // Pane actions need the panes on screen; stepping threads from the Session Board is fine.
  let board = Gate.State(mainWindowKey: true, workspaceShowing: false)
  t.expect(!Gate.allows(.pane, possible: true, from: .shortcut, state: board))
  t.expect(!Gate.allows(.pane, possible: true, from: .palette, state: board))
  t.expect(Gate.allows(.attention, possible: true, from: .shortcut, state: board))
  t.expect(Gate.allows(.attention, possible: true, from: .palette, state: board))

  // ⌃Tab switches threads from the composer, and is left to any other text being edited.
  for focus in [Gate.Focus.composer, .other] {
    t.expect(Gate.allows(.cycleThreads, possible: true, from: .shortcut, state: Gate.State(mainWindowKey: true, focus: focus)))
  }
  let renaming = Gate.State(mainWindowKey: true, focus: .otherText)
  t.expect(!Gate.allows(.cycleThreads, possible: true, from: .shortcut, state: renaming))
  // Only ⌃Tab: the other chords mean nothing to a text field.
  t.expect(Gate.allows(.attention, possible: true, from: .shortcut, state: renaming))
  t.expect(Gate.allows(.pane, possible: true, from: .shortcut, state: renaming))
  t.expect(Gate.allows(.cycleThreads, possible: true, from: .palette, state: renaming))
  t.expect(!Gate.allows(.cycleThreads, possible: false, from: .shortcut, state: Gate.State(mainWindowKey: true, focus: .composer)))
  t.expect(Gate.allows(.cycleThreads, possible: true, from: .shortcut, state: board))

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

/// Keyboard pane focus: the neighbour is the pane visually beside the active one.
func workspacePaneFocusTests(_ t: T) {
  let a = UUID(), b = UUID(), c = UUID(), d = UUID()
  var layout = WorkspaceLayout()
  layout.open(a)
  t.eq(layout.neighbor(of: a, toward: .trailing), nil)
  // a | b
  layout.place(b, beside: a, edge: .trailing)
  t.eq(layout.neighbor(of: a, toward: .trailing), b)
  t.eq(layout.neighbor(of: b, toward: .leading), a)
  t.eq(layout.neighbor(of: a, toward: .leading), nil)
  t.eq(layout.neighbor(of: a, toward: .top), nil)
  t.eq(layout.neighbor(of: a, toward: .bottom), nil)
  t.eq(layout.neighbor(of: UUID(), toward: .leading), nil)
  // (a over c) | (b over d): a 2x2 grid.
  layout.place(c, beside: a, edge: .bottom)
  layout.place(d, beside: b, edge: .bottom)
  t.eq(layout.neighbor(of: a, toward: .bottom), c)
  t.eq(layout.neighbor(of: c, toward: .top), a)
  t.eq(layout.neighbor(of: c, toward: .trailing), d)  // the pane level with it, not b
  t.eq(layout.neighbor(of: d, toward: .leading), c)
  t.eq(layout.neighbor(of: b, toward: .leading), a)
  t.eq(layout.neighbor(of: d, toward: .bottom), nil)
  t.eq(layout.neighbor(of: d, toward: .trailing), nil)
  // Zoomed: the neighbours aren't on screen.
  layout.toggleZoom(a)
  t.eq(layout.neighbor(of: a, toward: .trailing), nil)
  layout.toggleZoom(a)
  t.eq(layout.neighbor(of: a, toward: .trailing), b)

  // a | (b over c), with the right column split unevenly: from a, the taller pane wins.
  var uneven = WorkspaceLayout()
  uneven.open(a)
  uneven.place(b, beside: a, edge: .trailing)
  uneven.place(c, beside: b, edge: .bottom)
  t.eq(uneven.neighbor(of: a, toward: .trailing), b)  // tie: the first of them
  if case .split(_, _, _, _, .split(let inner, _, _, _, _))? = uneven.root {
    uneven.resize(inner, fraction: 0.25)
    t.eq(uneven.neighbor(of: a, toward: .trailing), c)
  } else {
    t.expect(false, "expected a nested split")
  }
  t.eq(uneven.neighbor(of: b, toward: .leading), a)
  t.eq(uneven.neighbor(of: c, toward: .leading), a)
  t.eq(uneven.neighbor(of: b, toward: .bottom), c)

  // Three columns: focus moves one column at a time.
  var columns = WorkspaceLayout()
  columns.open(a)
  columns.place(b, beside: a, edge: .trailing)
  columns.place(c, beside: b, edge: .trailing)
  t.eq(columns.neighbor(of: a, toward: .trailing), b)
  t.eq(columns.neighbor(of: b, toward: .trailing), c)
  t.eq(columns.neighbor(of: c, toward: .leading), b)
}
