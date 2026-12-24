import Foundation
import WalrusCore

func threadLifecycleTests(_ t: T) throws {
  let project = Project(name: "repo", path: "/repo")
  let other = Project(name: "other", path: "/other")
  func thread(_ parent: ThreadInfo? = nil, cwd: String = "/repo", worktree: Bool = false) -> ThreadInfo {
    ThreadInfo(projectID: project.id, agent: "codex", cwd: cwd, isWorktree: worktree, parentThreadID: parent?.id)
  }

  let root = thread(cwd: "/trees/user", worktree: true)
  var hidden = thread(root, cwd: root.cwd)
  hidden.archived = true
  let child = thread(hidden, cwd: "/trees/subagent", worktree: true)
  let grandchild = thread(child, cwd: child.cwd)
  let leaf = thread(grandchild, cwd: child.cwd)
  let sibling = thread(root, cwd: root.cwd)
  let unrelated = thread()
  let orphan = thread(thread())
  let foreign = ThreadInfo(projectID: other.id, agent: "claude", cwd: other.path)
  let all = [leaf, root, unrelated, hidden, sibling, foreign, grandchild, orphan, child]
  let family = [root, hidden, child, grandchild, leaf, sibling]
  let projects = [project, other]

  // Remove Worktree: the thread's own checkout, with everyone working in it. A thread on the
  // project's checkout has nothing to remove.
  let release = WorktreeRelease(thread: root, in: all, projects: projects)
  t.eq(release?.root, "/trees/user")
  t.eq(release?.owner, root)
  t.eq(release.map { Set($0.users) }, Set([root, hidden, sibling]))
  t.expect(WorktreeRelease(thread: unrelated, in: all, projects: projects) == nil)
  t.expect(WorktreeRelease(thread: sibling, in: all, projects: projects) == nil)
  // A project opened on a folder inside the worktree would be left pointing at nothing.
  let inside = Project(name: "inside", path: "/trees/user/packages/app")
  t.expect(WorktreeRelease(thread: root, in: all, projects: projects + [inside]) == nil)
  // Archiving frees each worktree in the subtree, once each.
  t.eq(WorktreeRelease.onArchive(of: root.id, in: all, projects: projects).map(\.root), ["/trees/user", "/trees/subagent"])
  t.eq(WorktreeRelease.onArchive(of: child.id, in: all, projects: projects).map(\.root), ["/trees/subagent"])
  // A handoff shares the checkout: it stays while the other thread is in the list, and goes
  // once that one is archived too.
  var sharer = thread(cwd: root.cwd, worktree: true)
  t.eq(WorktreeRelease.onArchive(of: root.id, in: all + [sharer], projects: projects).map(\.root), ["/trees/subagent"])
  sharer.archived = true
  t.eq(WorktreeRelease.onArchive(of: root.id, in: all + [sharer], projects: projects).map(\.root), ["/trees/user", "/trees/subagent"])

  // Archiving stops these sessions even across an archived intermediate and past the current depth setting.
  let stopped = ThreadInfo.subtree(rootedAt: root.id, in: all)
  t.eq(stopped.first, root)
  t.eq(Set(stopped), Set(family))
  t.eq(stopped.count, family.count)

  let deletion = ThreadDeletion(deletingThread: root.id, from: all, projects: projects)
  t.eq(deletion.threads, stopped)
  t.eq(Set(deletion.worktrees()), [root, child])
  let subagent = ThreadDeletion(deletingThread: hidden.id, from: all, projects: projects)
  t.eq(Set(subagent.threads), [hidden, child, grandchild, leaf])
  t.eq(subagent.worktrees(), [child])
  let stale = ThreadDeletion(deletingThread: UUID(), from: all, projects: projects)
  t.expect(stale.threads.isEmpty && stale.worktrees().isEmpty)

  // Project removal processes each record once even when parents and children are interleaved.
  let removal = ThreadDeletion(removingProject: project.id, from: all)
  t.eq(removal.threads, all.filter { $0.projectID == project.id })
  t.expect(removal.worktrees().isEmpty, "forgetting the project must preserve both kinds of worktree")

  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  let checkout = temp.appendingPathComponent("checkout")
  let alias = temp.appendingPathComponent("alias")
  try FileManager.default.createDirectory(at: checkout.appendingPathComponent("src"), withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
  let owner = thread(cwd: checkout.path, worktree: true)
  let secondOwner = thread(owner, cwd: alias.path, worktree: true)
  var survivor = foreign
  survivor.cwd = alias.path
  survivor.archived = true
  func candidates(_ root: ThreadInfo, _ threads: [ThreadInfo], _ projects: [Project] = []) -> [ThreadInfo] {
    ThreadDeletion(deletingThread: root.id, from: threads, projects: projects).worktrees()
  }

  // An archived thread in another project protects either kind of owner, even through a symlink.
  t.eq(candidates(owner, [owner, survivor]), [])
  t.eq(candidates(secondOwner, [secondOwner, survivor]), [])
  survivor.cwd = alias.appendingPathComponent("src").path
  t.eq(candidates(secondOwner, [secondOwner, survivor]), [])
  t.eq(candidates(owner, [owner], [Project(name: "Checkout", path: alias.path)]), [])
  // If all users go together there is one cleanup, with the user thread's branch retention policy.
  t.eq(candidates(owner, [secondOwner, owner]), [owner])
  t.eq(candidates(unrelated, [unrelated]), [])
  survivor.cwd = checkout.path + "-other"
  t.eq(candidates(secondOwner, [secondOwner, survivor]), [secondOwner])
  let pending = ThreadDeletion(deletingThread: owner.id, from: [owner], projects: [])
  t.eq(pending.worktrees(protecting: [alias.path]), [])
  // An inherited cwd may have disappeared since the handoff. Resolve its existing ancestor.
  survivor.cwd = alias.appendingPathComponent("removed/subdir").path
  t.eq(candidates(owner, [owner, survivor]), [])
  t.eq(pending.worktrees(protecting: [survivor.cwd]), [])
  // The directory alias itself may have vanished. The recorded checkout still has a co-owner.
  survivor.cwd = temp.appendingPathComponent("former-alias/package").path
  survivor.isWorktree = true
  survivor.worktreePath = checkout.path
  t.eq(candidates(owner, [owner, survivor]), [])
  t.eq(pending.worktrees(protecting: survivor.protectedCheckoutDirectories), [])

  try worktreeReleaseEdgeTests(t)
  try bulkDeletionMessageTests(t)
  try missingFolderMessageTests(t)
}

/// Who `WorktreeRelease` counts as working in a checkout, and what archiving frees.
private func worktreeReleaseEdgeTests(_ t: T) throws {
  let project = Project(name: "repo", path: "/repo")
  let other = Project(name: "other", path: "/other")
  let projects = [project, other]
  func thread(_ parent: ThreadInfo? = nil, cwd: String, worktree: Bool = false, path: String? = nil,
    in projectID: UUID? = nil) -> ThreadInfo {
    ThreadInfo(projectID: projectID ?? project.id, agent: "codex", cwd: cwd, isWorktree: worktree,
      worktreePath: path, parentThreadID: parent?.id)
  }
  let owner = thread(cwd: "/trees/user", worktree: true)

  // A folder whose name only starts with the checkout's is not inside it.
  let prefixed = thread(cwd: "/trees/user-other", worktree: true)
  let prefixedChild = thread(cwd: "/trees/user-other/src")
  t.eq(WorktreeRelease(thread: owner, in: [owner, prefixed, prefixedChild], projects: projects)?.users, [owner])
  t.expect(!WorktreeRelease.uses(prefixed, root: "/trees/user"))
  // A project beside the checkout doesn't block it.
  t.eq(WorktreeRelease(thread: owner, in: [owner], projects: projects + [Project(name: "p", path: "/trees/user-other")])?.root,
    "/trees/user")

  // A nested worktree inside the checkout still lives in it even when its cwd moved away.
  let nested = thread(cwd: "/elsewhere/now", worktree: true, path: "/trees/user/.nested/wt")
  t.expect(WorktreeRelease.uses(nested, root: "/trees/user"), "a nested worktree with a moved cwd is a user")
  t.eq(WorktreeRelease(thread: owner, in: [owner, nested], projects: projects).map { Set($0.users) }, Set([owner, nested]))
  // So is a sharer whose recorded worktree is the checkout but whose cwd is elsewhere.
  let moved = thread(cwd: "/elsewhere/moved", worktree: true, path: "/trees/user")
  t.expect(WorktreeRelease.uses(moved, root: "/trees/user"))
  // Not the other way round: the nested worktree's own removal leaves its parent checkout alone.
  t.eq(WorktreeRelease(thread: nested, in: [owner, nested], projects: projects)?.users, [nested])

  // Hidden helpers (Ramble planner, Status) never get a worktree removal of their own.
  var helper = thread(cwd: "/trees/helper", worktree: true)
  helper.isStatusAgent = true
  t.expect(WorktreeRelease(thread: helper, in: [helper], projects: projects) == nil)
  helper.isStatusAgent = nil
  helper.isRamblePlanner = true
  t.expect(WorktreeRelease(thread: helper, in: [helper], projects: projects) == nil)

  // Real symlinks: a thread that reaches the checkout by another path holds it, with and
  // without the caller's own resolver, which menu wording uses to remember the answers.
  try withDirectory("release-links") { dir in
    let real = dir.appendingPathComponent("wt"), link = dir.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let holder = thread(cwd: real.path, worktree: true), viaLink = thread(cwd: link.path)
    let all = [holder, viaLink]
    var reads: [String: Int] = [:], known: [String: String] = [:]
    func remembering(_ path: String) -> String {
      if let hit = known[path] { return hit }
      reads[path, default: 0] += 1
      known[path] = Git.canonicalPath(path)
      return known[path]!
    }
    for _ in 0..<3 {
      t.eq(WorktreeRelease(thread: holder, in: all, projects: projects, resolve: remembering)?.users, all)
      t.expect(WorktreeRelease.onArchive(of: holder.id, in: all, projects: projects, resolve: remembering).isEmpty)
    }
    t.eq(WorktreeRelease(thread: holder, in: all, projects: projects)?.users, all)
    t.expect(WorktreeRelease.onArchive(of: holder.id, in: all, projects: projects).isEmpty)
    t.expect(!reads.isEmpty && reads.values.allSatisfy { $0 == 1 }, "each folder is resolved once")
    // A project opened through the link is inside the checkout too.
    let opened = Project(name: "linked", path: link.path)
    t.expect(WorktreeRelease(thread: holder, in: all, projects: projects + [opened]) == nil)
  }

  // A thread in another project working in the checkout still uses it.
  let foreign = thread(cwd: "/trees/user/lib", in: other.id)
  t.eq(WorktreeRelease(thread: owner, in: [owner, foreign], projects: projects).map { Set($0.users) }, Set([owner, foreign]))
  // …and keeps it on archive.
  t.eq(WorktreeRelease.onArchive(of: owner.id, in: [owner, foreign], projects: projects), [])

  // An archived sharer doesn't hold the checkout, but its live child working inside does.
  var sharer = thread(cwd: "/trees/user", worktree: true)
  sharer.archived = true
  let sharerChild = thread(sharer, cwd: "/trees/user/pkg")
  t.eq(WorktreeRelease.onArchive(of: owner.id, in: [owner, sharer], projects: projects).map(\.root), ["/trees/user"])
  t.eq(WorktreeRelease.onArchive(of: owner.id, in: [owner, sharer, sharerChild], projects: projects), [])
  // Archiving the sharer itself takes its child along, and then nothing else holds it.
  var ownerArchived = owner
  ownerArchived.archived = true
  t.eq(WorktreeRelease.onArchive(of: sharer.id, in: [ownerArchived, sharer, sharerChild], projects: projects).map(\.root),
    ["/trees/user"])

  // Two threads of one subtree on the same checkout free it once.
  let handoffChild = thread(owner, cwd: "/trees/user", worktree: true)
  let ownChild = thread(owner, cwd: "/trees/child", worktree: true)
  let released = WorktreeRelease.onArchive(of: owner.id, in: [owner, handoffChild, ownChild], projects: projects)
  t.eq(released.map(\.root).sorted(), ["/trees/child", "/trees/user"])
  // The subtree's root owns the shared checkout.
  t.eq(released.first { $0.root == "/trees/user" }?.owner, owner)

  // Symlinks: an alias of the checkout is the checkout.
  let fm = FileManager.default
  let temp = fm.temporaryDirectory.appendingPathComponent("release-\(UUID().uuidString)")
  defer { try? fm.removeItem(at: temp) }
  let checkout = temp.appendingPathComponent("checkout")
  let alias = temp.appendingPathComponent("alias")
  try fm.createDirectory(at: checkout.appendingPathComponent("src"), withIntermediateDirectories: true)
  try fm.createSymbolicLink(at: alias, withDestinationURL: checkout)
  let real = thread(cwd: checkout.path, worktree: true)
  let viaAlias = thread(cwd: alias.appendingPathComponent("src").path)
  let aliasWorktree = thread(cwd: "/elsewhere", worktree: true, path: alias.path)
  let sibling = thread(cwd: checkout.path + "-other")
  let symRelease = WorktreeRelease(thread: real, in: [real, viaAlias, aliasWorktree, sibling], projects: projects)
  t.eq(symRelease.map { Set($0.users) }, Set([real, viaAlias, aliasWorktree]))
  t.expect(WorktreeRelease(thread: real, in: [real], projects: [Project(name: "a", path: alias.appendingPathComponent("src").path)]) == nil,
    "a project opened through an alias inside the checkout blocks it")
  // Removing through the alias finds the same users.
  let aliasOwner = thread(cwd: alias.path, worktree: true)
  t.eq(WorktreeRelease(thread: aliasOwner, in: [aliasOwner, real, viaAlias], projects: projects).map { Set($0.users) },
    Set([aliasOwner, real, viaAlias]))
  // The alias owner, still in the list, keeps it.
  t.eq(WorktreeRelease.onArchive(of: real.id, in: [real, aliasOwner], projects: projects), [])
}

/// Delete All Archived counts only worktrees still on disk, with the right wording.
private func bulkDeletionMessageTests(_ t: T) throws {
  let project = Project(name: "repo", path: "/repo")
  let user = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/trees/a", isWorktree: true)
  let second = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/trees/b", isWorktree: true)
  let sub = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/trees/sub", isWorktree: true,
    parentThreadID: UUID(), subagentDepth: 1)
  let plain = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/repo")
  let all = [user, second, sub, plain]
  let deletion = ThreadDeletion(deletingThreads: all.map(\.id), from: all, projects: [project])
  // Deleting still visits every worktree, removed or not (it drops their recreate notes).
  t.eq(Set(deletion.worktrees()), Set([user, second, sub]))

  let full = deletion.bulkMessage(count: 4)
  t.expect(full.contains("3 worktrees"), full)
  t.expect(full.contains("The threads’ branches are kept"), full)
  t.expect(full.contains("1 subagent worktree is removed too"), full)
  t.eq(deletion.bulkMessage(count: 4, missingWorktrees: []), full)

  let oneGone = deletion.bulkMessage(count: 4, missingWorktrees: [second.id])
  t.expect(oneGone.contains("2 worktrees") && oneGone.contains("The thread’s branch is kept"), oneGone)
  let subGone = deletion.bulkMessage(count: 4, missingWorktrees: [sub.id])
  t.expect(subGone.contains("2 worktrees") && !subGone.contains("subagent worktree"), subGone)
  let userGone = deletion.bulkMessage(count: 4, missingWorktrees: [user.id, second.id])
  t.expect(userGone.contains("and 1 worktree. "), userGone)
  t.expect(!userGone.contains("branch is kept") && userGone.contains("1 subagent worktree is removed too"), userGone)
  let allGone = deletion.bulkMessage(count: 4, missingWorktrees: [user.id, second.id, sub.id])
  t.eq(allGone, "This removes 4 archived threads, their transcripts and terminal sessions. Subagent branches are deleted too, unless they have unmerged work.")
  // An id that isn't one of the targets changes nothing.
  t.eq(deletion.bulkMessage(count: 4, missingWorktrees: [plain.id, UUID()]), full)

  let single = ThreadDeletion(deletingThreads: [sub.id], from: all, projects: [project])
  let subOnly = single.bulkMessage(count: 1)
  t.expect(subOnly.hasPrefix("This removes 1 archived thread, its transcript, terminal sessions and 1 worktree. "), subOnly)
  t.expect(subOnly.contains("1 subagent worktree is removed too: uncommitted work is saved to a walrus-wt-delete branch"), subOnly)
  t.expect(subOnly.hasSuffix("Ignored untracked files are deleted with a removed worktree."), subOnly)
  t.eq(single.bulkMessage(count: 1, missingWorktrees: [sub.id]), "This removes 1 archived thread, its transcript and terminal sessions. Subagent branches are deleted too, unless they have unmerged work.")
}

/// Why an agent can't start, when its folder is gone.
private func missingFolderMessageTests(_ t: T) throws {
  let fm = FileManager.default
  let temp = fm.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
  defer { try? fm.removeItem(at: temp) }
  let checkout = temp.appendingPathComponent("checkout")
  try fm.createDirectory(at: checkout.appendingPathComponent("src"), withIntermediateDirectories: true)
  let projectID = UUID()

  // Present folders: nothing to say.
  t.eq(ThreadInfo(projectID: projectID, agent: "codex", cwd: temp.path).missingFolderMessage, nil)
  var wt = ThreadInfo(projectID: projectID, agent: "codex", cwd: checkout.path, branch: "feat", isWorktree: true)
  t.eq(wt.missingFolderMessage, nil)

  // A plain folder that is gone.
  let gone = temp.appendingPathComponent("gone").path
  t.eq(ThreadInfo(projectID: projectID, agent: "codex", cwd: gone).missingFolderMessage, "The folder \(gone) no longer exists.")
  // Not a worktree, even inside a missing checkout: the folder wording, never "recreate".
  let inherited = ThreadInfo(projectID: projectID, agent: "codex", cwd: temp.appendingPathComponent("removed/src").path,
    parentThreadID: UUID(), subagentDepth: 1)
  t.expect(inherited.missingFolderMessage?.hasPrefix("The folder ") == true)

  // A worktree whose subdirectory is gone but the checkout stays: recreating wouldn't help.
  wt.cwd = checkout.appendingPathComponent("deleted-subdir").path
  wt.worktreePath = checkout.path
  t.eq(wt.missingFolderMessage, "The folder \(wt.cwd) no longer exists.")
  // A cwd that is there while the recorded worktree is gone still starts.
  wt.cwd = checkout.appendingPathComponent("src").path
  wt.worktreePath = temp.appendingPathComponent("not-there").path
  t.eq(wt.missingFolderMessage, nil)

  // The whole checkout is gone: recreate it, naming the kept branch when there is one.
  try fm.removeItem(at: checkout)
  wt.worktreePath = checkout.path
  t.eq(wt.missingFolderMessage, "This thread's worktree is not on disk. Recreate it to continue (branch “feat” is kept).")
  wt.cwd = checkout.path
  wt.worktreePath = nil
  wt.branch = nil
  t.eq(wt.missingFolderMessage, "This thread's worktree is not on disk. Recreate it to continue.")
  // A file where the folder was still counts as present (the agent's start will say why).
  try "x".write(to: checkout, atomically: true, encoding: .utf8)
  t.eq(wt.missingFolderMessage, nil)
}
