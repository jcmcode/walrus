import Foundation
import WalrusCore

/// Companion panes (terminals, notes, browsers) follow their owner thread on and off screen.
func workspaceCompanionTests(_ t: T) throws {
  watchedPaneTests(t)
  let x = UUID(), y = UUID(), z = UUID(), t1 = UUID(), t2 = UUID(), u1 = UUID()
  let names = [x: "X", y: "Y", z: "Z", t1: "t1", t2: "t2", u1: "u1"]
  /// The tree as `h(a,v(b,c))`: h/v is the split axis, fractions are checked separately.
  func shape(_ node: WorkspaceNode?) -> String {
    switch node {
    case nil: return "-"
    case .pane(let id): return names[id] ?? "?"
    case .split(_, let axis, _, let a, let b)?: return "\(axis == .horizontal ? "h" : "v")(\(shape(a)),\(shape(b)))"
    }
  }
  func fractions(_ node: WorkspaceNode?) -> [Double] {
    guard case .split(_, _, let f, let a, let b)? = node else { return [] }
    return [f] + fractions(a) + fractions(b)
  }

  // Attach splits the owner; a second attach stacks under the first.
  var l = WorkspaceLayout()
  l.open(x)
  t.expect(l.attach(t1, to: x, edge: .trailing))
  t.eq(shape(l.root), "h(X,t1)")
  t.eq(l.active, t1)
  t.expect(l.attach(t2, to: x, edge: .trailing, focus: false))
  t.eq(shape(l.root), "h(X,v(t1,t2))")
  t.eq(l.active, t1)
  t.eq(l.owner(of: t2), x)
  t.eq(l.companions(of: x), [t1, t2])
  // Attaching to a companion attaches to its owner (groups don't nest); an owner can't be attached.
  t.expect(!l.attach(x, to: y))
  guard case .split(let outer, _, _, _, _)? = l.root else { return t.fail("expected split") }
  l.resize(outer, fraction: 0.3)

  // Opening another thread stashes the group; reopening restores its arrangement and sizes.
  l.focus(x)
  l.open(y)
  t.eq(shape(l.root), "Y")
  t.eq(l.threadIDs, [y])
  t.eq(l.stashedIDs, [t1, t2])
  t.eq(l.companions(of: x), [t1, t2])
  l.open(x)
  t.eq(shape(l.root), "h(X,v(t1,t2))")
  t.eq(fractions(l.root), [0.3, 0.5])
  t.eq(l.stash, [:])
  t.eq(l.active, x)

  // Navigating from an active companion replaces the whole group.
  l.focus(t2)
  l.open(y)
  t.eq(shape(l.root), "Y")
  t.eq(l.active, y)
  l.open(x)
  t.eq(shape(l.root), "h(X,v(t1,t2))")

  // Other panes stay put around the group.
  t.expect(l.place(z, beside: x, edge: .leading))
  t.eq(shape(l.root), "h(h(Z,X),v(t1,t2))")
  l.focus(x)
  l.open(y)
  t.eq(shape(l.root), "h(Z,Y)")
  l.open(x)
  t.eq(shape(l.root), "h(Z,h(X,v(t1,t2)))")
  // Already visible: just focus.
  l.open(z)
  t.eq(l.active, z)
  t.eq(shape(l.root), "h(Z,h(X,v(t1,t2)))")

  // A hidden owner's new companion waits in its stash and comes back around it.
  t.expect(l.attach(u1, to: y))
  t.eq(l.threadIDs.contains(u1), false)
  t.eq(l.companions(of: y), [u1])
  l.focus(t1)
  l.open(y)
  t.eq(shape(l.root), "h(Z,h(Y,u1))")
  t.eq(l.companions(of: x), [t1, t2])

  // Closing an owner stashes its companions; reopening brings them back.
  l.remove(y)
  t.eq(shape(l.root), "Z")
  t.eq(l.active, z)
  t.eq(l.companions(of: y), [u1])
  l.open(y)
  t.eq(shape(l.root), "h(Y,u1)")
  // Closing a companion forgets it.
  l.remove(u1)
  t.eq(shape(l.root), "Y")
  t.eq(l.owner(of: u1), nil)
  t.eq(l.companions(of: y), [])

  // Sidebar center drop on a companion replaces its group; a visible swap stays a swap.
  l.open(x)
  t.eq(shape(l.root), "h(X,v(t1,t2))")
  t.expect(l.place(y, beside: t1, edge: nil))
  t.eq(shape(l.root), "Y")
  t.eq(l.companions(of: x), [t1, t2])
  t.expect(l.place(z, beside: y, edge: .leading))
  t.expect(l.place(z, beside: y, edge: nil))
  t.eq(shape(l.root), "h(Y,Z)")
  t.eq(l.stashedIDs, [t1, t2])
  // An owner dropped at an edge from the sidebar brings its group.
  t.expect(l.place(x, beside: y, edge: .bottom))
  t.eq(shape(l.root), "h(v(Y,h(X,v(t1,t2))),Z)")
  // A companion moved within its group keeps its owner; moved beside another pane it becomes
  // standalone there and stays when its owner leaves.
  t.expect(l.place(t1, beside: t2, edge: .trailing))
  t.eq(l.owner(of: t1), x)
  t.eq(shape(l.root), "h(v(Y,h(X,h(t2,t1))),Z)")
  t.expect(l.place(t1, beside: z, edge: .trailing))
  t.eq(l.owner(of: t1), nil)
  l.remove(x)
  t.eq(shape(l.root), "h(Y,h(Z,t1))")
  t.eq(l.companions(of: x), [t2])

  // A companion dropped beside a pane the app says is its owner's own (a subagent of the chat,
  // which the layout can't know) keeps its owner, through the spaces wrapper too.
  do {
    let chat = UUID(), sub = UUID(), browser = UUID(), other = UUID(), project = UUID()
    var spaces = ProjectSpaces()
    spaces.open(chat, in: project)
    spaces.attach(browser, to: chat, in: project, focus: false)
    spaces.open(sub, in: project)  // the chat leaves with its browser…
    spaces.place(other, of: project, beside: sub, edge: .trailing)
    spaces.dock(browser, in: project, beside: sub, edge: .trailing, owner: chat)  // …which shows by the subagent
    let related: (UUID, UUID) -> Bool = { target, owner in target == sub && owner == chat }
    t.expect(spaces.place(browser, of: project, beside: sub, edge: .bottom, ownerRelated: related))
    t.eq(spaces.owner(of: browser), chat)
    // Beside an unrelated pane it becomes standalone, as before.
    t.expect(spaces.place(browser, of: project, beside: other, edge: .bottom, ownerRelated: related))
    t.eq(spaces.owner(of: browser), nil)
  }

  // Zoom on a companion clears when its owner closes.
  l.open(x)
  l.toggleZoom(t2)
  t.eq(l.zoomed, t2)
  l.remove(x)
  t.eq(l.zoomed, nil)

  // Forgetting a hidden owner returns its unreachable companions.
  t.eq(l.forget(x), [t2])
  t.eq(l.owner(of: t1), nil)
  t.eq(l.stash, [:])

  try workspaceCompanionPersistenceTests(t)
  workspaceCompanionSpacesTests(t)
  try workspaceCompanionGuardTests(t)
  workspaceCompanionAnchorTests(t)
  try workspaceCompanionLenientDecodeTests(t)
}

/// Edge cases around groups: close guards, duplicate-free attach and dock, background stashing,
/// navigation targets, group queries and detaching.
private func workspaceCompanionGuardTests(_ t: T) throws {
  let x = UUID(), y = UUID(), z = UUID(), t1 = UUID(), t2 = UUID(), u1 = UUID()

  // A chat whose group is the whole screen can't be closed (it would blank the workspace);
  // its terminal can, and so can the chat once something else is on screen.
  var l = WorkspaceLayout()
  l.open(x)
  t.expect(!l.canClose(x))
  l.attach(t1, to: x)
  t.expect(!l.canClose(x))
  t.expect(l.canClose(t1))
  l.place(z, beside: x, edge: .leading)
  t.expect(l.canClose(x))
  t.expect(!l.canClose(y))
  t.eq(l.group(containing: t1).anchor, x)
  t.eq(l.group(containing: t1).members, [x, t1])
  t.eq(l.group(containing: x).members, [x, t1])
  t.eq(l.group(containing: z).members, [z])

  // Attaching (or docking) a pane already waiting in a hidden owner's stash doesn't duplicate it.
  var h = WorkspaceLayout()
  h.open(y)
  t.expect(h.attach(u1, to: x))
  t.expect(h.attach(u1, to: x))
  h.dock(u1, beside: nil, edge: .trailing, owner: x)
  t.eq(h.stashedIDs, [u1])
  h.open(x)
  t.eq(h.threadIDs, [x, u1])

  // Docking a stashed companion without an owner shows it standalone and takes it out of the
  // stash, so it is never both on screen and waiting with its owner.
  var s = WorkspaceLayout()
  s.open(y)
  t.expect(s.attach(u1, to: x))
  s.dock(u1, beside: y, edge: .trailing)
  t.eq(s.threadIDs, [y, u1])
  t.eq(s.stashedIDs, [])
  t.eq(s.owner(of: u1), nil)
  s.open(x, replacing: y)
  t.eq(s.threadIDs, [x, u1])

  // A background repair queues a companion for a visible owner without splitting the screen;
  // it joins the group the next time the owner leaves and comes back.
  var b = WorkspaceLayout()
  b.open(x)
  b.attach(t1, to: x, focus: false)
  t.expect(b.stashCompanion(t2, for: x))
  t.eq(b.threadIDs, [x, t1])
  t.eq(b.stashedIDs, [t2])
  t.eq(b.companions(of: x), [t1, t2])
  t.expect(!b.stashCompanion(t1, for: x))  // already visible
  // It survives a save and restore.
  var saved = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(b))
  saved.restore(available: [x, t1, t2], fallback: nil)
  t.eq(saved.stashedIDs, [t2])
  b.focus(x)
  b.open(y)
  t.eq(b.threadIDs, [y])
  t.eq(Set(b.stashedIDs), [t1, t2])
  b.open(x)
  t.eq(b.threadIDs, [x, t1, t2])
  t.eq(b.stash, [:])
  // Showing a queued companion explicitly takes it out of the queue (shown once).
  var q = WorkspaceLayout()
  q.open(x)
  q.stashCompanion(t1, for: x)
  t.expect(q.attach(t1, to: x))
  t.eq(q.threadIDs, [x, t1])
  t.eq(q.stash, [:])
  // A hidden owner's queued companion goes into its regular stash.
  var hidden = WorkspaceLayout()
  hidden.open(y)
  t.expect(hidden.stashCompanion(t1, for: x))
  hidden.open(x)
  t.eq(hidden.threadIDs, [x, t1])

  // Opening a chat while a standalone terminal is active can target the last chat instead.
  var n = WorkspaceLayout()
  n.open(x)
  n.dock(u1, beside: x, edge: .trailing)
  n.open(u1)
  t.eq(n.active, u1)
  n.open(y, replacing: x)
  t.eq(n.threadIDs, [y, u1])
  t.eq(n.active, y)
  // An off-screen target falls back to the first pane; plain `open` replaces the active pane.
  n.open(z, replacing: x)
  t.eq(n.threadIDs, [z, u1])
  n.focus(u1)
  n.open(x)
  t.eq(n.threadIDs, [z, x])

  // Detach makes a visible companion standalone; it stays when its owner leaves.
  var d = WorkspaceLayout()
  d.open(x)
  d.attach(t1, to: x)
  t.expect(d.detach(t1))
  t.expect(!d.detach(t1))
  t.eq(d.owner(of: t1), nil)
  d.focus(x)
  d.open(y)
  t.eq(d.threadIDs, [y, t1])
}

private func workspaceCompanionPersistenceTests(_ t: T) throws {
  let x = UUID(), y = UUID(), t1 = UUID(), t2 = UUID()
  var l = WorkspaceLayout()
  l.open(x)
  l.attach(t1, to: x)
  l.attach(t2, to: x)
  l.open(y)
  let data = try JSONEncoder().encode(l)
  let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
  t.expect(json["owners"] is [String: Any])
  t.expect(json["stash"] is [String: Any])
  t.eq(try JSONDecoder().decode(WorkspaceLayout.self, from: data), l)

  // Layouts without companions save exactly as before (no new keys), and old JSON loads.
  var plain = WorkspaceLayout()
  plain.open(y)
  let plainJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as! [String: Any]
  t.eq(Set(plainJSON.keys), ["root", "active"])
  var stripped = json
  stripped["owners"] = nil
  stripped["stash"] = nil
  let old = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: stripped))
  t.eq(old.threadIDs, [y])
  t.eq(old.owners, [:])
  t.eq(old.stash, [:])

  // Restore prunes unavailable stashed panes, and the whole entry with its owner.
  var r = l
  r.restore(available: [x, y, t1], fallback: nil)
  t.eq(r.companions(of: x), [t1])
  t.eq(r.owner(of: t2), nil)
  r = l
  r.restore(available: [y, t1, t2], fallback: nil)
  t.eq(r.stash, [:])
  t.eq(r.owners, [:])
  // A stashed pane that is also visible stays visible and leaves the stash.
  var dup = WorkspaceLayout()
  dup.open(y)
  dup.attach(t1, to: x)
  dup.attach(t2, to: x)
  dup.dock(t1, beside: y, edge: .trailing)
  var dupJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(dup)) as! [String: Any]
  dupJSON["stash"] = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(l)) as! [String: Any])["stash"]
  var repaired = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: dupJSON))
  repaired.restore(available: [x, y, t1, t2], fallback: nil)
  t.eq(repaired.threadIDs, [y, t1])
  t.eq(repaired.stashedIDs, [t2])
  // Hidden owner with an empty layout: the fallback opens and its group comes back.
  var empty = l
  empty.remove(y)
  t.eq(empty.root, nil)
  t.expect(!empty.isEmpty)
  empty.restore(available: [x, y, t1, t2], fallback: x)
  t.eq(empty.threadIDs, [x, t1, t2])

  // filtered keeps only accepted panes, stashed ones included.
  let f = l.filtered { $0 != t1 }
  t.eq(f.companions(of: x), [t2])
  t.eq(l.filtered { $0 != x }.stash, [:])
}

private func workspaceCompanionSpacesTests(_ t: T) {
  let p = UUID(), x = UUID(), y = UUID(), term = UUID(), page = UUID()
  var spaces = ProjectSpaces()
  spaces.open(x, in: p)
  t.expect(spaces.attach(term, to: x, in: p, focus: true))
  t.eq(spaces.current.threadIDs, [x, term])
  t.eq(spaces.owner(of: term), x)
  spaces.dock(page, in: p, beside: nil, edge: .trailing, owner: x)
  t.eq(spaces.owner(of: page), x)
  t.eq(spaces.current.active, term)
  // Closing the only owner keeps the layout so its companions can come back.
  spaces.remove(thread: x)
  t.eq(spaces.current.root, nil)
  t.eq(Set(spaces.layout(for: p).stashedIDs), [term, page])
  spaces.open(x, in: p)
  t.eq(Set(spaces.current.threadIDs), [x, term, page])
  // A browser for a hidden owner is stashed with it.
  let page2 = UUID()
  spaces.dock(page2, in: p, beside: nil, edge: .trailing, owner: y)
  t.expect(!spaces.current.threadIDs.contains(page2))
  t.eq(spaces.layout(for: p).companions(of: y), [page2])
  // Reachable panes include stashed companions (what the app's terminal reaper keeps).
  t.eq(spaces.allPaneIDs, [x, term, page, page2])
  t.eq(spaces.forget(y), [page2])
  t.eq(spaces.allPaneIDs, [x, term, page])
  spaces.remove(thread: x)
  t.eq(spaces.allPaneIDs, [term, page])
  t.eq(Set(spaces.forget(x)), [term, page])
  t.eq(spaces.layouts[p], nil)
}

/// A browser owned by a top-level chat but opened by its subagent docks beside the subagent's
/// pane (the anchor) while staying the chat's companion.
private func workspaceCompanionAnchorTests(_ t: T) {
  let top = UUID(), sub = UUID(), other = UUID(), page = UUID(), page2 = UUID()
  // Owner and anchor both on screen: beside the anchor, owned by the top-level chat.
  var l = WorkspaceLayout()
  l.open(top)
  l.place(sub, beside: top, edge: .trailing)
  l.focus(top)
  l.dock(page, beside: sub, edge: .trailing, owner: top)
  t.eq(l.threadIDs, [top, sub, page])
  t.eq(l.owner(of: page), top)
  t.eq(l.active, top)  // docking never takes focus
  // Closing the chat takes its browser with it (the subagent pane stays) and brings it back.
  l.remove(top)
  t.eq(l.threadIDs, [sub])
  t.eq(l.stashedIDs, [page])
  l.open(top, replacing: sub)
  t.eq(Set(l.threadIDs), [top, page])

  // Owner hidden, anchor on screen: shown beside the anchor, still the owner's.
  var h = WorkspaceLayout()
  h.open(sub)
  h.dock(page2, beside: sub, edge: .trailing, owner: top)
  t.eq(h.threadIDs, [sub, page2])
  t.eq(h.owner(of: page2), top)
  t.eq(h.stash, [:])
  // When it leaves the screen it rejoins the owner's arrangement, and comes back with it.
  h.focus(page2)
  h.open(other)
  t.eq(h.threadIDs, [sub, other])
  t.eq(h.companions(of: top), [page2])
  h.open(top, replacing: other)
  t.eq(Set(h.threadIDs), [sub, top, page2])
  t.eq(h.owner(of: page2), top)

  // Owner hidden and no anchor on screen: queued with the owner, nothing on screen changes.
  var q = WorkspaceLayout()
  q.open(other)
  q.dock(page, beside: sub, edge: .trailing, owner: top)
  t.eq(q.threadIDs, [other])
  t.eq(q.companions(of: top), [page])
}

/// A malformed `owners` or `stash` (hand-edited, or from a newer build) loses only what it
/// can't read: the layout itself, and the rest of the file, still load.
private func workspaceCompanionLenientDecodeTests(_ t: T) throws {
  let x = UUID(), y = UUID(), t1 = UUID(), t2 = UUID()
  var l = WorkspaceLayout()
  l.open(x)
  l.attach(t1, to: x)
  l.open(y)
  let data = try JSONEncoder().encode(l)
  var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
  func decode(_ object: [String: Any]) throws -> WorkspaceLayout {
    try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: object))
  }
  // Whole keys of the wrong type.
  json["owners"] = "garbage"
  json["stash"] = [1, 2, 3]
  let wholeBad = try decode(json)
  t.eq(wholeBad.threadIDs, [y])
  t.eq(wholeBad.owners, [:])
  t.eq(wholeBad.stash, [:])
  // One bad entry beside a good one keeps the good one.
  let good = try JSONSerialization.jsonObject(with: data) as! [String: Any]
  var owners = good["owners"] as! [String: Any]
  owners[t2.uuidString] = 42
  owners["not-a-uuid"] = x.uuidString
  var stash = good["stash"] as! [String: Any]
  stash[t2.uuidString] = ["bogus": true]
  json = good
  json["owners"] = owners
  json["stash"] = stash
  let entryBad = try decode(json)
  t.eq(entryBad.owners, [t1: x])
  t.eq(entryBad.companions(of: x), [t1])
  t.eq(entryBad.stash.count, 1)
}

/// Which pane counts as being looked at (`WorkspaceLayout.watchedPane`), for notifications.
private func watchedPaneTests(_ t: T) {
  let chat = UUID(), terminal = UUID(), other = UUID(), loose = UUID()
  var layout = WorkspaceLayout()
  t.eq(layout.watchedPane(), nil)
  layout.open(chat)
  t.eq(layout.watchedPane(), chat)
  // In the chat's own terminal, the chat beside it is still what is being watched.
  layout.attach(terminal, to: chat)
  t.eq(layout.active, terminal)
  t.eq(layout.watchedPane(), chat)
  // Another chat in a split is watched only while it is the active pane.
  layout.place(other, beside: chat, edge: .leading)
  t.eq(layout.watchedPane(), other)
  layout.focus(terminal)
  t.eq(layout.watchedPane(), chat)
  // A standalone terminal stands for itself: no chat is watched from it.
  layout.dock(loose, beside: other, edge: .bottom)
  layout.focus(loose)
  t.eq(layout.watchedPane(), loose)
  // Zoomed on the terminal, its chat is off screen.
  layout.focus(terminal)
  layout.toggleZoom(terminal)
  t.eq(layout.watchedPane(), nil)
  layout.toggleZoom(terminal)
  layout.toggleZoom(chat)
  t.eq(layout.watchedPane(), chat)
  layout.toggleZoom(chat)
  // Under the markdown panel the chat isn't in view, from itself or from its terminal.
  layout.focus(terminal)
  t.eq(layout.watchedPane(covered: [chat]), nil)
  t.eq(layout.watchedPane(covered: [terminal]), chat)
  layout.focus(chat)
  t.eq(layout.watchedPane(covered: [chat, terminal]), nil)
  t.eq(layout.watchedPane(covered: [other]), chat)
  // Detached, the terminal no longer speaks for the chat.
  layout.detach(terminal)
  layout.focus(terminal)
  t.eq(layout.watchedPane(), terminal)
}
