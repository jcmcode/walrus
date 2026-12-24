import Foundation

/// What the palette and the rail's branch menu offer for the branch being worked in. Built only
/// from what the window's Git poll already knows, so showing it never runs git.
package struct GitBranchAction: Equatable, Identifiable, Sendable {
  package let id: String
  /// "Merge fix-login into main…"
  package let title: String
  /// "Merge into main…", where the branch is already named beside it.
  package let shortTitle: String
  package let operation: GitOperation

  /// Empty on the main branch itself and on a detached HEAD: there is nothing to land, and
  /// main is never rebased.
  package static func actions(branch: String?, main: String?) -> [GitBranchAction] {
    guard let branch, let main, !branch.isEmpty, !main.isEmpty, branch != main else { return [] }
    return [
      GitBranchAction(
        id: "git-merge", title: "Merge \(branch) into \(main)…", shortTitle: "Merge into \(main)…",
        operation: .merge(GitBranchName(branch), into: main, fastForward: false)),
      GitBranchAction(
        id: "git-update", title: "Update \(branch) from \(main)…", shortTitle: "Update from \(main)…",
        operation: .merge(GitBranchName(main), into: branch, fastForward: true)),
      GitBranchAction(
        id: "git-rebase", title: "Rebase \(branch) onto \(main)…", shortTitle: "Rebase onto \(main)…",
        operation: .rebase(branch, onto: GitBranchName(main))),
    ]
  }
}
