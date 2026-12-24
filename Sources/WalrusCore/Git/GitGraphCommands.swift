import Foundation

/// A contextual git command suggestion paired with a plain-English explanation.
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

/// Generates plain-English explanations and safe git commands tailored to a selected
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

  /// Contextual command suggestions for the selected node.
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
    /// Only the Diff & Log commands leave the repository as it is.
    func add(_ category: GitCommandSuggestion.Category, _ title: String, _ command: String, _ explanation: String) {
      out.append(GitCommandSuggestion(
        category: category, title: title, command: command, explanation: explanation,
        isReadOnly: category == .inspect))
    }

    // MARK: 1. Diff & Log

    add(.inspect, "Inspect this commit's patch", "git show \(short)",
      "Print this commit's metadata and the exact line-by-line diff it introduced.")

    if isHead && graph.workingTreeDirty > 0 {
      add(.inspect, "Diff uncommitted edits", "git diff",
        "Show unstaged edits in your working tree compared to the index.")
      if graph.stagedCount > 0 {
        add(.inspect, "Diff staged changes", "git diff --staged",
          "Preview the exact changes queued for your next commit.")
      }
    }

    if !isHead {
      add(.inspect, "Compare with HEAD", "git diff \(short)..HEAD",
        "Show every net change between commit `\(short)` and your current HEAD.")
    }

    if !node.isOnMainSpine, let mainName = graph.mainBranch, hasMainInGraph {
      let target = offshootBranch ?? short
      let range = "\(shellQuote(mainName))...\(shellQuote(target))"
      let prefix = mainName.hasPrefix("-") ? "-- " : ""
      add(.inspect, "Diff branch since it forked from `\(mainName)`", "git diff \(prefix)\(range)",
        "Three-dot diff: shows only what `\(target)` changed since diverging from `\(mainName)`, ignoring newer `\(mainName)` commits.")
    } else if node.isOnMainSpine, let cur = current, cur != main {
      add(.inspect, "See what `\(cur)` changed vs `\(short)`", "git diff \(short)...\(shellQuote(cur))",
        "Three-dot diff comparing `\(cur)` against its common ancestor with `\(short)`.")
    }

    let logTargetName = anyLocal ?? short
    let logArg = refArg(logTargetName)
    add(.inspect, "View commit history in terminal", "git log --oneline --graph -n 15 \(logArg)",
      "Print a compact ASCII commit graph leading up to `\(logTargetName)`.")

    // MARK: 2. Switch & Branch

    if isHead && graph.isDetachedHead {
      add(.navigate, "Save detached HEAD to a branch", "git switch -c save-work",
        "Create and switch to a new branch at this commit so your work stays attached.")
    } else if let b = nonCurrentLocal {
      add(.navigate, "Switch to branch `\(b)`", "git switch \(refArg(b))",
        "Move HEAD and update your working files to match branch `\(b)`.")
    } else if let r = remoteOnly, anyLocal == nil {
      let localName = GitGraph.stripRemotePrefix(r)
      let trackCmd = localName.hasPrefix("-") || r.hasPrefix("-")
        ? "git switch -c \(shellQuote(localName)) --track -- \(shellQuote(r))"
        : "git switch -c \(shellQuote(localName)) --track \(shellQuote(r))"
      add(.navigate, "Track remote branch `\(r)` locally", trackCmd,
        "Create local branch `\(localName)` synced to `\(r)` and switch to it.")
    } else if !isHead {
      add(.navigate, "Inspect files at `\(short)` (detached HEAD)", "git checkout --detach \(short)",
        "Temporarily check out this exact commit without moving any branch pointer.")
    }

    add(.navigate, "Start a new branch from here", "git switch -c my-branch \(short)",
      "Create a new branch rooted at `\(short)` and switch to it immediately.")

    // MARK: 3. Merge, Rebase & Cherry-Pick

    if !node.isOnMainSpine, let b = offshootBranch {
      let bArg = refArg(b)
      if current == main {
        add(.integrate, "Merge `\(b)` into `\(main)`", "git merge \(bArg)",
          "Combine `\(b)`'s commits into `\(main)`, preserving branch history if diverged.")
      } else if hasLocalMain {
        add(.integrate, "Merge `\(b)` into `\(main)`", "git switch \(refArg(main)) && git merge \(bArg)",
          "Switch to `\(main)` and merge `\(b)`'s commits into it.")
      }

      if hasMainInGraph {
        if b == current {
          add(.integrate, "Rebase `\(b)` onto `\(main)`", "git rebase \(refArg(main))",
            "Replay `\(b)`'s commits on top of the latest `\(main)` for a straight, linear history.")
        } else {
          let rebaseCmd = main.hasPrefix("-") || b.hasPrefix("-")
            ? "git rebase -- \(qMain) \(shellQuote(b))"
            : "git rebase \(qMain) \(shellQuote(b))"
          add(.integrate, "Rebase `\(b)` onto `\(main)`", rebaseCmd,
            "Replay `\(b)`'s commits onto the latest `\(main)` so it forks from the tip.")
        }
      }
    } else if node.isOnMainSpine, hasMainInGraph, let cur = current, cur != main {
      add(.integrate, "Rebase `\(cur)` onto `\(main)`", "git rebase \(refArg(main))",
        "Move your current branch `\(cur)` so its commits sit on top of the latest `\(main)`.")
    }

    if !isHead && !commit.isMerge {
      let dest = current.map { "`\($0)`" } ?? "HEAD"
      add(.integrate, "Cherry-pick `\(short)` onto \(dest)", "git cherry-pick \(short)",
        "Copy only this single commit's changes as a new commit on \(dest).")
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

/// Something the graph offers to do with a branch or a commit. Every change goes to the
/// review sheet first, so a title ending in "…" never runs anything by itself.
package struct GitGraphAction: Equatable, Sendable, Identifiable {
  package enum Kind: Equatable, Sendable {
    case review(GitOperation)
    /// The branch is open in another folder: show that one instead of switching this one.
    case goTo(path: String)
    /// A linked folder. Whoever handles this knows whether a chat owns it.
    case removeWorktree(path: String)
  }
  package var title: String
  package var symbol: String
  package var kind: Kind
  /// The one most people want here.
  package var primary = false
  package var id: String { title }
}

package enum GitGraphActions {
  /// What can be done with a branch while looking at `graph`'s folder. `branch` is the name as
  /// the graph shows it (`origin/x` for a remote one). Merges and rebases already known to have
  /// nothing to do are left out.
  package static func branch(
    _ branch: GitBranchSummary, in graph: GitGraphData, worktrees: [GitWorktree]
  ) -> [GitGraphAction] {
    allowed(all(branch, in: graph, worktrees: worktrees), in: graph)
  }

  /// Without what would take a chat's own folder off its branch, which is always refused.
  private static func allowed(_ actions: [GitGraphAction], in graph: GitGraphData) -> [GitGraphAction] {
    guard graph.keepsBranch else { return actions }
    return actions.filter {
      switch $0.kind {
      case .review(.switchBranch), .review(.newBranch), .review(.checkoutCommit): false
      default: true
      }
    }
  }

  private static func all(
    _ branch: GitBranchSummary, in graph: GitGraphData, worktrees: [GitWorktree]
  ) -> [GitGraphAction] {
    let name = branch.name
    let here = graph.currentBranch
    let main = localMain(graph)
    var out: [GitGraphAction] = []

    if branch.isRemote {
      let local = GitGraph.stripRemotePrefix(name)
      // With a local branch of that name there is nothing to create: it is offered on its own.
      if !graph.branches.contains(where: { !$0.isRemote && $0.name == local }),
        !graph.allBranches.contains(where: { !$0.isRemote && $0.name == local })
      {
        out.append(review("Check Out \(short(local))…", "arrow.down.to.line", .switchBranch(.init(name, remote: true))))
      }
      if let here {
        out.append(merge(.init(name, remote: true), into: here, main: main))
      }
      return out + new(from: branch, worktrees: worktrees)
    }

    let folder = worktrees.first { $0.branch == name && !$0.isPrunable }
    let isHere = name == here
    let toFolder: GitGraphAction? = isHere ? nil : folder.map {
      GitGraphAction(title: "Go to Folder", symbol: "folder", kind: .goTo(path: $0.path))
    } ?? review("Switch to \(short(name))…", "arrow.left.arrow.right", .switchBranch(.init(name)))
    let isMain = name == main
    let ahead = branch.aheadOfMain != 0
    let behind = branch.behindMain != 0

    if isMain {
      if let here, !isHere {
        // This folder's branch is the one that changes, so its own counts decide.
        // Narrowed to another branch, the graph doesn't have them, so it can't say.
        let mine = graph.branches.first { !$0.isRemote && $0.name == here }
        if let mine, mine.behindMain != 0 {
          out.append(GitGraphAction(
            title: "Update \(short(here)) from \(short(name))…", symbol: "arrow.triangle.merge",
            kind: .review(.merge(.init(name), into: here, fastForward: true)), primary: true))
          out.append(rebase(here, onto: name))
        }
      }
      if let toFolder { out.append(toFolder) }
    } else if isHere {
      if let main {
        if ahead { out.append(merge(.init(name), into: main, main: main, primary: true)) }
        if behind { out.append(rebase(name, onto: main)) }
      }
    } else if let here, here != main {
      out.append(merge(.init(name), into: here, main: main, primary: true))
      if let toFolder { out.append(toFolder) }
      out.append(rebase(here, onto: name))
      if let main, ahead { out.append(merge(.init(name), into: main, main: main)) }
      if let main, behind { out.append(rebase(name, onto: main)) }
    } else {
      if let main, ahead { out.append(merge(.init(name), into: main, main: main, primary: true)) }
      if let toFolder { out.append(toFolder) }
      if let main, behind { out.append(rebase(name, onto: main)) }
    }
    out += new(from: branch, worktrees: worktrees)
    // The first one listed is the repository's own folder, which can't be removed.
    if let folder, folder.path != worktrees.first?.path {
      out.append(GitGraphAction(title: "Remove Worktree…", symbol: "trash", kind: .removeWorktree(path: folder.path)))
    }
    return out
  }

  /// Fills in how far each branch is from main when the loaded commits are too few to count it.
  /// Reads git, so call it off the main thread. A git older than 2.41 leaves the counts out.
  package static func countingBranches(_ graph: GitGraphData, cwd: String) -> GitGraphData {
    guard graph.wasTruncated, let main = graph.mainBranch else { return graph }
    let ref = localMain(graph) != nil || !main.contains("/") ? "refs/heads/" + main : "refs/remotes/" + main
    let result = Shell.run([
      "git", "--no-optional-locks", "-C", cwd, "for-each-ref", "--format=%(refname)%00%(ahead-behind:\(ref))",
      "refs/heads/", "refs/remotes/",
    ])
    guard result.ok else { return graph }
    var counts: [String: (Int, Int)] = [:]
    for line in result.stdout.split(separator: "\n") {
      let columns = line.split(separator: "\0")
      let pair = columns.last?.split(separator: " ").compactMap { Int($0) } ?? []
      if columns.count == 2, pair.count == 2 { counts[String(columns[0])] = (pair[0], pair[1]) }
    }
    var graph = graph
    for i in graph.branches.indices where !graph.branches[i].isMain {
      let branch = graph.branches[i]
      if let found = counts[(branch.isRemote ? "refs/remotes/" : "refs/heads/") + branch.name] {
        (graph.branches[i].aheadOfMain, graph.branches[i].behindMain) = found
      }
    }
    return graph
  }

  package static func commit(_ commit: GitGraphCommit, in graph: GitGraphData) -> [GitGraphAction] {
    var out = [
      review("New Branch Here…", "arrow.triangle.branch", .newBranch(name: "", start: commit.hash)),
      review("New Worktree Here…", "square.stack.3d.up", .newWorktree(branch: "", start: commit.hash)),
    ]
    if !(commit.isHead && graph.isDetachedHead) {
      out.append(review("Check Out This Commit…", "eye", .checkoutCommit(commit.hash)))
    }
    return allowed(out, in: graph)
  }

  /// Merging and rebasing need a branch that can move; a main branch only on the remote can't.
  private static func localMain(_ graph: GitGraphData) -> String? {
    graph.mainBranch.flatMap { main in
      graph.branches.contains { !$0.isRemote && $0.name == main } ? main : nil
    }
  }

  private static func review(_ title: String, _ symbol: String, _ operation: GitOperation) -> GitGraphAction {
    GitGraphAction(title: title, symbol: symbol, kind: .review(operation))
  }

  /// Merging into main keeps a merge commit unless asked otherwise; elsewhere the label just moves
  /// when it can.
  private static func merge(
    _ source: GitBranchName, into target: String, main: String?, primary: Bool = false
  ) -> GitGraphAction {
    return GitGraphAction(
      title: "Merge \(short(source.name)) into \(short(target))…", symbol: "arrow.triangle.merge",
      kind: .review(.merge(source, into: target, fastForward: target != main)), primary: primary)
  }

  private static func rebase(_ branch: String, onto target: String) -> GitGraphAction {
    review("Rebase \(short(branch)) onto \(short(target))…", "arrow.up.and.line.horizontal.and.arrow.down",
           .rebase(branch, onto: .init(target)))
  }

  /// A branch that isn't open anywhere can go in its own folder as it is. Git allows a branch in
  /// one folder only, so from any other the worktree starts a new one.
  private static func new(from branch: GitBranchSummary, worktrees: [GitWorktree]) -> [GitGraphAction] {
    let free = !branch.isRemote && !worktrees.contains { $0.branch == branch.name }
    return [
      review("New Branch…", "arrow.triangle.branch", .newBranch(name: "", start: branch.tipHash)),
      review("New Worktree…", "square.stack.3d.up",
             free ? .newWorktree(branch: branch.name, start: nil) : .newWorktree(branch: "", start: branch.tipHash)),
    ]
  }

  /// Menus and buttons are one line. Both ends of a branch name matter, so the middle goes.
  private static func short(_ name: String) -> String {
    guard name.count > 30 else { return name }
    return name.prefix(15) + "…" + name.suffix(14)
  }
}
