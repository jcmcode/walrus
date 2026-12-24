import Foundation

public struct GitError: Error, Sendable {
  public var message: String
  public init(_ message: String) { self.message = message }
}

/// Git operations (shelling out to `git`). Synchronous: call off the main thread.
public enum Git {
  /// Create `<root>/<branch>` worktree on a new branch (or existing branch).
  /// root "sibling" → `<repo>.worktrees/<branch>` next to the repo.
  public static func addWorktree(repo: String, branch: String, root: String)
    -> Result<String, GitError>
  {
    let path = worktreePath(repo: repo, branch: branch, root: root)
    guard !removalPending(path) else { return .failure(GitError("Removal pending at \(path).")) }
    let exists = g(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok
    let args = exists ? ["worktree", "add", path, branch] : ["worktree", "add", "-b", branch, path]
    let r = g(repo, args)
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
    guard !removalPending(path) else { return .failure(GitError("Removal pending at \(path).")) }
    guard !FileManager.default.fileExists(atPath: path) else {
      return .failure(GitError("The worktree destination already exists at \(path)."))
    }
    // Acquire a new branch before checkout. A name collision belongs to someone else,
    // and even a failed checkout hook can leave a registered worktree behind.
    let create = g(repo, ["branch", "--no-track", "--", branch, head])
    guard create.ok else { return .failure(fail(create)) }
    var created = NewWorktree(repo: repo, path: path, branch: branch, head: head)
    let checkout = g(repo, ["worktree", "add", "--", path, branch])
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
  package static func addOrReuseWorktree(
    from cwd: String, newBranch branch: String, root: String, recovery: FreshWorktrees.Recovery? = nil
  ) -> Result<(worktree: NewWorktree, reused: Bool), GitError> {
    if let repo = mainWorktreePath(cwd) {
      let path = worktreePath(repo: repo, branch: branch, root: root)
      guard !removalPending(path) else { return .failure(GitError("Removal pending at \(path).")) }
      let expected = ClientFS.canonical(path)
      if let w = worktrees(cwd).first(where: { $0.branch == branch && ClientFS.canonical($0.path) == expected }) {
        let token = recovery?.recover(at: path, branch: branch)
        return .success((NewWorktree(repo: repo, path: w.path, branch: branch, head: w.head ?? "", freshToken: token), true))
      }
    }
    // No checkout to retry. A fresh creation must supersede any abandoned receipt.
    recovery?.discard()
    return addWorktree(from: cwd, newBranch: branch, root: root, recovery: recovery).map { ($0, false) }
  }

  package struct NewWorktree: Sendable, Equatable {
    let repo: String
    package let path: String
    package let branch: String
    package let head: String
    package var freshToken: FreshWorktrees.Token? = nil
  }
}
