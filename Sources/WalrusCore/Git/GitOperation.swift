import Foundation

// What the Git screens ask for, what they show before anything runs, and what came of it.
// `Git.planOperation` reads the repository and never changes it, `Git.runOperation` runs a
// plan only if the repository is still as the plan described it, and `Git.undoOperation`
// puts the branch back.

/// A branch as an operation names it. Commands always get the full ref: a tag of the same
/// name would win over a short one.
package struct GitBranchName: Equatable, Hashable, Sendable {
  /// `feature/x`, or `origin/feature/x` when `remote`.
  package var name: String
  package var remote: Bool

  package init(_ name: String, remote: Bool = false) {
    self.name = name
    self.remote = remote
  }

  package var fullRef: String { (remote ? "refs/remotes/" : "refs/heads/") + name }
}

package enum GitOperation: Equatable, Hashable, Sendable {
  /// Show another branch in this folder. A remote branch gets a local one that tracks it.
  case switchBranch(GitBranchName)
  /// Look at a commit without being on a branch (a detached HEAD).
  case checkoutCommit(String)
  /// Create a branch at a commit and switch this folder to it.
  case newBranch(name: String, start: String)
  /// Open a branch in a folder of its own: an existing one when `start` is nil, else a new
  /// one at that commit.
  case newWorktree(branch: String, start: String?)
  /// Delete a linked folder. Its branch stays, and uncommitted work goes to a recovery branch.
  case removeWorktree(path: String)
  /// `fastForward` only means something where `GitOperationPlan.canFastForward` is true.
  case merge(GitBranchName, into: String, fastForward: Bool)
  case rebase(String, onto: GitBranchName)
}

/// Everything the review sheet shows. Equal plans describe the same operation on the same
/// repository, so a plan read again before running must equal the one that was confirmed.
package struct GitOperationPlan: Equatable, Sendable {
  /// How a commit or a branch label differs between the two pictures.
  package enum Mark: String, Equatable, Sendable {
    /// Only in `after`: a merge commit.
    case new
    /// Only in `after`: a rebased copy, with a new ID.
    case copy
    /// Left behind by the rebase. In `after` it is drawn as a ghost.
    case replaced
    /// In a rebase, already in the target, so it isn't copied.
    case skipped
  }

  /// One line under the pictures. `topic` is a short label; `main` always comes first, so
  /// people learn where to look.
  package struct Consequence: Equatable, Sendable, Identifiable {
    package enum Topic: String, Equatable, Sendable { case main, branch, history, files, remote, undo }
    package var topic: Topic
    /// The label shown, such as the real name of the main branch.
    package var label: String
    package var text: String
    /// Drawn with emphasis: this moves `main`, or rewrites commits.
    package var important: Bool
    package var id: String { topic.rawValue }

    package init(_ topic: Topic, label: String, _ text: String, important: Bool = false) {
      self.topic = topic
      self.label = label
      self.text = text
      self.important = important
    }
  }

  /// Why this can't run, and the one step that would help.
  package struct Blocker: Equatable, Sendable {
    package enum Fix: Equatable, Sendable {
      /// Commit or discard first, in the folder at `path`.
      case reviewChanges(path: String)
      /// Another operation to review instead.
      case instead(GitOperation, title: String)
      /// The branch is open in another folder: go there.
      case goTo(path: String)
      /// Nothing to do: already up to date.
      case close
    }
    package var message: String
    package var fix: Fix?

    package init(_ message: String, fix: Fix? = nil) {
      self.message = message
      self.fix = fix
    }
  }

  /// Found by trying the merge or rebase out of the checkout. Nothing has been changed.
  package struct Conflicts: Equatable, Sendable {
    package var paths: [String]
    /// In a rebase, the subject of the commit that stops it. Later ones aren't known.
    package var commit: String?

    package init(paths: [String], commit: String? = nil) {
      self.paths = paths
      self.commit = commit
    }
  }

  package var operation: GitOperation
  /// The folder the operation runs in and whose files change. For "merge Y into main" this is
  /// the folder with `main` checked out, not the one the user was looking at.
  package var checkout: String
  /// The branch checked out in `checkout`, nil when detached.
  package var branch: String?
  package var mainBranch: String?
  /// Full ref (or `HEAD`) to commit, for every ref the plan depends on.
  package var tips: [String: String] = [:]
  /// "Merge fix-login into main"
  package var title: String
  /// One plain sentence: "Add fix-login's 3 commits to main."
  package var headline: String
  /// The button: "Merge into main".
  package var actionTitle: String
  /// Cropped to the commits the operation is about. Commits that don't exist yet have
  /// placeholder ids starting `preview:`, which must never reach git or the pasteboard.
  package var before: GitGraphData?
  package var after: GitGraphData?
  /// By commit id, for both pictures.
  package var marks: [String: Mark] = [:]
  /// Branches that point somewhere else in `after`.
  package var movedBranches: Set<String> = []
  /// Commits left out at the bottom of the pictures.
  package var hiddenCommits = 0
  package var consequences: [Consequence] = []
  package var warnings: [String] = []
  package var conflicts: Conflicts?
  package var blocker: Blocker?
  /// What to type for the same result, run from `checkout`.
  package var command: String
  /// The target has no commits of its own, so its label could simply move forward.
  package var canFastForward = false

  package var canRun: Bool { blocker == nil && conflicts == nil }

  package init(
    operation: GitOperation, checkout: String, branch: String? = nil, title: String, headline: String,
    actionTitle: String, command: String
  ) {
    self.operation = operation
    self.checkout = checkout
    self.branch = branch
    self.title = title
    self.headline = headline
    self.actionTitle = actionTitle
    self.command = command
  }
}

/// How to put things back. Valid only while the branch is still where the operation left it.
package struct GitUndo: Equatable, Sendable {
  package enum Kind: Equatable, Sendable {
    /// Move the checked-out branch from `new` back to `old`.
    case moveBranch(String, old: String, new: String)
    /// Go back to the branch (or, when `branch` is nil, the commit) that was checked out.
    case switchBack(branch: String?, commit: String)
  }
  package var checkout: String
  package var kind: Kind
  /// "Undo Merge", "Undo Rebase", "Switch Back".
  package var title: String

  package init(checkout: String, kind: Kind, title: String) {
    self.checkout = checkout
    self.kind = kind
    self.title = title
  }
}

package struct GitOperationResult: Sendable {
  /// "Merged fix-login into main. Not pushed."
  package var message: String
  /// The commit to select in the graph.
  package var commit: String?
  package var undo: GitUndo?
  /// For `newWorktree`: what the thread that will use the folder needs.
  package var worktree: (path: String, start: String?, token: FreshWorktrees.Token?)?
  /// It worked, but something after it didn't (a hook, the checkout's files).
  package var warning: String?

  package init(message: String, commit: String? = nil, undo: GitUndo? = nil) {
    self.message = message
    self.commit = commit
    self.undo = undo
  }
}

package enum GitOperationFailure: Error, Equatable, Sendable {
  /// The repository isn't as the plan described it. Nothing ran; plan again and ask again.
  case changed
  case failed(String)
}

/// A merge or rebase someone (an agent, a terminal) left unfinished in a checkout.
package struct GitUnfinishedOperation: Equatable, Sendable {
  /// "merge", "rebase", "cherry-pick" and so on.
  package var name: String
  package var branch: String?
  package var conflicts: [String]

  package init(name: String, branch: String? = nil, conflicts: [String] = []) {
    self.name = name
    self.branch = branch
    self.conflicts = conflicts
  }
}
