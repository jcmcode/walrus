import Foundation
import WalrusCore

func threadGroupTests(_ t: T) throws {
  let legacy = Data(#"{"id":"00000000-0000-0000-0000-000000000000","name":"Repo","path":"/tmp/repo"}"#.utf8)
  var project = try JSONDecoder().decode(Project.self, from: legacy)
  let otherProject = Project(name: "Other", path: "/tmp/other")
  let root = ThreadInfo(projectID: project.id, agent: "claude", title: "Trace failures", cwd: project.path)
  let tree = ThreadInfo(projectID: project.id, agent: "codex", title: "Repair migration",
    cwd: "/tmp/migration", branch: "repair/backfill", isWorktree: true)
  let misc = ThreadInfo(projectID: project.id, agent: "agy", title: "Sidebar", cwd: project.path)
  let foreign = ThreadInfo(projectID: otherProject.id, agent: "agy", cwd: root.cwd)
  let child = ThreadInfo(projectID: project.id, agent: "agy", cwd: root.cwd, parentThreadID: root.id)
  var hidden = ThreadInfo(projectID: project.id, agent: "agy", cwd: root.cwd)
  hidden.isRamblePlanner = true
  var threads = [root, tree, misc, foreign, child, hidden]
  func sections(_ filter: String = "") -> [SidebarThreadSection] {
    project.sidebarSections(ordered: project.orderedThreads(threads), matching: filter)
  }

  t.eq(project.threadGroups, nil)
  t.eq(Set(sections().map(\.id)), [root.id, tree.id, misc.id])
  t.expect(sections().allSatisfy { $0.group == nil })
  t.expect(project.moveThread(root.id, relativeTo: tree.id, after: false, threads: threads))
  let initialOrder = project.threadOrder
  let dataID = project.saveThreadGroup(id: nil, name: "  Data issues  ",
    selected: Set(threads.map(\.id)).subtracting([misc.id]), threads: threads)
  guard let dataID else { return t.fail("could not create group") }
  t.eq(project.threadGroups?.first?.name, "Data issues")
  t.eq(project.group(containing: root.id)?.threadIDs, [root.id, tree.id])
  t.eq(project.threadOrder, initialOrder)
  t.eq(sections().map(\.id), [dataID, misc.id])
  t.eq(sections(" dAtA ").first?.threads.map(\.id), [root.id, tree.id])
  t.eq(sections("backfill").first?.threads.map(\.id), [tree.id])
  t.eq(sections("trace").first?.id, dataID)
  t.eq(sections("AGY").first?.threads.map(\.id), [misc.id])
  t.eq(sections("repo").count, 2)
  t.expect(sections("no match").isEmpty)
  t.expect(!project.moveThread(foreign, toGroup: dataID))
  t.expect(!project.moveThread(child, toGroup: dataID))
  t.expect(!project.moveThread(hidden.id, relativeTo: root.id, after: true, threads: threads))
  t.expect(!project.moveThread(misc, toGroup: UUID()))
  t.eq(project.saveThreadGroup(id: nil, name: "DATA ISSUES", selected: [], threads: threads), nil)
  t.eq(project.saveThreadGroup(id: nil, name: " \n", selected: [], threads: threads), nil)
  t.eq(project.saveThreadGroup(id: UUID(), name: "Missing", selected: [], threads: threads), nil)

  guard let second = project.saveThreadGroup(id: nil, name: "Follow-up", selected: [], threads: threads)
  else { return t.fail("could not create empty group") }
  t.eq(sections("follow-up").first?.threads.count, 0)
  let secondColor = project.threadGroups?.last?.colorKey
  t.expect(secondColor != project.threadGroups?.first?.colorKey)
  t.expect(project.moveThread(tree, toGroup: second))
  t.eq(project.group(containing: root.id)?.threadIDs, [root.id])
  t.eq(project.group(containing: tree.id)?.id, second)
  t.expect(project.moveThread(misc.id, relativeTo: tree.id, after: true, threads: threads))
  t.eq(sections().first { $0.id == second }?.threads.map(\.id), [tree.id, misc.id])

  threads[1].archived = true
  t.expect(!project.moveThread(threads[1], toGroup: dataID))
  t.eq(sections().first { $0.id == second }?.threads.map(\.id), [misc.id])
  t.eq(project.saveThreadGroup(id: second, name: "Retest", selected: [root.id], threads: threads), second)
  t.eq(project.group(containing: misc.id), nil)
  t.eq(project.group(containing: tree.id)?.threadIDs, [tree.id, root.id])
  project.setThreadGroupCollapsed(second, true)

  let saved = try JSONEncoder().encode(project)
  project = try JSONDecoder().decode(Project.self, from: saved)
  t.eq(project.group(containing: tree.id)?.name, "Retest")
  t.eq(project.group(containing: tree.id)?.collapsed, true)
  t.eq(project.group(containing: tree.id)?.colorKey, secondColor)
  threads[1].archived = false
  t.eq(Set(sections("Retest").flatMap(\.threads).map(\.id)), [tree.id, root.id])
  t.expect(project.moveThread(tree.id, relativeTo: misc.id, after: false, threads: threads))
  t.eq(project.group(containing: tree.id), nil)
  t.expect(project.moveThread(tree, toGroup: second))
  t.expect(project.moveThread(tree, toGroup: nil))
  t.eq(project.group(containing: tree.id), nil)

  // The Add Threads picker can combine loose and already-grouped threads in one save.
  var manual = project
  var archived = root
  archived.archived = true
  let recent = ThreadInfo(projectID: project.id, agent: "agy", cwd: project.path)
  let current = [archived, tree, misc, foreign, child, hidden, recent]
  t.expect(manual.moveThread(tree, toGroup: dataID))
  t.expect(manual.moveThread(recent, toGroup: second))
  manual.addThreads([tree.id, misc.id, foreign.id, child.id, hidden.id], toGroup: second, threads: current)
  t.eq(manual.group(containing: misc.id)?.threadIDs, [root.id, recent.id, tree.id, misc.id])
  t.eq(manual.threadGroups?.first(where: { $0.id == dataID })?.threadIDs, [])
  t.eq(manual.group(containing: tree.id)?.collapsed, true)
  t.eq(manual.threadOrder, project.threadOrder)
  let savedMembership = manual
  manual.addThreads([tree.id], toGroup: second, threads: current)
  manual.addThreads([misc.id], toGroup: UUID(), threads: current)
  manual.addThreads([archived.id], toGroup: dataID, threads: current)
  t.eq(manual, savedMembership)
  t.eq(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(manual)), savedMembership)

  project.removeFromThreadGroups([root.id])
  t.eq(project.threadGroups?.last?.threadIDs, [])
  t.expect(project.moveThread(misc, toGroup: dataID))
  project.removeThreadGroup(dataID)
  t.eq(project.threadGroups?.first?.colorKey, secondColor)
  project.removeThreadGroup(second)
  t.eq(project.threadGroups, nil)
  t.eq(Set(sections().flatMap(\.threads).map(\.id)), [root.id, tree.id, misc.id])
  t.eq(threads[1], tree)

  let oldGroup = Data(#"{"id":"00000000-0000-0000-0000-000000000001","name":"Old","threadIDs":[],"collapsed":true}"#.utf8)
  t.eq(try JSONDecoder().decode(ThreadGroup.self, from: oldGroup).colorKey, "green")
}

func sidebarGroupDragTests(_ t: T) throws {
  var project = Project(name: "Desk", path: "/repo")
  func thread(_ title: String) -> ThreadInfo {
    ThreadInfo(projectID: project.id, agent: "codex", title: title, cwd: "/worktrees/" + title)
  }
  let a = thread("first"), b = thread("second"), c = thread("third"), d = thread("fourth")
  var archived = thread("archived")
  archived.archived = true
  let foreign = ThreadInfo(projectID: UUID(), agent: "agy", cwd: project.path)
  let threads = [a, b, c, d, archived, foreign]
  project.threadOrder = [a.id, b.id, c.id, d.id]
  func visible(_ query: String = "") -> [UUID] {
    project.sidebarSections(ordered: project.orderedThreads(threads), matching: query).map(\.id)
  }

  t.eq(project.newGroupMembers(dragging: c.id, onto: nil, threads: threads), [c.id])
  t.eq(project.newGroupMembers(dragging: c.id, onto: a.id, threads: threads), [c.id, a.id])
  for invalid in [c, archived, foreign] {
    t.eq(project.newGroupMembers(dragging: c.id, onto: invalid.id, threads: threads), nil)
  }
  t.eq(project.newGroupMembers(dragging: archived.id, onto: a.id, threads: threads), nil)
  t.eq(project.newGroupMembers(dragging: foreign.id, onto: nil, threads: threads), nil)
  t.expect(project.threadGroups == nil, "cancelling the naming sheet needs no rollback")

  guard let pair = project.saveThreadGroup(id: nil, name: "Pair", selected: [b.id, c.id],
    threads: threads, at: b.id) else { return t.fail("could not group the pair") }
  t.eq(visible(), [a.id, pair, d.id])
  t.eq(project.newGroupMembers(dragging: a.id, onto: b.id, threads: threads), nil)
  project.setThreadGroupCollapsed(pair, true)
  guard let empty = project.saveThreadGroup(id: nil, name: "Triage", selected: [], threads: threads)
  else { return t.fail("could not add a second bubble") }
  t.eq(visible(), [empty, a.id, pair, d.id])
  t.expect(project.moveThreadGroup(empty, relativeTo: pair, after: true, threads: threads))
  t.eq(visible(), [a.id, pair, empty, d.id])
  t.expect(project.moveThreadGroup(pair, relativeTo: d.id, after: true, threads: threads))
  t.eq(visible(), [a.id, empty, d.id, pair])
  t.eq(visible("third"), [pair])
  t.expect(project.moveThreadGroup(pair, relativeTo: a.id, after: false, threads: threads))
  t.eq(visible(), [pair, a.id, empty, d.id])
  t.expect(!project.moveThreadGroup(pair, relativeTo: pair, after: false, threads: threads))
  t.expect(!project.moveThreadGroup(pair, relativeTo: foreign.id, after: false, threads: threads))
  t.expect(!project.moveThreadGroup(UUID(), relativeTo: pair, after: true, threads: threads))
  t.expect(project.moveThread(d.id, relativeTo: a.id, after: false, threads: threads))
  t.eq(visible(), [pair, d.id, a.id, empty])
  project = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
  t.eq(visible(), [pair, d.id, a.id, empty])
  t.eq(project.group(containing: c.id)?.collapsed, true)
  t.eq(project.group(containing: c.id)?.threadIDs, [b.id, c.id])
  project.removeThreadGroup(pair)
  t.expect(project.threadOrder?.contains(pair) == false)
  t.eq(Set(visible()), [a.id, b.id, c.id, d.id, empty])
}
