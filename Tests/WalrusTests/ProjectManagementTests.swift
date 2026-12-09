import Foundation
import WalrusCore

func sidebarPinTests(_ t: T) throws {
  var project = Project(name: "Repo", path: "/tmp/repo")
  func makeThread(_ title: String, _ time: TimeInterval) -> ThreadInfo {
    var thread = ThreadInfo(projectID: project.id, agent: "codex", title: title, cwd: project.path)
    thread.created = Date(timeIntervalSince1970: time)
    thread.updated = thread.created
    return thread
  }
  let a = makeThread("alpha", 1), b = makeThread("beta", 2), c = makeThread("gamma", 3), d = makeThread("delta", 4)
  var archived = makeThread("old", 5)
  archived.archived = true
  let foreign = ThreadInfo(projectID: UUID(), agent: "claude", cwd: "/tmp/other")
  let threads = [a, b, c, d, archived, foreign]
  func order() -> [UUID] { project.orderedThreads(threads).map(\.id) }
  func rows(_ filter: String = "") -> [UUID] {
    project.sidebarSections(ordered: project.orderedThreads(threads), matching: filter).flatMap { section in
      section.group == nil ? section.threads.map(\.id) : [section.id] + section.threads.map(\.id)
    }
  }

  t.eq(order(), [d.id, c.id, b.id, a.id])
  t.expect(project.setPinned(a, true))
  t.expect(!project.setPinned(a, true), "pinning twice changes nothing")
  t.expect(!project.setPinned(foreign, true), "another project's thread is not pinned here")
  t.expect(project.setPinned(c, true))
  t.eq(project.pinnedThreads, [a.id, c.id])
  t.eq(order(), [a.id, c.id, d.id, b.id])  // pinned block first, in pin order, whatever the recency
  t.eq(rows(), [a.id, c.id, d.id, b.id])
  t.eq(rows("gam"), [c.id])  // the filter still applies to pinned rows

  // Reordering inside the block, and dragging across its edge.
  t.expect(project.moveThread(c.id, relativeTo: a.id, after: false, threads: threads))
  t.eq(project.pinnedThreads, [c.id, a.id])
  t.eq(project.threadOrder, nil)  // a move inside the block leaves the list order alone
  t.expect(project.moveThread(b.id, relativeTo: a.id, after: true, threads: threads))
  t.eq(project.pinnedThreads, [c.id, a.id, b.id])  // dropping on a pinned row pins the thread there
  t.expect(project.moveThread(c.id, relativeTo: d.id, after: true, threads: threads))
  t.eq(project.pinnedThreads, [a.id, b.id])  // dropping below the block unpins
  t.eq(order(), [a.id, b.id, d.id, c.id])

  // Groups: a pinned member shows in the block, keeps its membership, and returns on unpin.
  guard let group = project.saveThreadGroup(id: nil, name: "Data", selected: [b.id, d.id], threads: threads)
  else { return t.fail("could not create group") }
  t.eq(project.group(containing: b.id)?.id, group)
  t.eq(rows(), [a.id, b.id, group, d.id, c.id])
  project.setThreadGroupCollapsed(group, true)
  t.eq(Array(rows().prefix(2)), [a.id, b.id])  // collapsing a group does not hide a pinned member
  t.eq(rows("data"), [b.id, group, d.id])  // a group-name match reveals its pinned member too
  t.expect(project.moveThreadGroup(group, relativeTo: a.id, after: true, threads: threads))
  t.eq(Array(rows().prefix(3)), [a.id, b.id, group])  // a group dropped on the block lands below it
  t.expect(project.setPinned(b, false))
  t.eq(rows(), [a.id, group, b.id, d.id, c.id])  // back inside its group, at its saved place

  // Archiving keeps the pin for a later restore. Deleting clears it.
  var afterArchive = threads
  afterArchive[0].archived = true
  t.expect(!project.orderedThreads(afterArchive).contains { $0.id == a.id })
  t.expect(project.isPinned(a.id))
  project.unpin([a.id])
  t.eq(project.pinnedThreads, nil)

  // Persistence, old indexes and damaged values.
  project.setPinned(d, true)
  let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
  t.eq(restored.pinnedThreads, [d.id])
  let legacy = Data(#"{"id":"00000000-0000-0000-0000-000000000000","name":"old","path":"/tmp"}"#.utf8)
  t.eq(try JSONDecoder().decode(Project.self, from: legacy).pinnedThreads, nil)
  let damaged = Data(
    #"{"id":"00000000-0000-0000-0000-000000000000","name":"old","path":"/tmp","pinnedThreads":"x","lastLaunch":[1]}"#.utf8)
  let tolerant = try JSONDecoder().decode(Project.self, from: damaged)
  t.eq(tolerant.pinnedThreads, nil)
  t.eq(tolerant.lastLaunch, nil)
  t.eq(tolerant.name, "old")
}

func projectManagementTests(_ t: T) throws {
  let project = Project(name: "Repo", path: "/tmp/repo")
  let other = Project(name: "Other", path: "/tmp/other")

  // Removal summary.
  let plain = ThreadInfo(projectID: project.id, agent: "claude", title: "Plain", cwd: project.path)
  let tree = ThreadInfo(
    projectID: project.id, agent: "codex", title: "Tree", cwd: "/tmp/repo.worktrees/a", branch: "a", isWorktree: true)
  var old = ThreadInfo(
    projectID: project.id, agent: "codex", title: "Old", cwd: "/tmp/repo.worktrees/b/sub", branch: "b",
    isWorktree: true, worktreePath: "/tmp/repo.worktrees/b")
  old.archived = true
  let child = ThreadInfo(
    projectID: project.id, agent: "agy", cwd: "/tmp/repo.worktrees/a", isWorktree: true, parentThreadID: tree.id)
  var planner = ThreadInfo(projectID: project.id, agent: "claude", cwd: "/tmp/ramble")
  planner.isRamblePlanner = true
  let foreign = ThreadInfo(projectID: other.id, agent: "claude", cwd: other.path)
  let all = [plain, tree, old, child, planner, foreign]
  let running: Set<UUID> = [tree.id, planner.id, foreign.id]
  let summary = ProjectRemovalSummary(project: project, threads: all, rambles: 1) { running.contains($0.id) }
  t.eq(summary.threads, 3)
  t.eq(summary.archived, 1)
  t.eq(summary.subagents, 1)
  t.eq(summary.running, 2)  // hidden helpers are stopped too; other projects are not counted
  t.eq(summary.worktrees, 2)  // a worktree shared with a subagent counts once
  t.eq(
    summary.message,
    "This removes the project from Walrus with 3 threads (1 archived) and 1 subagent session, their transcripts and "
      + "terminal sessions. 1 ramble is removed too. 2 running agents are stopped. "
      + "The project folder and 2 worktrees stay on disk, with their branches and files.")
  let single = ProjectRemovalSummary(project: project, threads: [plain]) { _ in false }
  t.eq(
    single.message,
    "This removes the project from Walrus with 1 thread, its transcript and terminal sessions. "
      + "The project folder stays on disk.")
  t.eq(
    ProjectRemovalSummary(project: other, threads: [plain]) { _ in true }.message,
    "This removes the project from Walrus. It has no threads. The project folder stays on disk.")
  t.expect(
    ThreadDeletion(removingProject: project.id, from: all).worktrees().isEmpty,
    "the summary's promise: removing a project deletes no worktree")

  // Rename and reorder.
  t.eq(Project.cleanName("  New\nname  "), "New name")
  t.eq(Project.cleanName(" \n "), nil)
  let third = Project(name: "Third", path: "/tmp/third")
  let list = [project, other, third]
  t.eq(Project.moving(third.id, by: -1, in: list)?.map(\.id), [project.id, third.id, other.id])
  t.eq(Project.moving(project.id, by: 5, in: list)?.map(\.id), [other.id, third.id, project.id])
  t.eq(Project.moving(project.id, by: -1, in: list)?.map(\.id), nil)
  t.eq(Project.moving(UUID(), by: 1, in: list)?.map(\.id), nil)

  // Remembered New Thread choices.
  var remembering = project
  remembering.rememberLaunch(ThreadLaunchOptions(model: "opus", mode: "plan", effort: "high"), for: "claude")
  remembering.rememberLaunch(ThreadLaunchOptions(effort: "low"), for: "codex")
  let reloaded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(remembering))
  t.eq(reloaded.lastLaunch?["claude"], ThreadLaunchOptions(model: "opus", mode: "plan", effort: "high"))
  t.eq(reloaded.lastLaunch?["codex"]?.effort, "low")
  let offer = AgentOffer(id: "claude", name: "Claude", models: [SessionChoice(id: "sonnet", name: "Sonnet")])
  t.eq(reloaded.lastLaunch?["claude"]?.normalized(for: offer), ThreadLaunchOptions())  // stale picks fall back to Default
  remembering.rememberLaunch(ThreadLaunchOptions(), for: "claude")
  t.eq(remembering.lastLaunch?.keys.sorted(), ["codex"])  // choosing all defaults forgets the entry
  remembering.rememberLaunch(ThreadLaunchOptions(), for: "codex")
  t.eq(remembering.lastLaunch, nil)

  // Branch from the first message.
  t.eq(NewThreadBranch.derived(from: "Fix the Login flow!\nmore detail", existing: []), "fix-the-login-flow")
  t.eq(NewThreadBranch.derived(from: "Fix login", existing: ["main", "fix-login", "fix-login-2"]), "fix-login-3")
  t.eq(NewThreadBranch.derived(from: "  \n ", existing: []), nil)
  t.eq(NewThreadBranch.derived(from: "???", existing: []), nil)
  t.expect((NewThreadBranch.derived(from: String(repeating: "word ", count: 40), existing: []) ?? "").count <= 40)

  // Archived threads: filter and bulk delete.
  var oldPlain = plain
  oldPlain.archived = true
  var oldForeign = foreign
  oldForeign.title = "Tune cache"
  oldForeign.archived = true
  let archived = [old, oldPlain, oldForeign]
  let projects = [project, other]
  t.eq(ArchivedThreads.matching(archived, filter: " ", projects: projects).count, 3)
  t.eq(ArchivedThreads.matching(archived, filter: "cache", projects: projects).map(\.id), [oldForeign.id])
  t.eq(ArchivedThreads.matching(archived, filter: "repo", projects: projects).map(\.id), [old.id, oldPlain.id])
  t.eq(ArchivedThreads.matching(archived, filter: "codex", projects: projects).map(\.id), [old.id])
  t.eq(ArchivedThreads.matching(archived, filter: "zzz", projects: projects).count, 0)

  var oldTree = tree
  oldTree.archived = true
  var sharing = ThreadInfo(
    projectID: project.id, agent: "claude", title: "Shares", cwd: "/tmp/repo.worktrees/a", branch: "a", isWorktree: true)
  sharing.archived = true
  let index = [oldPlain, oldTree, sharing, old, child, foreign]
  let bulk = ThreadDeletion(
    deletingThreads: [oldPlain.id, oldTree.id, sharing.id, old.id], from: index, projects: projects)
  t.eq(Set(bulk.threads.map(\.id)), [oldPlain.id, oldTree.id, sharing.id, old.id, child.id])  // subagents go with their parent
  t.eq(bulk.worktrees().map(\.effectiveWorktreePath).sorted(), ["/tmp/repo.worktrees/a", "/tmp/repo.worktrees/b"])
  t.eq(
    bulk.bulkMessage(count: 4),
    "This removes 4 archived threads, their transcripts, terminal sessions and 2 worktrees. The threads’ branches are "
      + "kept. Staged changes, working edits and untracked files are saved to a walrus-wt-delete branch. "
      + "Ignored untracked files are deleted with a removed worktree.")
  // A worktree still used by a thread that stays is protected, exactly as for a single delete.
  let partial = ThreadDeletion(deletingThreads: [oldTree.id], from: [oldTree, sharing], projects: projects)
  t.expect(partial.worktrees().isEmpty)
  t.eq(
    ThreadDeletion(deletingThreads: [oldPlain.id], from: index, projects: projects).bulkMessage(count: 1),
    "This removes 1 archived thread, its transcript and terminal sessions.")
}
