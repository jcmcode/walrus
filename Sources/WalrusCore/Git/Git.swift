import Foundation

public struct GitError: Error, Sendable {
  public var message: String
  package var offersNewBranch = false
  public init(_ message: String) { self.message = message }
}

/// Git operations (shelling out to `git`). Synchronous: call off the main thread.
public enum Git {
  /// A new checkout must never inherit another chat's recreation notes.
  /// Hold the same lock as removal and recreate through the post-checkout hook.
  static func freshCheckout(_ repo: String, path: String, create: () throws(GitError) -> Shell.Result)
    throws(GitError) -> Shell.Result
  {
    let lock = try removalLock(path)
    defer { close(lock) }
    try releaseCommittedPath(path)
    if case .cleared(let kept, _) = try finishRecreate(path), !kept.isEmpty {
      throw GitError("An unfinished worktree was in the way. \(keptMessage(kept)) Try again.")
    }
    guard !removalPending(path) else { throw GitError("Removal pending at \(path).") }
    let existed = entryExists(path + "/.git")
    let result = try create()
    if result.ok || (!existed && entryExists(path + "/.git")) {
      let bases = removedWorktreeRefBases(path)
      try markReplacement(path, repo: repo, bases: bases)
      if !forgetRemovedWorktree(repo: repo, refBases: bases) {
        throw GitError("Checkout created at \(path), but old recreation notes remain. Check permissions on the Git refs.")
      }
      forgetEarlierWork(repo: repo, path: path)
      removalSkills?.settle(path, .left)
    }
    return result
  }

  /// Create `<root>/<branch>` worktree on a new branch (or existing branch).
  /// root "sibling" → `<repo>.worktrees/<branch>` next to the repo.
  public static func addWorktree(repo: String, branch: String, root: String)
    -> Result<String, GitError>
  {
    let path = worktreePath(repo: repo, branch: branch, root: root)
    let exists = g(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok
    let args = exists ? ["worktree", "add", path, branch] : ["worktree", "add", "-b", branch, path]
    let r: Shell.Result
    do { r = try freshCheckout(repo, path: path) { g(repo, args) } } catch { return .failure(error) }
    return r.ok ? .success(path) : .failure(fail(r))
  }

  /// `addWorktree(repo:branch:root:)` returning the `FreshWorktrees.Token` for the checkout
  /// it created, so only this launch can claim worktree setup for it.
  package static func addWorktreeWithReceipt(repo: String, branch: String, root: String)
    -> Result<(path: String, freshToken: FreshWorktrees.Token?), GitError>
  {
    addWorktree(repo: repo, branch: branch, root: root).map { ($0, FreshWorktrees.note($0)) }
  }

  static func worktreePath(repo: String, branch: String, root: String) -> String {
    // "/" → "__" keeps feature/api and feature-api distinct.
    let safe = branch.replacingOccurrences(of: "/", with: "__")
    return worktreeFolder(repo: repo, root: root) + "/" + safe
  }

  /// The folder Walrus makes this repository's worktrees in (`config.worktreeRoot`). A
  /// checkout outside it was made by the user or another tool, and is theirs to remove.
  public static func worktreeFolder(repo: String, root: String) -> String {
    root == "sibling" || root.isEmpty
      ? repo + ".worktrees" : Paths.expand(root) + "/" + URL(fileURLWithPath: repo).lastPathComponent
  }

  /// The caller supplies HEAD even in a nested or detached checkout. The main checkout
  /// supplies the destination layout, so siblings at every depth share the configured root.
  /// `commit` starts the branch elsewhere (a subagent's requested base); it must already
  /// be a resolved SHA, never a user string that could read as an option.
  package static func addWorktree(
    from cwd: String, newBranch branch: String, root: String, at commit: String? = nil,
    recovery: FreshWorktrees.Recovery? = nil
  ) -> Result<NewWorktree, GitError> {
    guard let repo = mainWorktreePath(cwd) else { return .failure(GitError("No Git worktree at \(cwd).")) }
    let rev = g(cwd, ["rev-parse", "--verify", "\(commit ?? "HEAD")^{commit}"])
    guard rev.ok else { return .failure(fail(rev)) }
    let head = rev.stdout.trimmingCharacters(in: .newlines)
    let path = worktreePath(repo: repo, branch: branch, root: root)
    guard !removalHolds(path) else { return .failure(GitError("Removal pending at \(path).")) }
    guard !FileManager.default.fileExists(atPath: path) else {
      return .failure(GitError("The worktree destination already exists at \(path)."))
    }
    // Acquire a new branch before checkout. A name collision belongs to someone else,
    // and even a failed checkout hook can leave a registered worktree behind.
    var created = NewWorktree(repo: repo, path: path, branch: branch, head: head)
    let checkout: Shell.Result
    do {
      checkout = try freshCheckout(repo, path: path) { () throws(GitError) in
        _ = try checked(g(repo, ["branch", "--no-track", "--", branch, head]))
        return g(repo, ["worktree", "add", "--", path, branch])
      }
    } catch { return .failure(error) }
    guard checkout.ok else {
      if checkout.status == 124 {
        // A checkout hook can outlive the timed-out Git process and still be writing here.
        return .failure(GitError("Checkout timed out. Inspect branch '\(branch)' and worktree \(path)."))
      }
      let error = fail(checkout)
      if case .failure(let cleanup) = discardUnusedWorktree(created) {
        return .failure(GitError("\(error.message) \(cleanup.message)"))
      }
      return .failure(error)
    }
    created.freshToken = FreshWorktrees.note(path, branch: branch, recovery: recovery)
    return .success(created)
  }

  /// A Ramble launch: reuse the checkout an interrupted launch already made for `branch`
  /// (`reused`), else create one from `cwd`'s HEAD. Reused checkouts are never discarded.
  /// Only a checkout at the exact path Walrus would have made counts: a branch the user
  /// already has checked out elsewhere (their main checkout, their own worktree) is never
  /// handed to an autonomous agent; creation then fails on the branch and the card says so.
  /// A branch nobody has checked out can be left from an earlier try, or be the user's. Either
  /// way it is left alone, and this launch gets the next free name.
  package static func addOrReuseWorktree(
    from cwd: String, newBranch branch: String, root: String, recovery: FreshWorktrees.Recovery? = nil
  ) -> Result<(worktree: NewWorktree, reused: Bool), GitError> {
    if let repo = mainWorktreePath(cwd) {
      let path = worktreePath(repo: repo, branch: branch, root: root)
      guard !removalHolds(path) else { return .failure(GitError("Removal pending at \(path).")) }
      let expected = ClientFS.canonical(path)
      if let w = worktrees(cwd).first(where: { $0.branch == branch && ClientFS.canonical($0.path) == expected }) {
        guard !w.removalInProgress else { return .failure(GitError("Removal pending at \(path). Check Worktrees for recovery options.")) }
        let token = recovery?.recover(at: path, branch: branch)
        return .success((NewWorktree(repo: repo, path: w.path, branch: branch, head: w.head ?? "", freshToken: token), true))
      }
    }
    var name = branch
    if let repo = mainWorktreePath(cwd), commitID(repo, "refs/heads/" + branch) != nil, !isInUse(branch, repo: repo) {
      for next in (2...9).map({ "\(branch)-\($0)" }) {
        let path = worktreePath(repo: repo, branch: next, root: root)
        if let w = worktrees(repo).first(where: { $0.branch == next && ClientFS.canonical($0.path) == ClientFS.canonical(path) }),
          !w.removalInProgress, let token = recovery?.recover(at: path, branch: next) {
          // The receipt says this very launch made it before it was interrupted.
          return .success((NewWorktree(repo: repo, path: w.path, branch: next, head: w.head ?? "", freshToken: token), true))
        }
        if commitID(repo, "refs/heads/" + next) == nil, !entryExists(path) {
          name = next
          break
        }
      }
    }
    // No checkout to retry. A fresh creation must supersede any abandoned receipt.
    recovery?.discard()
    return addWorktree(from: cwd, newBranch: name, root: root, recovery: recovery).map { ($0, false) }
  }

  package struct NewWorktree: Sendable, Equatable {
    let repo: String
    package let path: String
    package let branch: String
    package let head: String
    package var freshToken: FreshWorktrees.Token? = nil
  }
}
