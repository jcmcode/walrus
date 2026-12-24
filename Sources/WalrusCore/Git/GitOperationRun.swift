import CryptoKit
import Foundation

// Runs what `GitOperationPlan` described, and takes it back. The plan was confirmed a while
// ago and agents work in the same repository, so nothing here trusts it: the plan is made again
// under the checkout's lock, and everything that would lose work is then checked once more.
extension Git {
  /// `repo` and `root` place a new worktree like New Thread does (the project's folder and
  /// `config.worktreeRoot`).
  /// `projects` are the folders open in Walrus: none of them may lose its folder to a checkout.
  package static func runOperation(_ plan: GitOperationPlan, repo: String, root: String, projects: [String] = [])
    -> Result<GitOperationResult, GitOperationFailure>
  {
    runOperation(plan, repo: repo, root: root, projects: projects, replan: {
      planOperation($0.operation, cwd: $0.checkout, repo: repo, worktreeRoot: root)
    })
  }

  /// `runOperation`, planning again through `replan`.
  package static func runOperation(
    _ plan: GitOperationPlan, repo: String, root: String, projects: [String] = [], replan: (GitOperationPlan) -> GitOperationPlan
  ) -> Result<GitOperationResult, GitOperationFailure> {
    do {
      // The folder whose files change. A removal is about the folder it removes, not the one
      // it was asked from, and never waits: whatever is running there still needs the folder.
      var folder = plan.checkout, removing = false
      if case .removeWorktree(let path) = plan.operation { (folder, removing) = (path, true) }
      guard let gitDir = absoluteGitDir(folder) else { throw GitOperationFailure.changed }
      let lock = try lockCheckout(gitDir, wait: !removing)
      defer { close(lock) }

      guard replan(plan) == plan else { throw GitOperationFailure.changed }
      if let blocker = plan.blocker { throw GitError(blocker.message) }
      if let conflicts = plan.conflicts { throw GitError(conflictMessage(conflicts.paths)) }
      return .success(try run(OperationState(plan, gitDir: gitDir), repo: repo, root: root, projects: projects))
    } catch let failure as GitOperationFailure {
      return .failure(failure)
    } catch {
      return .failure(.failed((error as? GitError)?.message ?? error.localizedDescription))
    }
  }

  /// The repository just before running, proven to be the one the plan describes.
  private struct OperationState {
    let plan: GitOperationPlan
    let shown: Checkouts
    let gitDir: String
    /// The top of the plan's checkout.
    var top: String { shown.current.path }
    /// The commit checked out in it, nil before the first commit.
    let head: String?

    init(_ plan: GitOperationPlan, gitDir: String) throws {
      // Read before the tips are compared: `GitCheckout` compares these again itself.
      guard let shown = try? checkouts(plan.checkout), shown.current.branch == plan.branch,
        plan.tips.allSatisfy({ commitID(plan.checkout, $0.key) == $0.value })
      else { throw GitOperationFailure.changed }
      self.plan = plan
      self.shown = shown
      self.gitDir = gitDir
      head = commitID(plan.checkout, "HEAD")
    }

    /// The commit the plan showed for `ref`. Everything runs from these: a name could move, or
    /// mean a tag.
    func tip(_ ref: String) throws -> String {
      guard let tip = plan.tips[ref] else { throw GitError("Couldn't verify which commit \(ref) was reviewed at.") }
      return tip
    }
  }

  private static func run(
    _ state: OperationState, repo: String, root: String, projects: [String]
  ) throws -> GitOperationResult {
    let folders = projects + [repo]
    switch state.plan.operation {
    case .switchBranch(let name):
      let tip = try state.tip(name.fullRef)
      guard let branch = state.shown.branches.first(where: { $0.name == name.name && $0.remote == name.remote }) else {
        throw GitError(
          name.remote ? "This repository already has a local branch for \(name.name). Switch to that one." : "\(name.name) no longer exists.")
      }
      return try moveHead(state, to: tip, branch: branch.localName, keeping: folders, message: "Switched to \(branch.localName).") {
        try switchBranch(state.top, to: branch, reviewed: state.shown)
      }
    case .checkoutCommit(let id):
      let commit = try fullCommit(state.top, id)
      return try moveHead(state, to: commit, branch: nil, keeping: folders, message: "Looking at \(commit.prefix(7)) without a branch.") {
        try checkoutDetached(state.top, at: commit, reviewed: state.shown)
      }
    case .newBranch(let name, let start):
      let commit = try fullCommit(state.top, start)
      return try moveHead(state, to: commit, branch: name, keeping: folders, message: "Created \(name) at \(commit.prefix(7)).") {
        try createBranch(state.top, named: name, start: commit, reviewed: state.shown)
      }
    case .newWorktree(let branch, let start):
      return try openWorktree(state, branch: branch, start: start, repo: repo, root: root)
    case .removeWorktree(let path):
      return try removeFolder(state, path: path)
    case .merge(let source, let target, let fastForward):
      return try merge(state, source: source, target: target, fastForward: fastForward)
    case .rebase(let branch, let onto):
      return try rebase(state, branch: branch, onto: onto)
    }
  }

  // MARK: Checking out

  /// Runs `perform`, which points this checkout's HEAD at `commit` on `branch` (nil: detached).
  private static func moveHead(
    _ state: OperationState, to commit: String, branch: String?, keeping folders: [String], message: String,
    perform: () throws -> Void
  ) throws -> GitOperationResult {
    // A project may be a subfolder of the checkout, which the other commit might not have.
    for folder in folders where inCheckout(folder, root: state.top) {
      try requireProjectFolder(folder, root: state.top, at: commit, named: branch ?? String(commit.prefix(7)))
    }
    if state.plan.branch == nil, let head = state.head, onlyHere(state.top, head), !contains(state.top, commit, ancestor: head) {
      throw GitError(unbranchedMessage(head))
    }
    let note = try state.head.map { try UndoNote(state.top, keeping: $0) }
    do { try perform() } catch {
      note?.restore()
      throw error
    }
    guard checkedOutBranch(state.top) == branch, commitID(state.top, "HEAD") == commit else {
      throw GitError("The checkout ran, but this folder isn't at \(branch ?? String(commit.prefix(7))). Run `git status` in \(shownPath(state.top)).")
    }
    let undo = state.head.map {
      GitUndo(checkout: state.top, kind: .switchBack(branch: state.plan.branch, commit: $0), title: "Switch Back")
    }
    return GitOperationResult(message: message, commit: commit, undo: undo)
  }

  /// True when no branch or tag has `commit`, so leaving it would leave it to be deleted.
  private static func onlyHere(_ cwd: String, _ commit: String) -> Bool {
    let refs = g(cwd, ["for-each-ref", "--count=1", "--contains", commit, "refs/heads", "refs/remotes", "refs/tags"], timeout: 120)
    return !refs.ok || refs.stdout.isEmpty
  }

  private static func unbranchedMessage(_ commit: String) -> String {
    "The commits here (\(commit.prefix(7))) belong to no branch and would be lost. Create a branch first to keep them."
  }

  /// `id` as a commit, only when it is a complete ID: a shorter one, a name or the placeholder
  /// of a commit that doesn't exist yet is refused.
  private static func fullCommit(_ cwd: String, _ id: String) throws(GitError) -> String {
    guard id.count == 40 || id.count == 64, id.allSatisfy(\.isHexDigit), commitID(cwd, id) == id else {
      throw GitError("Couldn't find the commit \(id.prefix(12)).")
    }
    return id
  }

  // MARK: Folders

  private static func openWorktree(
    _ state: OperationState, branch: String, start: String?, repo: String, root: String
  ) throws -> GitOperationResult {
    let commit: String, existing: Branch?
    if let start {
      (commit, existing) = (try fullCommit(state.top, start), nil)
    } else {
      commit = try state.tip("refs/heads/" + branch)
      existing = state.shown.branches.first { !$0.remote && $0.name == branch }
      guard existing != nil else { throw GitOperationFailure.changed }
    }
    let made = try newWorktree(
      state.top, repo: repo, root: root, name: branch, existing: existing, start: start, reviewed: state.shown)
    var result = GitOperationResult(message: "Opened \(branch) in \(shownPath(made.path)).", commit: commit)
    result.worktree = made
    if checkedOutBranch(made.path) != branch || commitID(made.path, "HEAD") != commit {
      result.warning = "The new folder isn't at the commit you reviewed. Check it before working there."
    }
    return result
  }

  private static func removeFolder(_ state: OperationState, path: String) throws -> GitOperationResult {
    let target = realPath(path)
    // `Checkouts` leaves out a bare main repository, so ask for the whole list.
    let trees = worktrees(state.top)
    guard trees.first.map({ realPath($0.path) }) != target else {
      throw GitError("This is the repository's main folder. It can't be removed.")
    }
    guard let tree = trees.dropFirst().first(where: { realPath($0.path) == target }) else {
      throw GitOperationFailure.changed
    }
    if operationInProgress(target) { throw GitError(unfinishedMessage(target)) }
    let recovery = try removeWorktreeSaving(path: target, keepNotes: true, checkoutLocked: true).get().recoveryBranch
    var message = "Removed \(shownPath(target))."
    if let branch = tree.branch { message += " \(branch) is kept." }
    if let recovery {
      message += tree.isDetached
        ? " Its commit and any uncommitted work are on \(recovery)." : " Uncommitted work is saved on \(recovery)."
    }
    return GitOperationResult(message: message)
  }

  // MARK: Merge and rebase

  private static func unfinishedMessage(_ folder: String) -> String {
    "A merge, rebase or similar is unfinished in \(shownPath(folder)). Finish or abort it first."
  }

  private static func conflictMessage(_ paths: [String]) -> String {
    "This would conflict in \(firstFew(paths)), so nothing was changed."
  }

  private static func inTheWayMessage(_ paths: [String]) -> String {
    "This would overwrite files Git doesn't track (\(firstFew(paths))). Move them out of the way first."
  }

  /// What must hold in the folder before its branch is moved. Returns the branch's commit.
  private static func readyToMove(_ state: OperationState, branch: String) throws -> String {
    let old = try state.tip("HEAD")
    guard state.shown.current.branch == branch, state.head == old, commitID(state.top, "refs/heads/" + branch) == old else {
      throw GitOperationFailure.changed
    }
    if operationInProgress(state.top) { throw GitError(unfinishedMessage(state.top)) }
    if let other = state.shown.trees.first(where: { $0.branch == branch && $0.path != state.top }) {
      throw GitError("\(branch) is also open in \(shownPath(other.path)). Its files there would no longer match.")
    }
    if hasTrackedChanges(state.top) {
      throw GitError("\(branch) has uncommitted edits. Commit or discard them first.")
    }
    let hidden = try hiddenEdits(state.top)
    if !hidden.isEmpty { throw GitError(hiddenEditsMessage(hidden)) }
    return old
  }

  private static func refuseObstacles(_ cwd: String, head: String, trees: [String]) throws {
    for tree in trees {
      let blocked = try untrackedPathsInTheWay(cwd, head: head, result: tree).get()
      if !blocked.isEmpty { throw GitError(inTheWayMessage(blocked)) }
    }
  }

  /// True while `branch` is checked out at `commit`, nothing is unfinished and no tracked file differs.
  private static func isSettled(_ cwd: String, branch: String, at commit: String) -> Bool {
    checkedOutBranch(cwd) == branch && commitID(cwd, "HEAD") == commit && !operationInProgress(cwd)
      && !hasTrackedChanges(cwd, submodules: false)
  }

  /// `branch` went from `old` to `new`. The undo is left out when it would be refused from the start.
  private static func moved(
    _ state: OperationState, branch: String, old: String, new: String, message: String, undoTitle: String, warning: String?
  ) -> GitOperationResult {
    let undo = GitUndo(checkout: state.top, kind: .moveBranch(branch, old: old, new: new), title: undoTitle)
    var result = GitOperationResult(message: message, commit: new, undo: undoBlocker(undo) == nil ? undo : nil)
    result.warning = warning
    return result
  }

  private static func merge(
    _ state: OperationState, source: GitBranchName, target: String, fastForward: Bool
  ) throws -> GitOperationResult {
    let old = try readyToMove(state, branch: target)
    let incoming = try state.tip(source.fullRef)
    if contains(state.top, old, ancestor: incoming) {
      throw GitError("Already up to date. \(target) has everything in \(source.name).")
    }
    let message = "Merged \(source.name) into \(target). Not pushed."
    func done(_ new: String, warning: String? = nil) -> GitOperationResult {
      moved(state, branch: target, old: old, new: new, message: message, undoTitle: "Undo Merge", warning: warning)
    }

    if fastForward {
      guard contains(state.top, incoming, ancestor: old) else {
        throw GitError("\(target) has commits of its own, so it can't simply move forward to \(source.name).")
      }
      try refuseObstacles(state.top, head: old, trees: [incoming + "^{tree}"])
      let note = try UndoNote(state.top, keeping: old)
      // `branch.<name>.mergeOptions` can hold a strategy or `--squash`, which would make this
      // something other than a fast-forward. Set in the environment, where a branch name
      // containing `=` is no problem.
      let r = operate(
        state.top,
        ["merge", "--ff-only", "--commit", "--no-squash", "--no-autostash", "--no-overwrite-ignore", "--quiet", incoming],
        env: [
          "GIT_REFLOG_ACTION": "merge " + source.name, "GIT_CONFIG_COUNT": "1",
          "GIT_CONFIG_KEY_0": "branch.\(target).mergeOptions", "GIT_CONFIG_VALUE_0": "--ff-only",
        ])
      if checkedOutBranch(state.top) == target, commitID(state.top, "HEAD") == incoming {
        return done(
          incoming,
          warning: isSettled(state.top, branch: target, at: incoming)
            ? nil : "The files in \(shownPath(state.top)) don't all match the merge. Run `git status` there.")
      }
      if checkedOutBranch(state.top) == target, let now = commitID(state.top, "HEAD"),
        contains(state.top, now, ancestor: incoming)
      {
        return movedOn(target, message: message)
      }
      if isSettled(state.top, branch: target, at: old) {
        note.restore()
        throw GitError("Git couldn't merge, so nothing was changed. \(reason(r))")
      }
      throw GitError(leftMessage(state.top, branch: target, old: old, "The merge failed", r))
    }

    let note = try UndoNote(state.top, keeping: old)
    let merged = mergeIntoBaseLocked(
      mainRepo: state.top, gitDir: state.gitDir, source: source, base: target, confirmed: incoming, confirmedBase: old)
    var warning: String?
    if case .failure(let failure) = merged {
      if !failure.landed {
        if failure.nothingChanged { note.restore() }
        if failure.sourceMoved || failure.baseMoved { throw GitOperationFailure.changed }
        throw GitError(failure.message)
      }
      warning = failure.message
    }
    guard let new = commitID(state.top, "refs/heads/" + target), commitID(state.top, new + "^1") == old,
      commitID(state.top, new + "^2") == incoming
    else {
      // It landed, and then something moved the branch on. There is no single step to undo.
      return movedOn(target, message: message, warning: warning)
    }
    return done(new, warning: warning)
  }

  /// A merge that landed, after which a hook or an agent committed on top.
  private static func movedOn(_ branch: String, message: String, warning: String? = nil) -> GitOperationResult {
    var result = GitOperationResult(message: message)
    result.warning = warning ?? "\(branch) moved again right after the merge, so there is no undo. Check its history."
    return result
  }

  private static func rebase(_ state: OperationState, branch: String, onto: GitBranchName) throws -> GitOperationResult {
    let old = try readyToMove(state, branch: branch)
    let base = try state.tip(onto.fullRef)
    if contains(state.top, old, ancestor: base) {
      throw GitError("Already up to date. \(branch) has everything in \(onto.name).")
    }
    let merges = try checked(g(state.top, ["rev-list", "--count", "--merges", "\(base)..\(old)"], timeout: 120))
    guard merges == "0" else { throw GitError("\(branch) contains merge commits, which a rebase would flatten.") }
    let trees = try rebasedTrees(state.top, onto: base, tip: old)
    // Git replaces ignored files without asking, also with one that only some step in
    // the middle has.
    try refuseObstacles(state.top, head: old, trees: trees)

    let note = try UndoNote(state.top, keeping: old)
    let r = operate(
      state.top,
      ["-c", "rerere.autoUpdate=false", "rebase", "--merge", "--no-rebase-merges", "--no-autosquash", "--no-autostash",
        "--no-update-refs", "--no-fork-point", base],
      env: ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"])

    // Not the exit status: a timeout can hit after the branch moved, during the last hook.
    if checkedOutBranch(state.top) == branch, !operationInProgress(state.top), let new = commitID(state.top, "HEAD"),
      new != old, contains(state.top, new, ancestor: base)
    {
      let message = "Rebased \(branch) onto \(onto.name). Not pushed."
      // A commit made between the last check and Git's start was rebased too, and going back
      // to `old` would drop it.
      if let from = commitID(state.top, "refs/heads/\(branch)@{1}"), from != old {
        var result = GitOperationResult(message: message, commit: new)
        result.warning = "\(branch) got a new commit just before the rebase. It was rebased too, so there is no undo."
        return result
      }
      let warning = treeID(state.top, new) != trees.last
        ? "The result differs from what was shown. Check it, or undo the rebase."
        : hasTrackedChanges(state.top, submodules: false)
          ? "The files in \(shownPath(state.top)) don't all match the rebase. Run `git status` there." : nil
      return moved(
        state, branch: branch, old: old, new: new, message: message, undoTitle: "Undo Rebase", warning: warning)
    }
    // Only this rebase is aborted, never one an agent started a moment before it.
    if startedRebase(state.gitDir, branch: branch, old: old, onto: base) {
      if let edits = editsSinceStop(state.top, old: old, trees: trees) {
        throw GitError(
          "The rebase stopped, and \(edits) while it ran. Putting \(branch) back would delete that, so the rebase was left unfinished in \(shownPath(state.top)). Save what you need elsewhere, then run `git rebase --abort` there. \(branch) itself is still at \(old.prefix(7)). \(reason(r))")
      }
      _ = operate(state.top, ["rebase", "--abort"])
    }
    if isSettled(state.top, branch: branch, at: old) {
      note.restore()
      throw GitError("The rebase stopped, so \(branch) was put back as it was. \(reason(r))")
    }
    throw GitError(leftMessage(state.top, branch: branch, old: old, "The rebase stopped", r))
  }

  /// What `git rebase --abort`, which resets every file, would destroy in the stopped rebase:
  /// "a.txt was edited". Files with conflict markers are the rebase's own.
  private static func editsSinceStop(_ cwd: String, old: String, trees: [String]) -> String? {
    let names = ["diff", "--name-only", "--no-relative", "--no-ext-diff", "--ignore-submodules=all", "-z"]
    let all = g(cwd, names), unmerged = g(cwd, names + ["--diff-filter=U"])
    guard all.ok, unmerged.ok, let hidden = try? hiddenEdits(cwd),
      case .success(let blocked) = untrackedPathsInTheWay(cwd, head: "HEAD", result: old)
    else { return "its files couldn't be checked for edits made" }
    let conflicts = Set(unmerged.stdout.split(separator: "\0"))
    let edited = Set(all.stdout.split(separator: "\0")).subtracting(conflicts).map(String.init) + hidden + blocked
    if !edited.isEmpty { return "\(firstFew(Set(edited).sorted())) \(Set(edited).count == 1 ? "was" : "were") edited" }
    // Between commits the index holds one of the steps, unless someone staged something.
    if conflicts.isEmpty {
      guard let staged = stagedTree(cwd) else { return "its files couldn't be checked for edits made" }
      if !trees.contains(staged) { return "something was staged" }
    } else {
      // Stopped on a conflict, the index holds what merging that one commit gives. Any other
      // file in it that differs from that was staged by someone else.
      guard let head = commitID(cwd, "HEAD"), let pick = commitID(cwd, "REBASE_HEAD"),
        let parent = commitID(cwd, "REBASE_HEAD^1"),
        case .success(let step) = prospectiveMerge(cwd, onto: head, incoming: pick, mergeBase: parent)
      else { return "its files couldn't be checked for edits made" }
      let staged = g(cwd, ["diff", "--cached", "--name-only", "--no-relative", "--no-ext-diff", "--no-renames", "-z", step.tree, "--"])
      guard staged.ok else { return "its files couldn't be checked for edits made" }
      let others = Set(staged.stdout.split(separator: "\0")).subtracting(conflicts).map(String.init).sorted()
      if !others.isEmpty { return "\(firstFew(others)) \(others.count == 1 ? "was" : "were") staged" }
    }
    return nil
  }

  /// The files after each step of the rebase, starting with `base`'s own. Refuses a conflict.
  private static func rebasedTrees(_ cwd: String, onto base: String, tip: String) throws -> [String] {
    guard var tree = treeID(cwd, base) else { throw GitError("Couldn't read the commit to rebase onto.") }
    var trees = [tree]
    let commits = try checked(g(
      cwd, ["rev-list", "--reverse", "--topo-order", "--no-merges", "--cherry-pick", "--right-only", "\(base)...\(tip)"],
      timeout: 120))
    for commit in commits.split(separator: "\n").map(String.init) {
      let parent = try commitID(cwd, commit + "^1") ?? checked(g(cwd, ["hash-object", "-t", "tree", "/dev/null"]))
      guard case .success(let step) = prospectiveMerge(cwd, onto: tree, incoming: commit, mergeBase: parent) else {
        throw GitError("Git couldn't check this rebase in advance, so it wasn't started.")
      }
      if !step.conflicts.isEmpty { throw GitError(conflictMessage(step.conflicts)) }
      if step.tree != tree { trees.append(step.tree) }
      tree = step.tree
    }
    return trees
  }

  private static func treeID(_ cwd: String, _ commit: String) -> String? {
    output(g(cwd, ["rev-parse", "--verify", "--quiet", commit + "^{tree}"]))
  }

  /// True when the unfinished rebase in `gitDir` is the one of `branch` from `old` onto `onto`.
  private static func startedRebase(_ gitDir: String, branch: String, old: String, onto: String) -> Bool {
    func note(_ name: String) -> String? {
      (try? String(contentsOfFile: gitDir + "/rebase-merge/" + name, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return note("head-name") == "refs/heads/" + branch && note("orig-head") == old && note("onto") == onto
  }

  /// Git with the user's hooks and settings, for a command that changes the checkout. It gets
  /// longer than `g` allows: a hook can run a whole test suite.
  private static func operate(_ cwd: String, _ args: [String], env extra: [String: String] = [:]) -> Shell.Result {
    Shell.runBytes(
      ["git", "-C", cwd, "-c", "core.quotePath=false"] + args, timeout: 600,
      env: Shell.gitEnvironment().merging(extra) { $1 }
    ).result
  }

  /// What Git (or a hook) said, without the progress and the advice to run commands that no
  /// longer apply.
  private static func reason(_ r: Shell.Result) -> String {
    if r.status == 124 { return "It took too long." }
    let lines = (r.stderr + "\n" + r.stdout).split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && !$0.hasPrefix("hint:") && !$0.hasPrefix("Rebasing (") }
    return lines.prefix(4).joined(separator: "\n")
  }

  /// For a failure that couldn't be cleaned up: where things are, and where the old commits are.
  private static func leftMessage(_ cwd: String, branch: String, old: String, _ what: String, _ r: Shell.Result) -> String {
    let at = commitID(cwd, "refs/heads/" + branch).map { String($0.prefix(7)) } ?? "an unknown commit"
    return "\(what), and \(shownPath(cwd)) couldn't be put back as it was. \(branch) is at \(at); before this it was at \(old.prefix(7)), which is kept. Run `git status` there. \(reason(r))"
  }

  // MARK: Undo

  /// Keeps the commit an operation leaves behind from being garbage collected while it can
  /// still be undone. One per checkout, like the undo.
  private struct UndoNote {
    let cwd: String
    let ref: String
    let previous: String?

    init(_ cwd: String, keeping commit: String) throws(GitError) {
      self.cwd = cwd
      ref = undoRef(cwd)
      previous = commitID(cwd, ref)
      _ = try checked(g(cwd, ["update-ref", ref, commit]))
    }

    /// The operation changed nothing, so the one before it can still be undone.
    func restore() {
      _ = g(cwd, ["update-ref"] + (previous.map { [ref, $0] } ?? ["-d", ref]))
    }
  }

  /// Named for the folder: worktrees share their refs.
  package static func undoRef(_ checkout: String) -> String {
    let digest = SHA256.hash(data: Data(checkoutKey(checkout).utf8))
    return "refs/walrus/undo/" + digest.prefix(10).map { String(format: "%02x", $0) }.joined()
  }

  /// Why `undoOperation` would refuse now, or nil. Reads only.
  package static func undoBlocker(_ undo: GitUndo) -> String? {
    let cwd = undo.checkout
    guard let shown = try? checkouts(cwd), shown.current.path == realPath(cwd) else {
      return "\(shownPath(cwd)) is no longer a folder of this repository."
    }
    if operationInProgress(cwd) { return unfinishedMessage(cwd) }
    guard let head = commitID(cwd, "HEAD") else { return "Couldn't read the commit checked out in \(shownPath(cwd))." }
    switch undo.kind {
    case .moveBranch(let branch, let old, let new):
      guard shown.current.branch == branch else { return "\(branch) is no longer checked out in \(shownPath(cwd))." }
      guard head == new else { return "\(branch) has moved since, so this can't be undone safely." }
      guard commitID(cwd, old) == old else { return "The commit \(branch) was at (\(old.prefix(7))) no longer exists." }
      if let other = shown.trees.first(where: { $0.branch == branch && $0.path != shown.current.path }) {
        return "\(branch) is also open in \(shownPath(other.path)). Its files there would no longer match."
      }
      let published = g(cwd, ["for-each-ref", "--count=1", "--format=%(refname:strip=2)", "--contains", new, "refs/remotes"], timeout: 120)
      guard published.ok else { return "Couldn't check whether this was pushed." }
      if let remote = output(published) { return "This is already on \(remote), so undoing it here would leave the two apart." }
      let staged = g(cwd, ["diff", "--cached", "--quiet", "--no-ext-diff", "HEAD"])
      guard staged.ok else {
        return staged.status == 1 ? "\(branch) has staged changes. Commit or unstage them first." : "Couldn't read the staged changes."
      }
      return overwritten(cwd, from: new, to: old, staged: false)
    case .switchBack(let branch, let commit):
      if shown.current.branch == nil, onlyHere(cwd, head) { return unbranchedMessage(head) }
      guard let branch else {
        guard commitID(cwd, commit) == commit else { return "The commit \(commit.prefix(7)) no longer exists." }
        return overwritten(cwd, from: head, to: commit, staged: true)
      }
      if shown.current.branch == branch { return "\(branch) is already checked out here." }
      guard let target = shown.branches.first(where: { !$0.remote && $0.name == branch }) else {
        return "\(branch) no longer exists."
      }
      if let other = shown.trees.first(where: { $0.branch == branch }) {
        return "\(branch) is now open in \(shownPath(other.path))."
      }
      return overwritten(cwd, from: head, to: target.tip, staged: true)
    }
  }

  /// True for a submodule checked out at the commit one of `commits` has for it. Moving the
  /// branch doesn't touch its files, so it only looks edited.
  static func submoduleIsAt(_ top: String, _ path: String, oneOf commits: [String]) -> Bool {
    let folder = top + "/" + path
    guard topLevel(folder).map(realPath) == realPath(folder), let head = commitID(folder, "HEAD") else { return false }
    return commits.contains { g(top, ["--literal-pathspecs", "ls-tree", $0, "--", path]).stdout.hasPrefix("160000 commit \(head)\t") }
  }

  /// Why going from one commit to the other would lose something in the folder: an edit to a
  /// file that differs between them, or an untracked or ignored file where one would be written.
  private static func overwritten(_ cwd: String, from: String, to: String, staged: Bool) -> String? {
    let names = ["diff", "--name-only", "--no-relative", "--no-renames", "--no-ext-diff", "-z"]
    var edited: Set<Substring> = []
    let differing = g(cwd, names + [from, to])
    for args in [names] + (staged ? [names + ["--cached", "HEAD"]] : []) {
      let r = g(cwd, args)
      guard r.ok, differing.ok else { return "Couldn't read the changes in \(shownPath(cwd))." }
      edited.formUnion(r.stdout.split(separator: "\0"))
    }
    let lost = differing.stdout.split(separator: "\0").filter(edited.contains).map(String.init)
      .filter { !submoduleIsAt(cwd, $0, oneOf: [from, to]) }
    if !lost.isEmpty { return "Your uncommitted edits to \(firstFew(lost)) are in the way. Commit or discard them first." }
    switch untrackedPathsInTheWay(cwd, head: from, result: to + "^{tree}") {
    case .failure(let error): return error.message
    case .success(let blocked): return blocked.isEmpty ? nil : inTheWayMessage(blocked)
    }
  }

  package static func undoOperation(_ undo: GitUndo) -> Result<Void, GitError> {
    do throws(GitError) {
      let cwd = undo.checkout
      guard let gitDir = absoluteGitDir(cwd) else { throw GitError("\(shownPath(cwd)) is no longer a folder of this repository.") }
      let lock = try lockCheckout(gitDir)
      defer { close(lock) }
      if let blocker = undoBlocker(undo) { throw GitError(blocker) }
      let kept: String
      switch undo.kind {
      case .moveBranch(let branch, let old, let new):
        kept = old
        // `--keep` refuses to touch a file with edits. It moves whatever is checked out,
        // so what it moved is looked at afterwards.
        let r = operate(cwd, ["reset", "--keep", "--no-recurse-submodules", "--quiet", old])
        guard r.ok, checkedOutBranch(cwd) == branch, commitID(cwd, "HEAD") == old else {
          let same = checkedOutBranch(cwd) == branch && commitID(cwd, "HEAD") == new
          throw GitError("Git couldn't undo this. \(same ? "\(branch) hasn't moved." : "Run `git status` in \(shownPath(cwd)).") \(reason(r))")
        }
        if let before = commitID(cwd, "ORIG_HEAD"), before != new {
          throw GitError("\(branch) got a new commit while this was being undone. It is \(before.prefix(7)); `git merge \(before.prefix(7))` brings it back.")
        }
      case .switchBack(let branch, let commit):
        kept = commit
        let shown = try checkouts(cwd)
        if let branch {
          guard let target = shown.branches.first(where: { !$0.remote && $0.name == branch }) else {
            throw GitError("\(branch) no longer exists.")
          }
          try switchBranch(cwd, to: target, reviewed: shown)
        } else {
          try checkoutDetached(cwd, at: commit, reviewed: shown)
        }
      }
      // Undone, so nothing needs keeping. Another operation's note is left alone.
      _ = g(cwd, ["update-ref", "-d", undoRef(cwd), kept])
      return .success(())
    } catch {
      return .failure(error)
    }
  }
}
