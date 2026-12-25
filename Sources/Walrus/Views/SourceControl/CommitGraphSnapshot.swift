import Foundation
import WalrusCore

/// One read of a folder's history for the compact graph.
struct CommitGraphSnapshot: Equatable, Sendable {
  var cwd: String
  var graph: GitGraphData
  /// What can be done with a branch depends on where it is open.
  var worktrees: [GitWorktree]

  /// Read-only; call off the main thread.
  static func load(_ cwd: String, commitCap: Int) -> CommitGraphSnapshot {
    let graph = GitGraph.load(cwd: cwd, commitCap: commitCap)
    guard graph.state == .loaded else { return CommitGraphSnapshot(cwd: cwd, graph: graph, worktrees: []) }
    return CommitGraphSnapshot(
      cwd: cwd, graph: GitGraphActions.countingBranches(graph, cwd: cwd),
      worktrees: Git.worktrees(cwd).filter { !$0.removalInProgress })
  }

  /// Where HEAD and every ref are. Much cheaper than the graph, so it can be asked every few
  /// seconds to notice a commit or switch made by an agent or in a terminal.
  static func fingerprint(_ cwd: String) -> String {
    func git(_ args: [String]) -> String {
      Shell.run(["git", "--no-optional-locks", "-C", cwd] + args, timeout: 15).stdout
    }
    return git(["rev-parse", "--symbolic-full-name", "HEAD"]) + git(["rev-parse", "HEAD"])
      + git(["for-each-ref", "--format=%(objectname) %(refname) %(worktreepath)", "refs/heads", "refs/remotes", "refs/tags"])
  }
}
