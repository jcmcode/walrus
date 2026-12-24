import Foundation
import WalrusCore

/// Which subagent branches go with their chat: only those that hold nothing of their own.
func subagentBranchCleanupTests(_ t: T) throws {
  let repo = makeRepo()
  let root = repo + "-wts"
  defer { for p in [repo, root] { try? FileManager.default.removeItem(atPath: p) } }
  write(repo, "base.txt", "base\n")
  sh(repo, ["add", "."])
  sh(repo, ["commit", "-qm", "base"])
  // The parent chat works on a branch of its own; main never gets its work.
  let parentTree = try Git.addWorktree(repo: repo, branch: "feat/parent", root: root).get()
  let parent = ThreadInfo(projectID: UUID(), agent: "claude", cwd: parentTree, branch: "feat/parent", isWorktree: true)

  func spawn(_ name: String, base: String? = nil, changes: WorktreeChangesMode = .none) throws -> ThreadInfo {
    let made = try Git.createSubagentWorktree(
      parentCWD: parentTree, branch: "subagent/\(name)", root: root, base: base, changes: changes
    ).get()
    return ThreadInfo(
      projectID: parent.projectID, agent: "codex", title: name, cwd: made.cwd, branch: made.branch, isWorktree: true,
      worktreePath: made.worktreePath, worktreeBaseSHA: made.baseSHA, worktreeBaselineSHA: made.baselineSHA,
      parentThreadID: parent.id, subagentDepth: 1)
  }
  func commit(_ thread: ThreadInfo, _ file: String) {
    write(thread.effectiveWorktreePath, file, file + "\n")
    sh(thread.effectiveWorktreePath, ["add", "."])
    sh(thread.effectiveWorktreePath, ["commit", "-qm", file])
  }
  func remove(_ thread: ThreadInfo) throws {
    _ = try Git.removeWorktreeKeepingThreads(path: thread.effectiveWorktreePath).get()
  }
  func clean(_ thread: ThreadInfo, note: Bool = false) -> SubagentBranchCleanup {
    Git.cleanUpSubagentBranch(repo: repo, thread: thread, landedIn: thread.ancestorBranches(in: [parent]), requireNote: note)
  }
  func exists(_ branch: String?) -> Bool { Git.branches(repo).contains(branch ?? "") }

  // Nothing committed (a review). Never while it is checked out.
  let review = try spawn("review")
  t.eq(clean(review), .untouched)
  try remove(review)
  t.eq(clean(review), .deleted)
  t.expect(!exists(review.branch))
  t.eq(clean(review), .untouched)  // already gone

  // Merged into the parent's branch, which `git branch -d` in the main checkout refuses.
  let merged = try spawn("merged")
  commit(merged, "merged.txt")
  sh(parentTree, ["merge", "-q", "--no-ff", "--no-edit", "subagent/merged"])
  try remove(merged)
  t.expect(!Shell.run(["git", "-C", repo, "branch", "-d", "subagent/merged"]).ok)
  t.eq(clean(merged, note: true), .deleted)
  // Restoring the chat makes it again, on its commit.
  t.expect(try Git.recreateWorktree(repo: repo, path: merged.effectiveWorktreePath, branch: merged.branch).get().recreatedBranch)
  t.expect(FileManager.default.fileExists(atPath: merged.effectiveWorktreePath + "/merged.txt"))
  try remove(merged)
  // With its note gone it couldn't be made again, so archiving leaves it alone.
  Git.forgetRemovedWorktree(repo: repo, path: merged.effectiveWorktreePath)
  t.eq(clean(merged, note: true), .untouched)
  t.eq(clean(merged), .deleted)

  // Unmerged work stays. A recovery branch on top of it doesn't stand in for it.
  let unmerged = try spawn("unmerged")
  commit(unmerged, "unmerged.txt")
  write(unmerged.effectiveWorktreePath, "wip.txt", "wip\n")
  try remove(unmerged)
  t.eq(clean(unmerged), .kept(commits: 1))
  t.expect(exists(unmerged.branch))
  sh(repo, ["tag", "kept", "subagent/unmerged"])
  t.eq(clean(unmerged), .deleted)  // a tag holds it

  // Carried edits: the snapshot alone isn't the subagent's work, a commit on top is.
  write(parentTree, "base.txt", "parent edit\n")
  let carried = try spawn("carried", changes: .all), worked = try spawn("worked", changes: .all)
  t.expect(carried.worktreeBaselineSHA != carried.worktreeBaseSHA)
  commit(worked, "worked.txt")
  try remove(carried)
  try remove(worked)
  t.eq(clean(carried), .deleted)
  t.eq(clean(worked), .kept(commits: 1))
  // Older records have no base to tell a snapshot from a commit.
  var legacy = worked
  legacy.worktreeBaseSHA = nil
  t.eq(clean(legacy), .kept(commits: 2))
  t.eq(clean(worked), .kept(commits: 1))
  sh(parentTree, ["checkout", "--", "base.txt"])

  // Squashed into the parent's branch, as one commit with nothing in common: merging it now
  // would change nothing. Later work there doesn't matter.
  let squashed = try spawn("squashed")
  commit(squashed, "one.txt")
  commit(squashed, "two.txt")
  try remove(squashed)
  t.eq(clean(squashed), .kept(commits: 2))
  sh(parentTree, ["merge", "-q", "--squash", "subagent/squashed"])
  sh(parentTree, ["commit", "-qm", "squash"])
  write(parentTree, "later.txt", "later\n")
  sh(parentTree, ["add", "."])
  sh(parentTree, ["commit", "-qm", "later"])
  t.eq(clean(squashed), .deleted)

  // A change that differs only in whitespace, which `git cherry` calls the same.
  let spaced = try spawn("spaced")
  write(spaced.effectiveWorktreePath, "run.py", "print(\"a b\")\n")
  sh(spaced.effectiveWorktreePath, ["add", "."])
  sh(spaced.effectiveWorktreePath, ["commit", "-qm", "run"])
  try remove(spaced)
  write(parentTree, "run.py", "print(\"ab\")\n")
  sh(parentTree, ["add", "."])
  sh(parentTree, ["commit", "-qm", "run"])
  t.expect(rev(repo, ["cherry", "feat/parent", "subagent/spaced"]).hasPrefix("- "))
  t.eq(clean(spaced), .kept(commits: 1))

  // Refs that don't really hold it: a remote-tracking ref, and a symbolic one to itself.
  let lone = try spawn("lone")
  commit(lone, "lone.txt")
  try remove(lone)
  sh(repo, ["update-ref", "refs/remotes/origin/lone", "refs/heads/subagent/lone"])
  sh(repo, ["symbolic-ref", "refs/heads/alias", "refs/heads/subagent/lone"])
  t.eq(clean(lone), .kept(commits: 1))
  sh(repo, ["symbolic-ref", "--delete", "refs/heads/alias"])

  // In use by a rebase, though the checkout reads as detached. (The marker git leaves.)
  let rebasing = try spawn("rebasing")
  try remove(rebasing)
  let marker = repo + "/.git/rebase-merge"
  try FileManager.default.createDirectory(atPath: marker, withIntermediateDirectories: true)
  write(marker, "head-name", "refs/heads/subagent/rebasing\n")
  t.eq(clean(rebasing), .untouched)
  try FileManager.default.removeItem(atPath: marker)
  let rebasingTip = rev(repo, ["rev-parse", "subagent/rebasing"])
  t.eq(clean(rebasing), .deleted)
  // Whatever goes stays reachable, out of the branch list.
  t.eq(rev(repo, ["rev-parse", "refs/walrus/deleted/subagent/rebasing-\(rebasingTip.prefix(12))"]), rebasingTip)

  // The user's branch of the same name but for case, where the disk can't tell them apart.
  let cased = try spawn("cased")
  try remove(cased)
  sh(repo, ["branch", "-D", "subagent/cased"])
  sh(repo, ["branch", "Subagent/Cased", "main"])
  t.eq(clean(cased), .untouched)
  t.expect(!rev(repo, ["rev-parse", "--verify", "refs/heads/Subagent/Cased"]).isEmpty)

  // The folder is the subagent's while it is on its branch or left it there; a worktree
  // someone else put at the same path isn't.
  let moved = try spawn("moved")
  t.expect(Git.isSubagentCheckout(repo: repo, thread: moved))
  sh(moved.effectiveWorktreePath, ["checkout", "-q", "-b", "elsewhere"])
  t.expect(Git.isSubagentCheckout(repo: repo, thread: moved))
  try remove(moved)
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: moved))
  sh(repo, ["worktree", "add", "-q", "-b", "personal", moved.effectiveWorktreePath, "main"])
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: moved))
  // Even one that has been on the subagent's branch.
  sh(moved.effectiveWorktreePath, ["switch", "-q", "subagent/moved"])
  sh(moved.effectiveWorktreePath, ["switch", "-q", "personal"])
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: moved))
  // Moved by hand, with another repository's worktree in its place: ours still lists the path.
  let swapped = try spawn("swapped")
  let stranger = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: stranger) }
  sh(stranger, ["commit", "-q", "--allow-empty", "-m", "theirs"])
  try FileManager.default.moveItem(atPath: swapped.effectiveWorktreePath, toPath: root + "/away")
  sh(stranger, ["worktree", "add", "-q", "-b", "subagent/swapped", swapped.effectiveWorktreePath])
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: swapped))
  // Put back by hand on the very same branch, or a link to such a checkout.
  let readded = try spawn("readded")
  try remove(readded)
  sh(repo, ["worktree", "add", "-q", readded.effectiveWorktreePath, "subagent/readded"])
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: readded))
  // An ordinary Walrus checkout also drops recreation notes. That must not
  // turn it into an unmarked legacy checkout belonging to the old subagent.
  let replacement = try spawn("replacement")
  try remove(replacement)
  let reused = try Git.addWorktree(repo: repo, branch: "subagent/replacement", root: root).get()
  t.eq(reused, replacement.effectiveWorktreePath)
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: replacement))
  t.eq(clean(replacement), .untouched)
  t.eq(Git.currentBranch(reused), "subagent/replacement")
  let linked = try spawn("linked")
  try FileManager.default.moveItem(atPath: linked.effectiveWorktreePath, toPath: root + "/real")
  try FileManager.default.createSymbolicLink(atPath: linked.effectiveWorktreePath, withDestinationPath: root + "/real")
  t.expect(!Git.isSubagentCheckout(repo: repo, thread: linked))
  // One from before checkouts were marked, still where it was made.
  let old = try spawn("old")
  try FileManager.default.removeItem(
    atPath: rev(old.effectiveWorktreePath, ["rev-parse", "--path-format=absolute", "--git-dir"]) + "/walrus-subagent")
  t.expect(Git.isSubagentCheckout(repo: repo, thread: old))
  // Recreated by Walrus, it is the subagent's again.
  let again = try spawn("again")
  try remove(again)
  _ = try Git.recreateWorktree(repo: repo, path: again.effectiveWorktreePath, branch: again.branch).get()
  sh(again.effectiveWorktreePath, ["checkout", "-q", "--detach"])
  t.expect(Git.isSubagentCheckout(repo: repo, thread: again))

  // A merge driver that keeps our side makes any merge look like it adds nothing.
  let driven = try spawn("driven")
  write(driven.effectiveWorktreePath, "base.txt", "child\n")
  sh(driven.effectiveWorktreePath, ["commit", "-qam", "child"])
  try remove(driven)
  write(parentTree, "base.txt", "parent\n")
  sh(parentTree, ["commit", "-qam", "parent"])
  sh(repo, ["config", "merge.ours.driver", "true"])
  sh(repo, ["config", "merge.default", "ours"])
  write(repo + "/.git/info", "attributes", "* merge=ours\n")
  t.eq(clean(driven), .kept(commits: 1))

  // One subagent built on another's branch and added nothing: whichever goes first, the
  // commits stay on the other.
  let first = try spawn("first")
  commit(first, "first.txt")
  let second = try spawn("second", base: "subagent/first")
  try remove(first)
  try remove(second)
  // The warning beforehand says what the deletion will do, and changes nothing.
  func preview(_ threads: [ThreadInfo]) -> [String] {
    let landedIn = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, ["feat/parent"]) })
    return Git.unmergedSubagentWork(repo: repo, threads: threads, landedIn: landedIn)
      .map { $0.map { "\($0.title) \($0.commits) \($0.uncommitted)" } } ?? ["unknown"]
  }
  t.eq(preview([first, second]), ["second 1 false"])
  t.eq(preview([second, first]), ["first 1 false"])
  t.expect(exists("subagent/first") && exists("subagent/second"))
  let dirty = try spawn("dirty")
  t.eq(preview([dirty]), [])
  write(dirty.effectiveWorktreePath, "scratch.txt", "s\n")
  t.eq(preview([dirty]), ["dirty 0 true"])
  // Git can't say: not the same as nothing there.
  sh(repo, ["config", "status.renames", "nonsense"])
  t.eq(preview([dirty]), ["unknown"])
  sh(repo, ["config", "--unset", "status.renames"])
  // Its changes were saved when the worktree went: still there to be told about.
  try remove(dirty)
  t.eq(preview([dirty]), ["dirty 0 true"])
  // Work on another branch, or on none, since it left its own.
  let strayed = try spawn("strayed")
  sh(strayed.effectiveWorktreePath, ["checkout", "-q", "-b", "side"])
  commit(strayed, "side.txt")
  t.eq(preview([strayed]), ["strayed 1 false"])
  sh(strayed.effectiveWorktreePath, ["checkout", "-q", "--detach"])
  commit(strayed, "detached.txt")
  t.eq(preview([strayed]), ["strayed 1 false"])
  let results = [clean(first), clean(second)]
  t.eq(results, [.deleted, .kept(commits: 1)])

  // An unmerged merge commit may hold its own resolution.
  let merger = try spawn("merger")
  commit(merger, "merger.txt")
  sh(merger.effectiveWorktreePath, ["merge", "-q", "--no-ff", "--no-edit", "subagent/second"])
  try remove(merger)
  t.eq(clean(merger), .kept(commits: 2))

  // Only branches Walrus made for a subagent's own worktree.
  sh(repo, ["branch", "feature", "main"])
  var other = review
  other.branch = "feature"
  t.eq(clean(other), .untouched)
  other = review
  other.branch = "subagent/second"
  other.isWorktree = false
  t.eq(clean(other), .untouched)  // it works in its parent's folder
  t.expect(exists("feature") && exists("subagent/second") && exists("feat/parent"))

  // The wording.
  func work(_ title: String, _ commits: Int, _ uncommitted: Bool = false) -> UnmergedSubagentWork {
    UnmergedSubagentWork(title: title, branch: title, commits: commits, uncommitted: uncommitted)
  }
  t.expect(UnmergedSubagentWork.warning([]) == nil)
  t.expect(UnmergedSubagentWork.warning(nil)?.contains("couldn’t check") == true)
  let warning = UnmergedSubagentWork.warning([work("A", 2, true), work("B", 1), work("C", 0, true), work("D", 1)]) ?? ""
  t.expect(warning.hasPrefix(
    "Not merged yet: “A” (2 commits, uncommitted changes), “B” (1 commit), “C” (uncommitted changes) and 1 more."), warning)
  t.eq(UnmergedSubagentWork.branchList(["a", "b", "c", "d"]), "a, b and 2 more")

  // Nested subagents: nearest first, and a loop in damaged records ends.
  var a = ThreadInfo(projectID: UUID(), agent: "x", cwd: "/", branch: "a")
  let b = ThreadInfo(projectID: a.projectID, agent: "x", cwd: "/", branch: "b", parentThreadID: a.id)
  a.parentThreadID = b.id
  let c = ThreadInfo(projectID: a.projectID, agent: "x", cwd: "/", branch: "c", parentThreadID: b.id)
  t.eq(c.ancestorBranches(in: [a, b, c]), ["b", "a"])
}
