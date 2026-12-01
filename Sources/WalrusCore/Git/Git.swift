import Darwin
import Foundation

public struct GitError: Error, Sendable {
  public var message: String
  public init(_ message: String) { self.message = message }
}

/// Git operations (shelling out to `git`). Synchronous: call off the main thread.
public enum Git {
  /// Create `<root>/<branch>` worktree on a new branch (or existing branch).
  /// root "sibling" → `<repo>.worktrees/<branch>` next to the repo.
  /// Validates the repository (and optional `startPoint`) before creating any directories.
  public static func addWorktree(
    repo: String, branch: String, root: String, startPoint: String? = nil
  ) -> Result<String, GitError> {
    guard topLevel(repo) != nil else {
      return .failure(GitError("'\(repo)' is not a git repository"))
    }
    if let startPoint {
      let check = Shell.run([
        "git", "-C", repo, "rev-parse", "--verify", "--quiet", "\(startPoint)^{commit}",
      ])
      guard check.ok else {
        return .failure(GitError("Cannot resolve base '\(startPoint)' to a commit"))
      }
    }
    // "/" → "__" keeps feature/api and feature-api distinct.
    let safe = branch.replacingOccurrences(of: "/", with: "__")
    let base: String
    if root == "sibling" || root.isEmpty {
      base = repo + ".worktrees"
    } else {
      base = Paths.expand(root) + "/" + URL(fileURLWithPath: repo).lastPathComponent
    }
    let path = base + "/" + safe
    let baseExisted = FileManager.default.fileExists(atPath: base)
    try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let exists = Shell.run(["git", "-C", repo, "rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok
    var args =
      exists
      ? ["git", "-C", repo, "worktree", "add", path, branch]
      : ["git", "-C", repo, "worktree", "add", "-b", branch, path]
    if !exists, let startPoint {
      args.append(startPoint)
    }
    let r = Shell.run(args)
    if r.ok { return .success(path) }
    if !baseExisted { _ = rmdir(base) }
    return .failure(GitError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}
