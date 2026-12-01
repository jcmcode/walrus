import Foundation

/// Quick sync actions for the activity rail. Synchronous: call off the main thread.
extension Git {
  /// Fast-forward-only pull of the current branch's upstream (never creates merge commits).
  public static func pull(_ cwd: String) -> Result<String, GitError> {
    guard currentBranch(cwd) != nil else { return .failure(GitError("detached HEAD: nothing to pull")) }
    guard currentUpstream(cwd) != nil else { return .failure(GitError("no upstream branch to pull from")) }
    let r = Shell.run(["git", "-C", cwd, "pull", "--ff-only"], timeout: 120)
    if r.ok {
      let out = (r.stdout + "\n" + r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
      let last = out.split(separator: "\n").last.map(String.init) ?? ""
      return .success(last.isEmpty ? "Pulled" : last)
    }
    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return .failure(GitError(e.isEmpty ? "git pull failed (exit \(r.status))" : e))
  }

  /// `git fetch` so ahead/behind counts are fresh.
  public static func fetch(_ cwd: String) -> Result<Void, GitError> {
    let r = Shell.run(["git", "-C", cwd, "fetch", "--quiet"], timeout: 60)
    return r.ok
      ? .success(()) : .failure(GitError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}
