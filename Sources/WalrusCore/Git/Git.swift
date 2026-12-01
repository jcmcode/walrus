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
    let exists = g(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok
    let args = exists ? ["worktree", "add", path, branch] : ["worktree", "add", "-b", branch, path]
    let r = g(repo, args)
    return r.ok ? .success(path) : .failure(fail(r))
  }

  private static func worktreePath(repo: String, branch: String, root: String) -> String {
    // "/" → "__" keeps feature/api and feature-api distinct.
    let safe = branch.replacingOccurrences(of: "/", with: "__")
    let base: String
    if root == "sibling" || root.isEmpty {
      base = repo + ".worktrees"
    } else {
      base = Paths.expand(root) + "/" + URL(fileURLWithPath: repo).lastPathComponent
    }
    return base + "/" + safe
  }

  /// The caller supplies HEAD even in a nested or detached checkout. The main checkout
  /// supplies the destination layout, so siblings at every depth share the configured root.
  /// `commit` starts the branch elsewhere (a subagent's requested base); it must already
  /// be a resolved SHA, never a user string that could read as an option.
  package static func addWorktree(
    from cwd: String, newBranch branch: String, root: String, at commit: String? = nil
  ) -> Result<NewWorktree, GitError> {
    guard let repo = mainWorktreePath(cwd) else { return .failure(GitError("No Git worktree at \(cwd).")) }
    let rev = g(cwd, ["rev-parse", "--verify", "\(commit ?? "HEAD")^{commit}"])
    guard rev.ok else { return .failure(fail(rev)) }
    let head = rev.stdout.trimmingCharacters(in: .newlines)
    let path = worktreePath(repo: repo, branch: branch, root: root)
    guard !FileManager.default.fileExists(atPath: path) else {
      return .failure(GitError("The worktree destination already exists at \(path)."))
    }
    // Acquire a new branch before checkout. A name collision belongs to someone else,
    // and even a failed checkout hook can leave a registered worktree behind.
    let create = g(repo, ["branch", "--no-track", "--", branch, head])
    guard create.ok else { return .failure(fail(create)) }
    let created = NewWorktree(repo: repo, path: path, branch: branch, head: head)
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
    return .success(created)
  }

  package struct NewWorktree: Sendable, Equatable {
    let repo: String
    package let path: String
    package let branch: String
    package let head: String
  }
}
