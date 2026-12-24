import Foundation

extension Git {
  /// Reads only. `cwd` is the folder the user is looking at; the plan's `checkout` may differ.
  ///
  /// A blocked plan keeps its pictures whenever they still say something true about what was
  /// asked. `after` is nil when nothing would move (already up to date) or when Git was never
  /// asked what would come out (merges in the range, no shared history). With a conflict,
  /// `after` is what the operation gives once the conflict is resolved.
  ///
  /// The plan's `operation` is the one asked for made exact: commit IDs in full, and no
  /// fast-forward where there can't be one. Run that one.
  ///
  /// Two reads of an unchanged repository are equal, so nothing here depends on the time or
  /// on the order of a dictionary.
  /// `repo` (the project's folder) and `worktreeRoot` (`config.worktreeRoot`) are where
  /// `runOperation` puts a new worktree, so the command shown names the same folder.
  package static func planOperation(
    _ operation: GitOperation, cwd: String, repo: String? = nil, worktreeRoot: String = "sibling"
  ) -> GitOperationPlan {
    var planner = GitOperationPlanner(operation, cwd: cwd)
    planner.repo = repo
    planner.worktreeRoot = worktreeRoot
    planner.run()
    return planner.plan
  }

  /// A merge, rebase or the like that was started in this checkout and not finished.
  package static func unfinishedOperation(_ cwd: String) -> GitUnfinishedOperation? {
    guard let dir = absoluteGitDir(cwd) else { return nil }
    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir + "/" + name) }
    func read(_ name: String) -> String? {
      (try? String(contentsOfFile: dir + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard inProgressOperations.contains(where: has) else { return nil }
    var branch = checkedOutBranch(cwd)
    let name: String
    // The rebase first: it stops on a conflict with CHERRY_PICK_HEAD set too.
    if has("rebase-merge") || has("rebase-apply") {
      name = has("rebase-apply/applying") ? "patch" : "rebase"
      // HEAD is detached meanwhile, so the branch is only named here.
      if let head = read("rebase-merge/head-name") ?? read("rebase-apply/head-name"), head.hasPrefix("refs/heads/") {
        branch = String(head.dropFirst(11))
      }
    } else if has("MERGE_HEAD") {
      name = "merge"
    } else if has("CHERRY_PICK_HEAD") {
      name = "cherry-pick"
    } else if has("REVERT_HEAD") {
      name = "revert"
    } else if has("sequencer") {
      name = read("sequencer/todo")?.hasPrefix("revert") == true ? "revert" : "cherry-pick"
    } else {
      name = "bisect"
      if let start = read("BISECT_START"), !GitGraph.isValidHash(start) { branch = start }
    }
    let r = g(cwd, ["--no-optional-locks", "diff", "--no-relative", "--name-only", "--diff-filter=U", "-z"])
    let conflicts = Set(r.stdout.split(separator: "\0").map(String.init)).sorted()
    return GitUnfinishedOperation(name: name, branch: branch, conflicts: r.ok ? conflicts : [])
  }
}

/// Fills in one plan. Blockers are found in order of how fundamental they are, and the first
/// one is the one shown.
private struct GitOperationPlanner {
  var plan: GitOperationPlan
  fileprivate var repo: String?
  fileprivate var worktreeRoot = "sibling"
  private let cwd: String
  /// The top of the checkout the user is looking at.
  private var root: String
  private var trees: [GitWorktree] = []
  /// The repository's own checkout. Nil when it is bare: then every folder is a linked one.
  private var mainFolder: GitWorktree?
  /// Every local and remote branch and tag, by full ref. A tag's value can be a tag object.
  private var refs: [String: String] = [:]
  /// The local branch that already follows a remote one, by the remote's full ref.
  private var followers: [String: String] = [:]
  private var labels = GitPreviewLabels()

  /// A rebase of more commits than this isn't tried out: each one costs a Git process.
  private static let mostRebased = 200
  private static let rows = 7

  init(_ operation: GitOperation, cwd: String) {
    self.cwd = cwd
    root = cwd
    plan = GitOperationPlan(operation: operation, checkout: cwd, title: "", headline: "", actionTitle: "", command: "")
  }

  mutating func run() {
    let unreadable = read()
    switch plan.operation {
    case .switchBranch(let branch): planSwitch(branch)
    case .checkoutCommit(let commit): planCheckout(commit)
    case .newBranch(let name, let start): planNewBranch(name, start: start)
    case .newWorktree(let branch, let start): planNewWorktree(branch, start: start)
    case .removeWorktree(let path): planRemoval(path)
    case .merge(let source, let target, let fastForward): planMerge(source, into: target, fastForward: fastForward)
    case .rebase(let branch, let onto): planRebase(branch, onto: onto)
    }
    // Whatever the operation found missing, these are the reasons behind it.
    if let unreadable {
      plan.blocker = .init(unreadable)
    } else if !refs.keys.contains(where: { $0.hasPrefix("refs/heads/") || $0.hasPrefix("refs/remotes/") }),
      trees.allSatisfy({ commit(of: $0) == nil })
    {
      plan.blocker = .init("This repository has no commits yet. Make the first one, then try again.")
    }
  }

  /// Why the repository can't be used, or nil.
  private mutating func read() -> String? {
    guard let top = Git.topLevel(cwd) else { return "This folder isn't in a Git repository." }
    let listed = Git.worktrees(cwd)
    if Git.removalPending(top) { return "This checkout has an unfinished removal. Check Worktrees for recovery options." }
    trees = listed.filter { !$0.isBare && !Git.removalPending($0.path) }
    mainFolder = listed.first.flatMap { $0.isBare ? nil : $0 }
    root = trees.first { Git.realPath($0.path) == Git.realPath(top) }?.path ?? top
    plan.checkout = root
    let named = Git.g(cwd, [
      "for-each-ref", "--format=%(refname)%09%(objectname)%09%(symref)%09%(upstream)", "refs/heads", "refs/remotes", "refs/tags",
    ])
    var originHead: String?
    for line in named.stdout.split(separator: "\n") {
      let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard f.count == 4 else { continue }
      if f[2].isEmpty {
        refs[f[0]] = f[1]
        if f[0].hasPrefix("refs/heads/"), !f[3].isEmpty, followers[f[3]] == nil {
          followers[f[3]] = String(f[0].dropFirst(11))
        }
      } else if f[0] == "refs/remotes/origin/HEAD", f[2].hasPrefix("refs/remotes/origin/") {
        originHead = String(f[2].dropFirst("refs/remotes/origin/".count))
      }
    }
    // `Git.baseBranch`, from what was just read.
    plan.mainBranch = originHead ?? ["main", "master"].first { refs["refs/heads/" + $0] != nil }
    plan.branch = here?.branch
    return here == nil ? "Git couldn't verify the checkout at \(Git.shownPath(root))." : nil
  }

  // MARK: - Looking things up

  private var here: GitWorktree? { trees.first { $0.path == root } }

  /// Nil for a branch without commits, which `git worktree list` shows as zeros.
  private func commit(of tree: GitWorktree?) -> String? {
    tree?.head.flatMap { $0.allSatisfy { $0 == "0" } ? nil : $0 }
  }

  /// The main branch where this repository has it: its own, else origin's copy.
  private var mainRef: GitBranchName? {
    guard let main = plan.mainBranch else { return nil }
    let local = GitBranchName(main), remote = GitBranchName("origin/" + main, remote: true)
    return refs[local.fullRef] != nil ? local : refs[remote.fullRef] != nil ? remote : nil
  }
  private var mainTip: String? { mainRef.flatMap { refs[$0.fullRef] } }

  private func isMain(_ branch: GitBranchName) -> Bool {
    guard let main = plan.mainBranch else { return false }
    return branch.name == main && !branch.remote || branch.remote && branch.name == "origin/" + main
  }

  /// How to write a branch in a command: its short name, unless Git would read that as
  /// something else (a tag of the same name, an option, a commit ID).
  private func argument(_ branch: GitBranchName) -> String {
    let name = branch.name
    let meaning = ["refs/", "refs/tags/", "refs/heads/", "refs/remotes/"].map { $0 + name }.first { refs[$0] != nil }
    let looksSpecial = name.hasPrefix("-") || name.count >= 40 && GitGraph.isValidHash(name)
      || name.allSatisfy { $0.isUppercase || $0 == "_" }
    return GitGraphCommands.shellQuote(meaning == branch.fullRef && !looksSpecial ? name : branch.fullRef)
  }

  private func short(_ commit: String) -> String { String(commit.prefix(7)) }
  private func quoted(_ s: String) -> String { GitGraphCommands.shellQuote(s) }
  private func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

  // MARK: - Filling the plan

  private mutating func block(_ message: String, fix: GitOperationPlan.Blocker.Fix? = nil) {
    if plan.blocker == nil { plan.blocker = .init(message, fix: fix) }
  }

  private mutating func say(
    _ topic: GitOperationPlan.Consequence.Topic, _ label: String, _ text: String, important: Bool = false
  ) {
    plan.consequences.append(.init(topic, label: label, text, important: important))
  }

  private mutating func sayMainStays() {
    if let main = plan.mainBranch { say(.main, main, "Doesn't move.") }
  }
  private mutating func sayRemote() { say(.remote, "Remote", "Nothing leaves this Mac.") }
  /// `new` is the commit the branch moves to when it exists already. On a remote, moving the
  /// branch back would leave the two apart, so `undoBlocker` refuses from the start.
  private mutating func sayUndo(moving branch: String, backTo old: String, from new: String?) {
    if let new, let remote = Git.output(
      Git.g(root, ["for-each-ref", "--count=1", "--format=%(refname:strip=2)", "--contains", new, "refs/remotes"]))
    {
      say(.undo, "Undo", "Not available: \(remote) already has the commit \(branch) moves to.")
    } else {
      say(.undo, "Undo", "Undo puts \(branch) back at \(short(old)).")
    }
  }
  private mutating func sayFiles(_ changed: Int?) {
    guard let changed else { return }
    let verb = changed == 1 ? "changes" : "change"
    say(.files, "Files", changed == 0 ? "No files change." : "\(count(changed, "file")) \(verb) in \(Git.shownPath(plan.checkout)).")
  }

  /// The tip of `branch`, remembered as something the review depends on and labelled in the
  /// pictures. Blocks when there is no such branch.
  private mutating func tip(_ branch: GitBranchName) -> String? {
    guard let commit = refs[branch.fullRef] else {
      block("There's no \(branch.remote ? "remote " : "")branch named \(branch.name).", fix: .close)
      return nil
    }
    plan.tips[branch.fullRef] = commit
    labels.set(branch, to: commit)
    return commit
  }

  private mutating func includeMain() {
    guard let main = mainRef, let commit = refs[main.fullRef] else { return }
    plan.tips[main.fullRef] = commit
    labels.set(main, to: commit)
  }

  /// The folder being looked at, as the place the operation happens. Nil (and blocked) when
  /// it has no commit to come from.
  private mutating func useCurrentFolder() -> String? {
    guard let head = commit(of: here) else {
      block("The branch in this folder has no commits yet. Make the first one, then try again.")
      return nil
    }
    plan.tips["HEAD"] = head
    labels.head = head
    labels.current = plan.branch
    if let branch = plan.branch { labels.local[branch] = head }
    return head
  }

  /// The folder that has `branch` checked out: a merge or rebase of it runs there.
  private mutating func useFolder(of branch: String) {
    let open = trees.filter { $0.branch == branch && !isGone($0) }
    guard let tree = open.first(where: { $0.path == root }) ?? open.first else {
      if !blockIfRebasing(branch) {
        // A linked folder usually belongs to a chat, which keeps its branch. The project's own
        // folder is the one to switch.
        if let project = mainFolder, project.path != root, !isGone(project) {
          block("\(branch) isn't open in any folder. Switch the project folder to it first.", fix: .goTo(path: project.path))
        } else {
          block(
            "\(branch) isn't open in any folder. Switch a folder to it first.",
            fix: .instead(.switchBranch(.init(branch)), title: "Switch to \(branch)"))
        }
      }
      return
    }
    plan.checkout = tree.path
    plan.branch = branch
    plan.tips["HEAD"] = commit(of: tree)
    labels.current = branch
    labels.head = commit(of: tree)
    if open.count > 1 {
      block("\(branch) is open in \(open.count) folders. Close all but one first, or the others would fall behind.")
    }
  }

  private func isGone(_ tree: GitWorktree) -> Bool {
    tree.isPrunable || !FileManager.default.fileExists(atPath: tree.path)
  }

  /// A branch in the middle of a rebase looks checked out nowhere, but Git still holds it.
  private mutating func blockIfRebasing(_ branch: String) -> Bool {
    for tree in trees where tree.isDetached && !isGone(tree) {
      guard let unfinished = Git.unfinishedOperation(tree.path), unfinished.branch == branch else { continue }
      block(unfinishedMessage(unfinished, at: tree.path), fix: goTo(tree.path))
      return true
    }
    return false
  }

  private func unfinishedMessage(_ operation: GitUnfinishedOperation, at path: String) -> String {
    "A \(operation.name) isn't finished in \(Git.shownPath(path)). Finish or abort it there first."
  }

  private func goTo(_ path: String) -> GitOperationPlan.Blocker.Fix? { path == root ? nil : .goTo(path: path) }

  private mutating func blockIfUnfinished() {
    if let unfinished = Git.unfinishedOperation(plan.checkout) {
      block(unfinishedMessage(unfinished, at: plan.checkout), fix: goTo(plan.checkout))
    }
  }

  /// `ignored` also looks for the files `git worktree remove` deletes without a word.
  private func status(_ path: String, ignored: Bool = false) -> (status: GitStatus, ignored: Bool)? {
    let args = ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "--untracked-files=normal", "-z"]
    let r = Git.g(path, args + (ignored ? ["--ignored"] : []))
    guard r.ok else { return nil }
    return (Git.parseStatus(r.stdout), r.stdout.split(separator: "\0").contains { $0.hasPrefix("! ") })
  }

  /// Merge and rebase need tracked files clean. True when they are.
  private mutating func requireClean(_ branch: String) -> Bool {
    guard let status = status(plan.checkout)?.status else {
      block("Git couldn't read the changes in \(Git.shownPath(plan.checkout)).")
      return false
    }
    guard status.files.contains(where: { $0.area != .untracked }) else {
      do throws(GitError) {
        let hidden = try Git.hiddenEdits(plan.checkout)
        if hidden.isEmpty { return true }
        block(Git.hiddenEditsMessage(hidden))
      } catch { block(error.message) }
      return false
    }
    block("\(branch) has uncommitted edits. Commit or discard them first.", fix: .reviewChanges(path: plan.checkout))
    return false
  }

  private mutating func blockIfInTheWay(from head: String, to results: [String]) {
    var paths: Set<String> = []
    for result in results {
      switch Git.untrackedPathsInTheWay(plan.checkout, head: head, result: result) {
      case .success(let found): paths.formUnion(found)
      case .failure: return block("Git couldn't check whether untracked files are in the way.")
      }
    }
    guard !paths.isEmpty else { return }
    let them = paths.count == 1 ? "it" : "them"
    block("Files that aren't in Git would be overwritten: \(Git.firstFew(paths.sorted())). Move or delete \(them) first.")
  }

  private func changedPaths(_ from: String, _ to: String) -> [String]? {
    if from == to { return [] }
    let r = Git.g(plan.checkout, ["diff", "--no-relative", "--no-ext-diff", "--name-only", "-z", "--no-renames", from, to, "--"])
    return r.ok ? r.stdout.split(separator: "\0").map(String.init) : nil
  }

  /// The pictures, and only the marks that can be seen in them.
  private mutating func draw(
    _ history: GitPreviewHistory, before: GitPreviewLabels, after: (rows: [GitGraphCommit], labels: GitPreviewLabels)?,
    marks: [String: GitOperationPlan.Mark] = [:]
  ) {
    plan.before = before.picture(history.before, of: history, main: plan.mainBranch, root: plan.checkout)
    plan.after = after.map { $0.labels.picture($0.rows, of: history, main: plan.mainBranch, root: plan.checkout) }
    let drawn = Set((history.before + (after?.rows ?? [])).map(\.hash))
    plan.marks = marks.filter { drawn.contains($0.key) }
    plan.hiddenCommits = history.hidden
  }

  // MARK: - Moving this folder

  /// What switching, checking out and starting a branch share: the files here change from
  /// `head` to `commit`, and uncommitted edits either come along or are in the way.
  private mutating func moveFolder(from head: String, to commit: String, named name: String) -> Int? {
    blockIfUnfinished()
    if plan.branch == nil, head != commit, let lost = Int(
      Git.output(Git.g(root, ["rev-list", "--count", head, "--not", commit, "--branches", "--tags", "--remotes"])) ?? ""),
      lost > 0
    {
      block(
        "\(count(lost, "commit")) here \(lost == 1 ? "belongs" : "belong") to no branch. Create a branch first to keep \(lost == 1 ? "it" : "them").",
        fix: .instead(.newBranch(name: "", start: head), title: "New Branch…"))
    }
    let changed = changedPaths(head, commit)
    if let status = status(root)?.status, let changed {
      let edited = Set(status.files.filter { $0.area != .untracked }.flatMap { [$0.path, $0.origPath].compactMap { $0 } })
      let clash = overlap(edited, Set(changed)).filter { !Git.submoduleIsAt(root, $0, oneOf: [head, commit]) }
      if !clash.isEmpty {
        let verb = clash.count == 1 ? "has uncommitted edits and is" : "have uncommitted edits and are"
        block(
          "\(Git.firstFew(clash)) \(verb) different in \(name). Commit or discard them first.",
          fix: .reviewChanges(path: root))
      } else if status.dirtyCount > 0 {
        let one = status.dirtyCount == 1
        plan.warnings.append("Your \(count(status.dirtyCount, "uncommitted edit")) \(one ? "comes" : "come") with you.")
      }
    } else {
      block("Git couldn't compare this folder with \(name).")
    }
    // The switch keeps ignored files too, so Git would refuse on these.
    if !(changed?.isEmpty ?? true) { blockIfInTheWay(from: head, to: [commit]) }
    return changed?.count
  }

  /// Paths of `edited` that `changed` touches, counting a file where the other side has a
  /// folder.
  private func overlap(_ edited: Set<String>, _ changed: Set<String>) -> [String] {
    func parents(_ path: String) -> [String] {
      var out: [String] = [], p = path[...]
      while let slash = p.lastIndex(of: "/") {
        p = p[..<slash]
        out.append(String(p))
      }
      return out
    }
    let changedFolders = Set(changed.flatMap(parents))
    return edited.filter { path in
      changed.contains(path) || changedFolders.contains(path) || parents(path).contains(where: changed.contains)
    }.sorted()
  }

  private var currentName: String { plan.branch ?? labels.head.map(short) ?? "the current commit" }

  private mutating func planSwitch(_ branch: GitBranchName) {
    let name = branch.remote ? GitGraph.stripRemotePrefix(branch.name) : branch.name
    plan.title = "Switch to \(name)"
    plan.actionTitle = "Switch to \(name)"
    plan.command = branch.remote
      ? "git switch -c \(quoted(name)) --track \(argument(branch))" : "git switch \(GitGraphCommands.refArg(name))"
    plan.headline = "Show \(name) in this folder."
    guard let to = tip(branch) else { return }
    includeMain()
    guard let head = useCurrentFolder() else { return }
    if plan.branch != name { plan.headline = "Show \(name) in this folder instead of \(currentName)." }

    if branch.remote, refs["refs/heads/" + name] != nil {
      block(
        "There's already a local branch named \(name).",
        fix: .instead(.switchBranch(.init(name)), title: "Switch to \(name)"))
    } else if branch.remote, let follower = followers[branch.fullRef] {
      block(
        "\(follower) already follows \(branch.name).",
        fix: .instead(.switchBranch(.init(follower)), title: "Switch to \(follower)"))
    }
    if !branch.remote { blockIfOpen(name) }
    let changed = moveFolder(from: head, to: to, named: name)

    let before = labels
    var after = labels
    after.local[name] = to
    after.current = name
    after.head = to
    if branch.remote { plan.movedBranches = [name] }
    let history = GitPreviewHistory.load(root, source: to, target: head, main: mainTip, rows: Self.rows)
    draw(history, before: before, after: (history.before, after))

    sayMainStays()
    if name != plan.mainBranch || branch.remote {
      let text = branch.remote ? "Is created here and follows \(branch.name)." : "Doesn't move. This folder opens it."
      say(.branch, name, text)
    }
    say(.history, "History", "No existing commits change.")
    sayFiles(changed)
    sayRemote()
    say(.undo, "Undo", "Undo switches back to \(currentName).")
  }

  /// Git allows a branch in one folder at a time.
  private mutating func blockIfOpen(_ branch: String) {
    if let tree = trees.first(where: { $0.branch == branch && $0.path == root }) ?? trees.first(where: { $0.branch == branch }) {
      if tree.path == root {
        block("\(branch) is already open in this folder.", fix: .close)
      } else if isGone(tree) {
        block("Git still has \(branch) open in \(Git.shownPath(tree.path)), which is gone. Run git worktree prune first.")
      } else {
        block("\(branch) is open in \(Git.shownPath(tree.path)).", fix: .goTo(path: tree.path))
      }
    } else {
      _ = blockIfRebasing(branch)
    }
  }

  /// A start point is a commit ID. Anything else could be read as an option or a range.
  private mutating func resolve(_ commit: String) -> String? {
    guard GitGraph.isValidHash(commit), let id = Git.commitID(root, commit) else {
      block("There's no commit \(short(commit)) in this repository.", fix: .close)
      return nil
    }
    return id
  }

  /// `commit` in full, for a command: a branch can be named like a short ID, and would win.
  private func resolvedID(_ commit: String) -> String {
    (GitGraph.isValidHash(commit) ? Git.commitID(root, commit) : nil) ?? commit
  }

  private mutating func planCheckout(_ commit: String) {
    let name = short(commit)
    plan.title = "Check out \(name)"
    plan.headline = "Look at this commit without being on a branch."
    plan.actionTitle = "Check out commit"
    plan.command = "git switch --detach \(quoted(resolvedID(commit)))"
    guard let to = resolve(commit) else { return }
    plan.operation = .checkoutCommit(to)
    includeMain()
    guard let head = useCurrentFolder() else { return }
    if plan.branch == nil, head == to { block("This folder is already at \(name).", fix: .close) }
    let changed = moveFolder(from: head, to: to, named: name)
    plan.warnings.append("New commits here belong to no branch. Create a branch first to keep them.")

    var after = labels
    after.current = nil
    after.head = to
    let history = GitPreviewHistory.load(root, source: to, target: head, main: mainTip, rows: Self.rows)
    draw(history, before: labels, after: (history.before, after))

    sayMainStays()
    if let branch = plan.branch, branch != plan.mainBranch { say(.branch, branch, "Doesn't move. This folder leaves it.") }
    say(.history, "History", "No existing commits change.")
    sayFiles(changed)
    sayRemote()
    let kept = Git.output(
      Git.g(root, ["for-each-ref", "--count=1", "--contains", to, "refs/heads", "refs/remotes", "refs/tags"])) != nil
    say(
      .undo, "Undo",
      kept ? "Undo switches back to \(currentName)." : "Not available: \(name) is on no branch, so leaving it could lose it.")
  }

  // MARK: - New branches and folders

  /// Empty is where typing starts, so it blocks without offering anything.
  private mutating func checkNewName(_ name: String, forWorktree: Bool = false) {
    guard !name.isEmpty else { return block("Enter a name.") }
    guard name != "HEAD", !name.hasPrefix("-"), !name.utf8.contains(0), !name.contains("@{"),
      Git.g(root, ["check-ref-format", "--branch", name]).ok
    else { return block("“\(name)” isn't a valid branch name.") }
    // Loose refs are files, and the Mac's disk usually ignores case.
    let locals = refs.keys.filter { $0.hasPrefix("refs/heads/") }.map { String($0.dropFirst(11)) }.sorted()
    let wanted = name.lowercased()
    if let taken = locals.first(where: { $0 == name }) ?? locals.first(where: { $0.lowercased() == wanted }) {
      let message = "There's already a branch named \(taken)."
      if forWorktree {
        if let tree = trees.first(where: { $0.branch == taken && !isGone($0) }) {
          return block(message, fix: .goTo(path: tree.path))
        }
        return block(message, fix: .instead(.newWorktree(branch: taken, start: nil), title: "Open \(taken) in a Worktree"))
      }
      return block(
        message, fix: .instead(.switchBranch(.init(taken)), title: "Switch to \(taken)"))
    }
    if let clash = locals.first(where: {
      wanted.hasPrefix($0.lowercased() + "/") || $0.lowercased().hasPrefix(wanted + "/")
    }) {
      block("Git can't have both \(name) and \(clash). Pick another name.")
    }
  }

  private mutating func planNewBranch(_ name: String, start: String) {
    plan.title = name.isEmpty ? "Create a branch" : "Create \(name)"
    plan.headline = "Start a new line of work from \(short(start))."
    plan.actionTitle = "Create branch"
    plan.command = "git switch -c \(name.isEmpty ? "new-branch" : quoted(name)) \(quoted(resolvedID(start)))"
    guard let to = resolve(start) else { return }
    plan.operation = .newBranch(name: name, start: to)
    includeMain()
    guard let head = useCurrentFolder() else { return }
    checkNewName(name)
    let changed = moveFolder(from: head, to: to, named: short(to))

    var after = labels
    if !name.isEmpty, refs["refs/heads/" + name] == nil {
      after.local[name] = to
      after.current = name
      plan.movedBranches = [name]
    } else {
      after.current = nil
    }
    after.head = to
    let history = GitPreviewHistory.load(root, source: to, target: head, main: mainTip, rows: Self.rows)
    draw(history, before: labels, after: (history.before, after))

    sayMainStays()
    say(.branch, name.isEmpty ? "New branch" : name, "Starts at \(short(to)). This folder opens it.")
    say(.history, "History", "No existing commits change.")
    sayFiles(changed)
    sayRemote()
    say(.undo, "Undo", "Undo switches back to \(currentName). The new branch stays.")
  }

  /// A path that is taken is for `runOperation` to refuse.
  private mutating func planNewWorktree(_ branch: String, start: String?) {
    let name = branch.isEmpty ? "a new branch" : branch
    plan.title = branch.isEmpty ? "Create a worktree" : "Open \(name) in a new worktree"
    plan.headline = "Open \(name) in its own folder, so work here isn't disturbed."
    plan.actionTitle = "Create worktree"
    let path = quoted(
      Git.worktreePath(repo: repo ?? mainFolder?.path ?? root, branch: branch.isEmpty ? "new-branch" : branch, root: worktreeRoot))
    if let start {
      plan.command = "git worktree add -b \(branch.isEmpty ? "new-branch" : quoted(branch)) \(path) \(quoted(resolvedID(start)))"
    } else {
      plan.command = "git worktree add \(path) \(GitGraphCommands.refArg(branch))"
    }

    let to: String
    if let start {
      guard let id = resolve(start) else { return }
      to = id
      plan.operation = .newWorktree(branch: branch, start: id)
      checkNewName(branch, forWorktree: true)
    } else {
      if branch.isEmpty { block("Enter a name.") }
      guard let id = tip(.init(branch)) else { return }
      to = id
      blockIfOpen(branch)
    }
    includeMain()
    if commit(of: here) == nil { block("The branch in this folder has no commits yet. Make the first one, then try again.") }
    if let status = status(root)?.status, status.dirtyCount > 0 {
      plan.warnings.append(
        "Your \(count(status.dirtyCount, "uncommitted edit")) \(status.dirtyCount == 1 ? "stays" : "stay") in this folder.")
    }

    // Against main and not this folder's commit: nothing here moves, and an agent committing
    // here meanwhile is no reason to ask again.
    var after = labels
    if start != nil, !branch.isEmpty, refs["refs/heads/" + branch] == nil {
      after.local[branch] = to
      plan.movedBranches = [branch]
    }
    let history = GitPreviewHistory.load(root, source: to, target: mainTip ?? to, main: mainTip, rows: Self.rows)
    draw(history, before: labels, after: (history.before, after))

    sayMainStays()
    if branch != plan.mainBranch {
      let label = branch.isEmpty ? "New branch" : branch
      say(.branch, label, start == nil ? "Doesn't move. The new folder opens it." : "Starts at \(short(to)), in the new folder.")
    }
    say(.history, "History", "No existing commits change.")
    say(.files, "Files", "Nothing changes in \(Git.shownPath(root)). The new folder gets its own copy.")
    sayRemote()
  }

  private mutating func planRemoval(_ path: String) {
    let real = Git.realPath(path)
    let tree = trees.first { Git.realPath($0.path) == real }
    let shown = tree?.path ?? path
    plan.title = "Remove \(Git.shownPath(shown))"
    plan.headline = "Delete this folder. Keep the branch and its chats."
    plan.actionTitle = "Remove worktree"
    plan.checkout = shown
    plan.branch = tree?.branch
    // Without `--force`, so that typing it can't lose the edits Walrus would have saved.
    plan.command = "git worktree remove \(quoted(shown))"
    guard let tree else { return block("There's no worktree at \(Git.shownPath(path)).", fix: .close) }
    if tree.path == mainFolder?.path {
      block("This is the repository's main folder. Only the folders made from it can be removed.", fix: .close)
    }
    if isGone(tree) { block("This folder is already gone. Run git worktree prune to forget it.") }
    if tree.isLocked { block("This worktree is locked. Unlock it before removing it.") }
    guard let head = commit(of: tree) else {
      return block("The branch in this folder has no commits yet, so there is nothing to keep.")
    }
    plan.tips["HEAD"] = head
    if let branch = tree.branch { _ = tip(.init(branch)) }
    includeMain()
    if !isGone(tree) {
      blockIfUnfinished()
      if plan.blocker == nil {
        switch Git.previewWorktreeRemoval(tree.path) {
        case .failure(let error): block(error.message)
        case .success(let warning): if let warning { plan.warnings.append(warning) }
        }
      }
      if let (status, ignored) = status(tree.path, ignored: true) {
        if status.dirtyCount > 0 {
          let one = status.dirtyCount == 1
          plan.warnings.append(
            "\(count(status.dirtyCount, "uncommitted edit")) \(one ? "is" : "are") saved to a recovery branch first.")
        }
        if ignored { plan.warnings.append("Ignored files, such as builds and .env, are deleted.") }
      } else {
        block("Git couldn't read the changes in \(Git.shownPath(tree.path)).")
      }
    }
    if tree.branch == nil {
      plan.headline = "Delete this folder. Its commit is kept on a recovery branch."
      plan.command = "git branch \(quoted("recovered-" + short(head))) \(head) && " + plan.command
    }

    var before = labels
    before.current = tree.branch
    before.head = head
    let history = GitPreviewHistory.load(root, source: head, target: mainTip ?? head, main: mainTip, rows: Self.rows)
    draw(history, before: before, after: (history.before, labels))

    sayMainStays()
    if let branch = tree.branch, branch != plan.mainBranch { say(.branch, branch, "Doesn't move. No folder has it open.") }
    say(.history, "History", "No existing commits change.")
    say(.files, "Files", "\(Git.shownPath(tree.path)) is deleted.", important: true)
    sayRemote()
  }

  // MARK: - Merge

  private mutating func planMerge(_ source: GitBranchName, into target: String, fastForward: Bool) {
    let targetName = GitBranchName(target)
    let intoMain = isMain(targetName)
    plan.title = "Merge \(source.name) into \(target)"
    plan.headline = "Add \(source.name)'s commits to \(target)."
    plan.actionTitle = "Merge into \(target)"
    plan.command = "git merge --no-ff \(argument(source))"
    if source == targetName { block("\(target) can't be merged into itself.", fix: .close) }
    guard let incoming = tip(source), let base = tip(targetName) else { return }
    includeMain()

    let history = GitPreviewHistory.load(root, source: incoming, target: base, main: mainTip, rows: Self.rows)
    let commits = history.sourceCount
    let upToDate = history.fork == incoming
    plan.canFastForward = history.fork == base && !upToDate
    let forward = fastForward && plan.canFastForward
    plan.operation = .merge(source, into: target, fastForward: forward)
    if forward { plan.command = "git merge --ff-only \(argument(source))" }

    if history.fork == nil {
      block("\(source.name) and \(target) share no history, so they can't be merged.", fix: .close)
    } else if upToDate {
      plan.headline = "\(target) already has everything in \(source.name)."
      block("Already up to date. \(target) has everything in \(source.name).", fix: .close)
    } else if isMain(source) {
      plan.headline = "Bring \(source.name)'s \(count(commits, "newer commit")) into \(target)."
    } else {
      plan.headline = "Add \(source.name)'s \(count(commits, "commit")) to \(target)."
    }

    useFolder(of: target)
    let before = labels
    guard history.fork != nil, !upToDate else {
      draw(history, before: before, after: nil)
      sayMainStays()
      if !intoMain { say(.branch, target, "Doesn't move.") }
      return
    }

    let open = plan.branch == target
    var clean = false
    if open {
      blockIfUnfinished()
      clean = requireClean(target)
    }
    var result: String?
    if plan.canFastForward {
      result = incoming
    } else {
      switch Git.prospectiveMerge(plan.checkout, onto: base, incoming: incoming) {
      case .success(let merge) where merge.conflicts.isEmpty: result = merge.tree
      case .success(let merge): plan.conflicts = .init(paths: merge.conflicts.sorted())
      case .failure(let error): block(error.message)
      }
    }
    if open, clean, let result { blockIfInTheWay(from: base, to: [result]) }
    if let tree = trees.first(where: { $0.branch == source.name && !source.remote && !isGone($0) }), Git.isDirty(tree.path) {
      plan.warnings.append("\(source.name) has uncommitted edits. They won't be merged.")
    }

    var after = labels
    var rows = history.before
    var marks: [String: GitOperationPlan.Mark] = [:]
    if forward {
      after.local[target] = incoming
    } else {
      let id = "preview:1"
      let kind = source.remote ? "remote-tracking branch" : "branch"
      let into = ["main", "master"].contains(target) ? "" : " into \(target)"
      // The newest parent's date: a plan must not depend on when it was read.
      let date = max(history.source.first?.date ?? .distantPast, history.target.first?.date ?? history.tail.first?.date ?? .distantPast)
      rows.insert(
        GitGraphCommit(
          hash: id, shortHash: "new", parents: [base, incoming], subject: "Merge \(kind) '\(source.name)'\(into)", date: date),
        at: 0)
      marks[id] = .new
      after.local[target] = id
    }
    if after.head == base { after.head = after.local[target] }
    plan.movedBranches = [target]
    draw(history, before: before, after: (rows, after), marks: marks)

    let move = forward
      ? "Moves forward by \(count(commits, "commit")), to where \(source.name) is."
      : "Moves forward by 1 merge commit, bringing in \(count(commits, "commit"))."
    if intoMain {
      say(.main, target, move, important: true)
      if !isMain(source) { say(.branch, source.name, "Doesn't move.") }
    } else {
      sayMainStays()
      say(.branch, target, move)
    }
    say(.history, "History", "No existing commits change.")
    // How many files a merge changes isn't known until its conflicts are resolved.
    if open, let result { sayFiles(changedPaths(base, result)?.count) }
    sayRemote()
    sayUndo(moving: target, backTo: base, from: forward ? incoming : nil)
  }

  // MARK: - Rebase

  private mutating func planRebase(_ branch: String, onto: GitBranchName) {
    let name = GitBranchName(branch)
    let mergeInstead = GitOperationPlan.Blocker.Fix.instead(
      .merge(onto, into: branch, fastForward: false), title: "Merge \(onto.name) into \(branch)")
    plan.title = "Rebase \(branch) onto \(onto.name)"
    plan.headline = "Replay \(branch)'s commits on top of \(onto.name)."
    plan.actionTitle = "Rebase \(branch)"
    plan.command = "git rebase \(argument(onto))"
    if name == onto { block("\(branch) can't be rebased onto itself.", fix: .close) }
    if isMain(name) {
      block("\(branch) is the main branch. Others build on its commits, so Walrus doesn't replace them.", fix: mergeInstead)
    }
    guard let old = tip(name), let base = tip(onto) else { return }
    includeMain()

    // One row fewer than usual: `after` draws the branch's commits twice.
    let history = GitPreviewHistory.load(
      root, source: old, target: base, main: mainTip, rows: Self.rows - 1, loaded: Self.mostRebased)
    let own = history.source
    let upToDate = history.fork == base
    let hasMerges = Git.output(Git.g(root, ["rev-list", "-n", "1", "--merges", "\(base)..\(old)", "--"])) != nil
    let tooMany = history.sourceCount > Self.mostRebased
    if history.sourceCount > 0 {
      plan.headline = "Replay \(branch)'s \(count(history.sourceCount, "commit")) on top of \(onto.name)."
    }
    if history.fork == nil {
      block("\(branch) and \(onto.name) share no history, so there's nothing to rebase onto.", fix: .close)
    } else if upToDate {
      plan.headline = "\(branch) already starts from \(onto.name)'s newest commit."
      block("Already up to date. \(branch) has everything in \(onto.name).", fix: .close)
    } else if hasMerges {
      block("\(branch) contains merge commits, which a rebase would flatten.", fix: mergeInstead)
    } else if tooMany {
      block(
        "\(branch) has \(history.sourceCount) commits of its own. Walrus previews at most \(Self.mostRebased).", fix: mergeInstead)
    }

    useFolder(of: branch)
    if history.fork == nil || upToDate || hasMerges || tooMany {
      draw(history, before: labels, after: nil)
      sayMainStays()
      if !isMain(name) { say(.branch, branch, "Doesn't move.") }
      return
    }

    let open = plan.branch == branch
    var clean = false
    if open {
      blockIfUnfinished()
      clean = requireClean(branch)
    }
    let prediction = GitRebasePrediction.predict(plan.checkout, onto: base, tip: old, range: own)
    plan.conflicts = prediction.conflicts
    if prediction.failed {
      block("Git couldn't preview this rebase, so Walrus won't start it. It needs Git 2.45 or newer.", fix: mergeInstead)
    }
    if open, clean, let tree = prediction.tree {
      // A path only a middle step has must come from a commit whose file a later one deletes.
      let deletes = Git.output(
        Git.g(root, ["log", "-n", "1", "--format=%H", "--no-renames", "--diff-filter=D", "\(base)..\(old)", "--"])) != nil
      blockIfInTheWay(from: old, to: [base] + (deletes ? prediction.steps : []) + [tree])
    }
    if let oldest = own.last { noteOthers(on: branch, onto: onto, oldest: oldest.hash, range: Set(own.map(\.hash))) }

    let before = labels
    let copied = Set(prediction.copied)
    let copies = copyRows(own.filter { copied.contains($0.hash) }, onto: base)
    var marks: [String: GitOperationPlan.Mark] = [:]
    for c in own { marks[c.hash] = copied.contains(c.hash) ? .replaced : .skipped }
    for c in copies { marks[c.hash] = .copy }
    var after = labels
    after.local[branch] = copies.first?.hash ?? base
    if open { after.head = after.local[branch] }
    // Everything stays on screen, the old commits off to the side below the target's.
    let ghosts = own.prefix(history.sourceShown)
    let rows = history.top + copies.prefix(max(1, history.sourceShown)) + history.target + ghosts + history.tail
    plan.movedBranches = [branch]
    draw(history, before: before, after: (rows, after), marks: marks)

    sayConsequences(ofRebasing: branch, onto: onto, from: old, own: own.count, copies: copies.count, tree: prediction.tree)
  }

  private mutating func sayConsequences(
    ofRebasing branch: String, onto: GitBranchName, from old: String, own: Int, copies: Int, tree: String?
  ) {
    let skipped = own - copies
    sayMainStays()
    if own == 0 {
      plan.headline = "Move \(branch) forward to \(onto.name). It has no commits of its own."
    } else if copies == 0 {
      plan.headline = "Move \(branch) to \(onto.name), which already has its changes."
    } else {
      plan.headline = "Replay \(branch)'s \(count(copies, "commit")) on top of \(onto.name)."
    }
    if !isMain(.init(branch)) {
      say(.branch, branch, copies == 0 ? "Moves to where \(onto.name) is." : "Moves on top of \(onto.name)'s newest commit.")
    }
    var history: [String] = []
    if copies > 0 {
      history.append(
        copies == 1 ? "1 commit is replaced by a copy with a new ID." : "\(copies) commits are replaced by copies with new IDs.")
    }
    if skipped > 0 {
      history.append("\(count(skipped, "commit")) \(skipped == 1 ? "is" : "are") left out: \(onto.name) already has the change\(skipped == 1 ? "" : "s").")
    }
    say(.history, "History", own == 0 ? "No existing commits change." : history.joined(separator: " "), important: own > 0)
    if plan.branch == branch, let tree { sayFiles(changedPaths(old, tree)?.count) }
    sayRemote()
    sayUndo(moving: branch, backTo: old, from: copies == 0 ? refs[onto.fullRef] : nil)
  }

  /// The commits as the rebase would write them, newest first like `originals`.
  private func copyRows(_ originals: [GitGraphCommit], onto: String) -> [GitGraphCommit] {
    originals.enumerated().map { i, original in
      let n = originals.count - i  // oldest is 1
      return GitGraphCommit(
        hash: "preview:\(n)", shortHash: original.shortHash + "′", parents: [n == 1 ? onto : "preview:\(n - 1)"],
        subject: original.subject, body: original.body, author: original.author, date: original.date)
    }
  }

  /// Who else has the commits a rebase replaces: remotes, which need a force push after, and
  /// other local branches, which keep the old ones. Their labels are drawn when they sit on
  /// one of those commits, because that is why the commit doesn't go away.
  private mutating func noteOthers(on branch: String, onto: GitBranchName, oldest: String, range: Set<String>) {
    let r = Git.g(root, ["for-each-ref", "--contains", oldest, "--format=%(refname)", "refs/heads", "refs/remotes"])
    let holders = r.stdout.split(separator: "\n").map(String.init).filter { $0 != "refs/heads/" + branch && refs[$0] != nil }
    for ref in holders {
      guard let commit = refs[ref], range.contains(commit) else { continue }
      if ref.hasPrefix("refs/heads/") {
        labels.local[String(ref.dropFirst(11))] = commit
      } else {
        labels.remote[String(ref.dropFirst(13))] = commit
      }
    }

    let remotes = holders.filter { $0.hasPrefix("refs/remotes/") }
    if !remotes.isEmpty, let old = refs["refs/heads/" + branch], let base = refs[onto.fullRef] {
      let r = Git.g(root, ["rev-list", "--count", old, "--not", base] + remotes)
      let pushed = range.count - (Int(Git.output(r) ?? "") ?? 0)
      let names = Set(remotes.map { String($0.dropFirst(13).prefix { $0 != "/" }) }).sorted()
      let subject = range.count == 1 ? "This commit is"
        : pushed == range.count ? "These \(pushed) commits are"
        : "\(pushed) of these commits \(pushed == 1 ? "is" : "are")"
      plan.warnings.append(
        "\(subject) already on \(Git.firstFew(names)). After the rebase, the next push must be a force push.")
    }
    let locals = holders.filter { $0.hasPrefix("refs/heads/") }.map { String($0.dropFirst(11)) }.sorted()
    if locals.count == 1 {
      plan.warnings.append("\(locals[0]) also starts from these commits. It keeps the old ones until it is rebased too.")
    } else if locals.count > 1 {
      plan.warnings.append("\(Git.firstFew(locals)) also start from these commits. They keep the old ones until they are rebased too.")
    }
  }
}
