import Foundation

extension Git {
  /// Whether `commit` has work from `branch` that the main branch doesn't. A worktree can be
  /// started from any commit in the graph, so the folder and branch name alone don't say that it
  /// holds a contributor's code, which gets no local files and no setup command. When Git can't
  /// say, the answer is yes.
  package static func sharesUnlandedWork(_ cwd: String, commit: String, with branch: String) -> Bool {
    func git(_ args: [String]) -> Shell.Result {
      Shell.runBytes(["git", "-C", cwd] + args, env: Shell.gitEnvironment()).result
    }
    let ref = "refs/heads/" + branch
    // The contributor's branch is gone, and with it what could be compared.
    guard git(["rev-parse", "--verify", "--quiet", ref + "^{commit}"]).ok else { return false }
    let shared = git(["merge-base", commit, ref])
    if shared.status == 1 { return false }  // unrelated histories
    let base = shared.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard shared.ok, !base.isEmpty, let main = baseBranch(cwd) else { return true }
    return !["refs/heads/" + main, "refs/remotes/origin/" + main].contains {
      git(["merge-base", "--is-ancestor", base, $0]).ok
    }
  }
}
