import Foundation

/// A contextual, copy-only git command suggestion paired with a plain-English explanation.
public struct GitCommandSuggestion: Equatable, Sendable, Identifiable {
  public enum Category: String, Equatable, Sendable, CaseIterable {
    case inspect = "Diff & Log"
    case navigate = "Switch & Branch"
    case integrate = "Merge, Rebase & Cherry-Pick"
  }

  public var id: String { "\(category.rawValue):\(command)" }
  public var category: Category
  public var title: String
  public var command: String
  public var explanation: String
  public var isReadOnly: Bool

  public init(
    category: Category,
    title: String,
    command: String,
    explanation: String,
    isReadOnly: Bool
  ) {
    self.category = category
    self.title = title
    self.command = command
    self.explanation = explanation
    self.isReadOnly = isReadOnly
  }
}

/// Generates plain-English explanations and safe copy-only git commands tailored to a selected
/// commit node and the repository's current state.
public enum GitGraphCommands {
  /// Plain-English explanation of where `node` sits in the graph.
  public static func explain(node: GitGraphNode, in graph: GitGraphData) -> String {
    let commit = node.commit
    let main = graph.mainBranch ?? "main"
    let localBranch = commit.refs.first(where: { $0.kind == .local })?.name

    if commit.isHead && graph.isDetachedHead {
      return "HEAD is detached at `\(commit.shortHash)` — you are looking directly at a commit rather than a branch tip. Create a branch here before committing so new commits aren't orphaned."
    }

    if commit.isHead {
      let branchDesc = graph.currentBranch.map { "`\($0)`" } ?? "`\(commit.shortHash)`"
      let location = node.isOnMainSpine
        ? "You are currently here (HEAD → \(branchDesc)) on the `\(main)` spine."
        : "You are currently here (HEAD → \(branchDesc)), on an offshoot branch from `\(main)`."
      if graph.workingTreeDirty > 0 {
        return "\(location) You also have \(graph.workingTreeDirty) uncommitted working-tree change\(graph.workingTreeDirty == 1 ? "" : "s") sitting above this commit."
      }
      return "\(location) Your working tree is clean and matches this snapshot."
    }

    if commit.isMerge {
      if node.isOnMainSpine {
        return "Merge commit on `\(main)` that combines an offshoot branch back into the main line of history. Its first parent stays on `\(main)` while its second parent brings in the branch."
      }
      return "Merge commit with \(commit.parents.count) parents, combining two diverging lines of history into one snapshot."
    }

    if node.isOnMainSpine {
      if let b = localBranch, b == main {
        return "Latest commit on `\(main)` — the main spine of this repository."
      }
      return "Commit on the `\(main)` spine. Branches that fork below or above this point diverge from or build upon this history."
    }

    if let b = localBranch {
      return "Tip of offshoot branch `\(b)`. Its commits stay isolated from `\(main)` until you merge or rebase it."
    }

    if let branch = node.reachableFromBranches.first(where: { $0 != main }) {
      return "Commit on offshoot branch `\(branch)`, separate from the `\(main)` spine."
    }

    return "Historical commit on a diverged branch line."
  }

  /// One-line educational summary of the whole repository state.
  public static func repoOverview(graph: GitGraphData) -> String {
    switch graph.state {
    case .notARepo:
      return "This folder is not initialized as a Git repository yet."
    case .emptyRepo:
      let b = graph.currentBranch ?? "main"
      return "Empty Git repository on unborn branch `\(b)` — no commits have been recorded yet."
    case .error(let msg):
      return msg
    case .loaded:
      let main = graph.mainBranch ?? "main"
      let localCount = graph.branches.filter { !$0.isRemote }.count
      if graph.isDetachedHead {
        let short = graph.headHash.map { String($0.prefix(7)) } ?? "HEAD"
        return "Detached HEAD at `\(short)` · \(localCount) local branch\(localCount == 1 ? "" : "es") · `\(main)` is the spine."
      }
      let cur = graph.currentBranch ?? main
      let dirty = graph.workingTreeDirty > 0
        ? " · \(graph.workingTreeDirty) uncommitted edit\(graph.workingTreeDirty == 1 ? "" : "s")"
        : " · working tree clean"
      return "Checked out `\(cur)` · \(localCount) local branch\(localCount == 1 ? "" : "es") · `\(main)` spine\(dirty)."
    }
  }

  /// Contextual, copy-only command suggestions for the selected node.
  public static func suggestions(
    for node: GitGraphNode,
    in graph: GitGraphData,
    containingBranches: [String]? = nil
  ) -> [GitCommandSuggestion] {
    let commit = node.commit
    let short = safeCommitRef(commit.shortHash)
    let main = graph.mainBranch ?? "main"
    let hasLocalMain = graph.branches.contains { !$0.isRemote && $0.name == main }
    let hasMainInGraph = graph.branches.contains { $0.name == main }
    let qMain = shellQuote(main)
    let current = graph.currentBranch
    let isHead = commit.isHead

    let nonCurrentLocal = commit.refs.first(where: { $0.kind == .local && !$0.isCurrent })?.name
    let anyLocal = commit.refs.first(where: { $0.kind == .local })?.name
    let remoteOnly = commit.refs.first(where: { $0.kind == .remote })?.name

    // Local branch names known in the graph (preserves slash names like `feat/login`).
    let localBranchNames = Set(graph.branches.filter { !$0.isRemote }.map(\.name))
    let remoteBranchNames = Set(graph.branches.filter(\.isRemote).map(\.name))
    let branches = containingBranches ?? node.reachableFromBranches
    let offshootBranch: String? = {
      if let b = anyLocal, b != main { return b }
      if let b = branches.first(where: { $0 != main && localBranchNames.contains($0) }) { return b }
      return branches.first(where: { $0 != main && !remoteBranchNames.contains($0) })
    }()

    var out: [GitCommandSuggestion] = []

    // MARK: 1. Diff & Log

    out.append(GitCommandSuggestion(
      category: .inspect,
      title: "Inspect this commit's patch",
      command: "git show \(short)",
      explanation: "Print this commit's metadata and the exact line-by-line diff it introduced.",
      isReadOnly: true
    ))

    if isHead && graph.workingTreeDirty > 0 {
      out.append(GitCommandSuggestion(
        category: .inspect,
        title: "Diff uncommitted edits",
        command: "git diff",
        explanation: "Show unstaged edits in your working tree compared to the index.",
        isReadOnly: true
      ))
      if graph.stagedCount > 0 {
        out.append(GitCommandSuggestion(
          category: .inspect,
          title: "Diff staged changes",
          command: "git diff --staged",
          explanation: "Preview the exact changes queued for your next commit.",
          isReadOnly: true
        ))
      }
    }

    if !isHead {
      out.append(GitCommandSuggestion(
        category: .inspect,
        title: "Compare with HEAD",
        command: "git diff \(short)..HEAD",
        explanation: "Show every net change between commit `\(short)` and your current HEAD.",
        isReadOnly: true
      ))
    }

    if !node.isOnMainSpine, let mainName = graph.mainBranch, hasMainInGraph {
      let target = offshootBranch ?? short
      let range = "\(shellQuote(mainName))...\(shellQuote(target))"
      let prefix = mainName.hasPrefix("-") ? "-- " : ""
      out.append(GitCommandSuggestion(
        category: .inspect,
        title: "Diff branch since it forked from `\(mainName)`",
        command: "git diff \(prefix)\(range)",
        explanation: "Three-dot diff: shows only what `\(target)` changed since diverging from `\(mainName)`, ignoring newer `\(mainName)` commits.",
        isReadOnly: true
      ))
    } else if node.isOnMainSpine, let cur = current, cur != main {
      out.append(GitCommandSuggestion(
        category: .inspect,
        title: "See what `\(cur)` changed vs `\(short)`",
        command: "git diff \(short)...\(shellQuote(cur))",
        explanation: "Three-dot diff comparing `\(cur)` against its common ancestor with `\(short)`.",
        isReadOnly: true
      ))
    }

    let logTargetName = anyLocal ?? short
    let logArg = refArg(logTargetName)
    out.append(GitCommandSuggestion(
      category: .inspect,
      title: "View commit history in terminal",
      command: "git log --oneline --graph -n 15 \(logArg)",
      explanation: "Print a compact ASCII commit graph leading up to `\(logTargetName)`.",
      isReadOnly: true
    ))

    // MARK: 2. Switch & Branch

    if isHead && graph.isDetachedHead {
      out.append(GitCommandSuggestion(
        category: .navigate,
        title: "Save detached HEAD to a branch",
        command: "git switch -c save-work",
        explanation: "Create and switch to a new branch at this commit so your work stays attached.",
        isReadOnly: false
      ))
    } else if let b = nonCurrentLocal {
      out.append(GitCommandSuggestion(
        category: .navigate,
        title: "Switch to branch `\(b)`",
        command: "git switch \(refArg(b))",
        explanation: "Move HEAD and update your working files to match branch `\(b)`.",
        isReadOnly: false
      ))
    } else if let r = remoteOnly, anyLocal == nil {
      let localName = GitGraph.stripRemotePrefix(r)
      let trackCmd = localName.hasPrefix("-") || r.hasPrefix("-")
        ? "git switch -c \(shellQuote(localName)) --track -- \(shellQuote(r))"
        : "git switch -c \(shellQuote(localName)) --track \(shellQuote(r))"
      out.append(GitCommandSuggestion(
        category: .navigate,
        title: "Track remote branch `\(r)` locally",
        command: trackCmd,
        explanation: "Create local branch `\(localName)` synced to `\(r)` and switch to it.",
        isReadOnly: false
      ))
    } else if !isHead {
      out.append(GitCommandSuggestion(
        category: .navigate,
        title: "Inspect files at `\(short)` (detached HEAD)",
        command: "git checkout --detach \(short)",
        explanation: "Temporarily check out this exact commit without moving any branch pointer.",
        isReadOnly: false
      ))
    }

    out.append(GitCommandSuggestion(
      category: .navigate,
      title: "Start a new branch from here",
      command: "git switch -c my-branch \(short)",
      explanation: "Create a new branch rooted at `\(short)` and switch to it immediately.",
      isReadOnly: false
    ))

    // MARK: 3. Merge, Rebase & Cherry-Pick

    if !node.isOnMainSpine, let b = offshootBranch {
      let bArg = refArg(b)
      if current == main {
        out.append(GitCommandSuggestion(
          category: .integrate,
          title: "Merge `\(b)` into `\(main)`",
          command: "git merge \(bArg)",
          explanation: "Combine `\(b)`'s commits into `\(main)`, preserving branch history if diverged.",
          isReadOnly: false
        ))
      } else if hasLocalMain {
        out.append(GitCommandSuggestion(
          category: .integrate,
          title: "Merge `\(b)` into `\(main)`",
          command: "git switch \(refArg(main)) && git merge \(bArg)",
          explanation: "Switch to `\(main)` and merge `\(b)`'s commits back into the main spine.",
          isReadOnly: false
        ))
      }

      if hasMainInGraph {
        if b == current {
          out.append(GitCommandSuggestion(
            category: .integrate,
            title: "Rebase `\(b)` onto `\(main)`",
            command: "git rebase \(refArg(main))",
            explanation: "Replay `\(b)`'s commits on top of the latest `\(main)` for a straight, linear history.",
            isReadOnly: false
          ))
        } else {
          let rebaseCmd = main.hasPrefix("-") || b.hasPrefix("-")
            ? "git rebase -- \(qMain) \(shellQuote(b))"
            : "git rebase \(qMain) \(shellQuote(b))"
          out.append(GitCommandSuggestion(
            category: .integrate,
            title: "Rebase `\(b)` onto `\(main)`",
            command: rebaseCmd,
            explanation: "Replay `\(b)`'s commits onto the latest `\(main)` so it forks from the tip.",
            isReadOnly: false
          ))
        }
      }
    } else if node.isOnMainSpine, hasMainInGraph, let cur = current, cur != main {
      out.append(GitCommandSuggestion(
        category: .integrate,
        title: "Rebase `\(cur)` onto `\(main)`",
        command: "git rebase \(refArg(main))",
        explanation: "Move your current branch `\(cur)` so its commits sit on top of the latest `\(main)`.",
        isReadOnly: false
      ))
    }

    if !isHead && !commit.isMerge {
      let dest = current.map { "`\($0)`" } ?? "HEAD"
      out.append(GitCommandSuggestion(
        category: .integrate,
        title: "Cherry-pick `\(short)` onto \(dest)",
        command: "git cherry-pick \(short)",
        explanation: "Copy only this single commit's changes as a new commit on \(dest).",
        isReadOnly: false
      ))
    }

    return out
  }

  /// Ensure commit hashes inserted into commands are safe tokens.
  private static func safeCommitRef(_ hash: String) -> String {
    GitGraph.isValidHash(hash) ? hash : shellQuote(hash)
  }

  /// Protect option-like ref names (e.g. `-weird`) with `-- ` while keeping normal commands clean.
  package static func refArg(_ name: String) -> String {
    let quoted = shellQuote(name)
    return name.hasPrefix("-") ? "-- \(quoted)" : quoted
  }

  /// Quote a ref name only when it contains whitespace or shell metacharacters.
  package static func shellQuote(_ value: String) -> String {
    let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-@+"))
    if !value.isEmpty && value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
      return value
    }
    return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
