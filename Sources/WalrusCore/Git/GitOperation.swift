import Foundation

// `Git.planOperation` reads the repository and never changes it, `Git.runOperation` runs a plan
// only if the repository is still as described, and `Git.undoOperation` puts the branch back.

/// Commands always get the full ref: a tag of the same name would win over a short one.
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
  /// A remote branch gets a local one that tracks it.
  case switchBranch(GitBranchName)
  /// A detached HEAD.
  case checkoutCommit(String)
  /// Create a branch at a commit and switch this folder to it.
  case newBranch(name: String, start: String)
  /// An existing branch when `start` is nil, else a new one at that commit.
  case newWorktree(branch: String, start: String?)
  /// Its branch stays, and uncommitted work goes to a recovery branch.
  case removeWorktree(path: String)
  /// `fastForward` only matters where `GitOperationPlan.canFastForward` is true.
  case merge(GitBranchName, into: String, fastForward: Bool)
  case rebase(String, onto: GitBranchName)
}

/// Everything the review sheet shows. A plan read again before running must equal the confirmed
/// one.
package struct GitOperationPlan: Equatable, Sendable {
  package enum Mark: String, Equatable, Sendable {
    /// Only in `after`: a merge commit.
    case new
    /// Only in `after`: a rebased copy, with a new ID.
    case copy
    /// Left behind by the rebase; a ghost in `after`.
    case replaced
    /// Already in the rebase's target, so it isn't copied.
    case skipped
  }

  /// One line under the pictures. `main` always comes first, so people learn where to look.
  package struct Consequence: Equatable, Sendable, Identifiable {
    package enum Topic: String, Equatable, Sendable { case main, branch, history, files, remote, undo }
    package var topic: Topic
    /// Such as the real name of the main branch.
    package var label: String
    package var text: String
    /// Emphasized: this moves `main`, or rewrites commits.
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
      /// In the folder at `path`.
      case reviewChanges(path: String)
      case instead(GitOperation, title: String)
      /// The branch is open there.
      case goTo(path: String)
      /// Already up to date.
      case close
    }
    package var message: String
    package var fix: Fix?

    package init(_ message: String, fix: Fix? = nil) {
      self.message = message
      self.fix = fix
    }
  }

  /// Found by trying the operation out of the checkout. Nothing has been changed.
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
  /// The folder whose files change. For "merge Y into main" this is the one with `main` checked
  /// out, not the one the user was looking at.
  package var checkout: String
  /// Nil when detached.
  package var branch: String?
  package var mainBranch: String?
  /// Full ref (or `HEAD`) to commit, for every ref the plan depends on.
  package var tips: [String: String] = [:]
  /// "Merge fix-login into main"
  package var title: String
  /// "Add fix-login's 3 commits to main."
  package var headline: String
  /// The button: "Merge into main".
  package var actionTitle: String
  /// Cropped to the relevant commits. Ones that don't exist yet have ids starting `preview:`, which
  /// must never reach git or the pasteboard.
  package var before: GitGraphData?
  package var after: GitGraphData?
  /// By commit id, for both pictures.
  package var marks: [String: Mark] = [:]
  package var movedBranches: Set<String> = []
  package var hiddenCommits = 0
  package var consequences: [Consequence] = []
  package var warnings: [String] = []
  package var conflicts: Conflicts?
  package var blocker: Blocker?
  /// For the same result, run from `checkout`.
  package var command: String
  /// The target has no commits of its own, so its label could just move forward.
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

/// Valid only while the branch is still where the operation left it.
package struct GitUndo: Equatable, Sendable {
  package enum Kind: Equatable, Sendable {
    /// From `new` back to `old`.
    case moveBranch(String, old: String, new: String)
    /// To the branch (or, when nil, the commit) that was checked out.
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
  /// To select in the graph.
  package var commit: String?
  package var undo: GitUndo?
  /// For `newWorktree`: what the thread using the folder needs.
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
  /// The repository isn't as the plan described it. Nothing ran; plan and ask again.
  case changed
  case failed(String)
}

/// Left unfinished in a checkout by an agent or a terminal.
package struct GitUnfinishedOperation: Equatable, Sendable {
  package var name: String
  package var branch: String?
  package var conflicts: [String]

  package init(name: String, branch: String? = nil, conflicts: [String] = []) {
    self.name = name
    self.branch = branch
    self.conflicts = conflicts
  }
}
