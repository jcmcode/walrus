import Foundation

/// Sync actions for the activity rail. Synchronous: call off the main thread. Through `Git.remote`,
/// since nobody can answer a prompt from a click.
extension Git {
  /// Fast-forward only.
  public static func pull(_ cwd: String) -> Result<String, GitError> {
    guard currentBranch(cwd) != nil else { return .failure(GitError("detached HEAD: nothing to pull")) }
    guard currentUpstream(cwd) != nil else { return .failure(GitError("no upstream branch to pull from")) }
    let r = remote(cwd, ["pull", "--ff-only"], timeout: 120)
    if r.ok {
      let out = (r.stdout + "\n" + r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
      let last = out.split(separator: "\n").last.map(String.init) ?? ""
      return .success(last.isEmpty ? "Pulled" : last)
    }
    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return .failure(GitError(e.isEmpty ? "git pull failed (exit \(r.status))" : e))
  }

  /// So ahead/behind counts are fresh.
  public static func fetch(_ cwd: String) -> Result<Void, GitError> {
    result(remote(cwd, ["fetch", "--quiet"], timeout: 60))
  }
}
