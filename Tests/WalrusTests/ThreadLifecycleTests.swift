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
}
