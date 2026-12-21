import CryptoKit
import Foundation

/// What `Git.recreateWorktree` did besides checking the branch out again.
public struct RecreatedWorktree: Equatable, Sendable {
  /// The uncommitted work saved at removal is back in the checkout.
  public var restoredChanges = false
  /// A `walrus-wt-delete-<n>` branch that still holds what was saved: it wasn't applied
  /// (the checkout came back on a different commit) or couldn't be confirmed, so it was kept.
  public var recoveryBranch: String?
  /// The checkout's branch had been deleted and was created again at its last commit.
  public var recreatedBranch = false

  public init() {}
}

// Removing a worktree while its threads stay, and bringing it back later.
//
// The threads keep their transcripts and the branch. What a later "recreate" needs is kept in
// the repository itself, under `refs/walrus/removed/<checkout>/`:
//   head      the commit the checkout was on
//   work      the commit holding its files as they were on disk (only if anything was uncommitted)
//   index     the tree of its index (always beside `work`: without it the notes are incomplete)
//   recovery  a symbolic ref naming the visible `walrus-wt-delete-<n>` branch made for it
// Refs are used, not a field on `ThreadInfo`, because threads round-trip through the session
// host, and a host from an older build would drop the field. The session host and the app
// both remove worktrees, and both can write a ref. They are named for the checkout's path,
// not a thread: several threads can share one checkout, and any of them may ask for it back.
// Like the recovery branches, they are local refs: a `git push --mirror` would publish them.
extension Git {
  static let removedWorktreeNotes = ["head", "work", "index", "recovery"]

  static func removedWorktreeRef(_ path: String, _ name: String) -> String {
    let digest = SHA256.hash(data: Data(canonicalPath(path).utf8))
    return "refs/walrus/removed/\(digest.prefix(10).map { String(format: "%02x", $0) }.joined())/\(name)"
  }

  /// `removeWorktreeKeepingBranch` for threads that stay: the checkout goes, the branch
  /// stays, uncommitted work is saved to a recovery branch (returned), and enough is noted
  /// for `recreateWorktree` to put all of it back.
  public static func removeWorktreeKeepingThreads(path: String) -> Result<String?, GitError> {
    let checkout = canonicalPath(path)  // the notes' key, read while the folder still exists
    let save: WorktreeSave
    switch removeWorktreeSaving(path: path) {
    case .success(let saved): save = saved
    case .failure(let error): return .failure(error)
    }
    // A note that can't be written costs only the automatic restore: the branches still
    // hold everything. Notes of an earlier removal at this path describe a checkout that is gone.
    forgetRemovedWorktree(repo: save.main, path: checkout)
    func ref(_ name: String) -> String { removedWorktreeRef(checkout, name) }
    var written = g(save.main, ["update-ref", ref("head"), save.head]).ok
    if let work = save.workingCommit { written = g(save.main, ["update-ref", ref("work"), work]).ok && written }
    if let index = save.indexTree { written = g(save.main, ["update-ref", ref("index"), index]).ok && written }
    if let branch = save.recoveryBranch {
      written = g(save.main, ["symbolic-ref", ref("recovery"), "refs/heads/\(branch)"]).ok && written
    }
    // All or nothing: with `index` missing, a recreate would put the files back, find the
    // index "matching", and drop the recovery branch that held the only staged copy.
    if !written { forgetRemovedWorktree(repo: save.main, path: checkout) }
    return .success(save.recoveryBranch)
  }

  /// Drop the notes of a removed checkout no thread will ask for again. Its recovery
  /// branch, if any, stays.
  public static func forgetRemovedWorktree(repo: String, path checkout: String) {
    // `--no-deref`: `recovery` is a symbolic ref, and deleting through it would delete the branch.
    for name in removedWorktreeNotes { _ = g(repo, ["update-ref", "--no-deref", "-d", removedWorktreeRef(checkout, name)]) }
  }

  /// True when the registration git keeps for the missing worktree at `path` has nothing
  /// staged: its index is `head`'s tree.
  private static func staleRegistrationIsClean(main: String, path: String, head: String) throws(GitError) -> Bool {
    let common = try checked(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"]))
    let fm = FileManager.default
    for id in (try? fm.contentsOfDirectory(atPath: common + "/worktrees")) ?? [] {
      let admin = common + "/worktrees/" + id
      guard let gitdir = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) else { continue }
      let folder = URL(fileURLWithPath: gitdir.trimmingCharacters(in: .whitespacesAndNewlines)).deletingLastPathComponent().path
      guard canonicalPath(folder) == path else { continue }
      guard fm.fileExists(atPath: admin + "/index") else { return true }  // never checked out: nothing staged
      let index = try checked(Shell.run(
        ["env", "GIT_INDEX_FILE=\(admin)/index", "git", "-C", main, "-c", "core.hooksPath=/dev/null", "write-tree"], timeout: 60))
      return try index == checked(g(main, ["rev-parse", "--verify", "\(head)^{tree}"]))
    }
    return false
  }

  /// Check the branch out again at the path it had, so the agent finds its
  /// conversation where it left it, and put back the uncommitted work saved at removal.
  /// Refuses rather than guesses: an existing folder, a locked registration, a branch
  /// checked out elsewhere and a missing branch with no noted commit all fail untouched.
  public static func recreateWorktree(repo: String, path: String, branch: String?)
    -> Result<RecreatedWorktree, GitError>
  {
    do throws(GitError) {
      guard !FileManager.default.fileExists(atPath: path) else {
        throw GitError("A folder already exists at \(path). Move it away before recreating the worktree.")
      }
      // A worktree on a disk that isn't mounted is not a removed one: git would drop its
      // registration and build a second checkout where the disk mounts.
      let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
      guard FileManager.default.fileExists(atPath: parent) else {
        throw GitError("The folder that held this worktree, \(parent), isn't available. Is its disk connected?")
      }
      guard let main = mainWorktreePath(repo) else { throw GitError("No Git repository at \(repo).") }
      // A folder deleted by hand leaves its registration behind, and git won't reuse the path.
      let wanted = canonicalPath(path)
      if let stale = worktrees(main).dropFirst().first(where: { canonicalPath($0.path) == wanted }) {
        guard !stale.isLocked else { throw GitError("The removed worktree is still locked. Unlock it with git first.") }
        guard !FileManager.default.fileExists(atPath: stale.path) else {
          throw GitError("Git still has a worktree at \(stale.path). Remove it with git first.")
        }
        // Clearing the registration deletes its index and its HEAD. A folder that was moved
        // rather than deleted may still own staged work or a detached commit there.
        guard stale.branch != nil, !stale.isDetached, let head = stale.head,
          try staleRegistrationIsClean(main: main, path: wanted, head: head)
        else {
          throw GitError(
            "Git still lists a worktree at \(stale.path), and it holds staged changes or a detached commit. "
              + "If the folder was moved, run “git worktree repair” from it; if it is gone for good, run “git worktree prune”. Then recreate.")
        }
        _ = try checked(g(main, ["worktree", "remove", "--force", "--", stale.path]))
      }
      func note(_ name: String, _ kind: String) -> String? {
        output(g(main, ["rev-parse", "--verify", "--quiet", removedWorktreeRef(path, name) + "^{\(kind)}"]))
      }
      let head = note("head", "commit"), work = note("work", "commit"), index = note("index", "tree")
      // Only a recovery branch Walrus made, and only while it still exists. One step, never
      // a chain: a branch that was itself pointed at another would name that other one.
      let recovery = output(g(main, ["symbolic-ref", "--quiet", "--no-recurse", removedWorktreeRef(path, "recovery")]))
        .flatMap { $0.hasPrefix("refs/heads/" + deleteBranchPrefix) ? String($0.dropFirst("refs/heads/".count)) : nil }
        .flatMap { g(main, ["rev-parse", "--verify", "--quiet", "refs/heads/\($0)"]).ok ? $0 : nil }
      var result = RecreatedWorktree()
      let name = branch.flatMap { $0.isEmpty ? nil : $0 }
      let add: [String]
      if let name, g(main, ["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"]).ok {
        add = ["--", path, name]
      } else if let name, let head {
        add = ["-b", name, "--", path, head]
        result.recreatedBranch = true
      } else if name == nil, let head {
        add = ["--detach", "--", path, head]
      } else {
        throw GitError("The branch \(name.map { "“\($0)” " } ?? "")no longer exists, so its worktree can't be recreated.")
      }
      _ = try checked(g(main, ["worktree", "add"] + add, timeout: 120))

      result.recoveryBranch = recovery
      // Only onto the commit it was saved from: over other commits the saved files would
      // read as edits that undo them.
      if let head, output(g(path, ["rev-parse", "--verify", "HEAD^{commit}"])) == head {
        var confirmed = work == nil  // nothing was uncommitted: the branch only held a detached HEAD
        if let work, g(path, ["restore", "--source=\(work)", "--worktree", "--", "."], timeout: 120).ok,
          index == nil || g(path, ["restore", "--source=\(index!)", "--staged", "--", "."], timeout: 120).ok
        {
          result.restoredChanges = true
          // Drop the recovery branch only once the checkout provably holds the same files
          // and the same index. With no `index` note what was staged is unknown, and the
          // recovery branch may hold the only copy of it.
          do throws(GitError) {
            guard let index else { throw GitError("incomplete notes") }
            let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
            let workTree = try checked(g(main, ["rev-parse", "--verify", "\(work)^{tree}"]))
            let staged = try checked(g(path, ["-c", "core.hooksPath=/dev/null", "write-tree"]))
            let onDisk = try workingTreeForRemoval(path, headTree: headTree)
            confirmed = staged == index && onDisk == workTree
          } catch { confirmed = false }
        }
        // Never a branch someone has since checked out or turned into a symbolic ref.
        if confirmed, let recovery, !worktrees(main).contains(where: { $0.branch == recovery }),
          !g(main, ["symbolic-ref", "--quiet", "refs/heads/\(recovery)"]).ok,
          g(main, ["update-ref", "--no-deref", "-d", "refs/heads/\(recovery)", work ?? head]).ok
        {
          result.recoveryBranch = nil
        }
      }
      forgetRemovedWorktree(repo: main, path: path)
      return .success(result)
    } catch {
      return .failure(error)
    }
  }
}
