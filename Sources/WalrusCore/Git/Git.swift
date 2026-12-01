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
    // "/" → "__" keeps feature/api and feature-api distinct.
    let safe = branch.replacingOccurrences(of: "/", with: "__")
    let base: String
    if root == "sibling" || root.isEmpty {
      base = repo + ".worktrees"
    } else {
      base = Paths.expand(root) + "/" + URL(fileURLWithPath: repo).lastPathComponent
    }
    let path = base + "/" + safe
    try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let exists = Shell.run(["git", "-C", repo, "rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok
    let args =
      exists
      ? ["git", "-C", repo, "worktree", "add", path, branch]
      : ["git", "-C", repo, "worktree", "add", "-b", branch, path]
    let r = Shell.run(args)
    if r.ok { return .success(path) }
    return .failure(GitError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}
