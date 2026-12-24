import Foundation

/// What became of a subagent's branch once its worktree was gone.
public enum SubagentBranchCleanup: Equatable, Sendable {
  /// Deleted: its work is on another branch or a tag. A hidden backup ref still holds it.
  case deleted
  /// Kept, with this many commits that are nowhere else.
  case kept(commits: Int)
  /// Nothing was decided: no such branch, not one Walrus made, in use somewhere, or git
  /// couldn't say. Left exactly as it was.
  case untouched
}

/// Work of a subagent that hasn't landed anywhere, for the warnings about deleting its chat.
public struct UnmergedSubagentWork: Equatable, Sendable {
  public var title: String
  public var branch: String
  /// Commits that are nowhere else.
  public var commits: Int
  /// Its worktree holds changes nobody committed.
  public var uncommitted: Bool

  public init(title: String, branch: String, commits: Int, uncommitted: Bool) {
    self.title = title
    self.branch = branch
    self.commits = commits
    self.uncommitted = uncommitted
  }

  /// What a delete confirmation says before anything goes. Nil when everything has landed.
  /// `work` is nil when that couldn't be checked.
  public static func warning(_ work: [UnmergedSubagentWork]?) -> String? {
    guard let work else {
      return "Walrus couldn’t check whether all subagent work is merged. Whatever isn’t is kept on Git branches."
    }
    guard !work.isEmpty else { return nil }
    let named = work.prefix(3).map { w in
      let commits = w.commits == 0 ? nil : "\(w.commits) commit\(w.commits == 1 ? "" : "s")"
      let what = [commits, w.uncommitted ? "uncommitted changes" : nil].compactMap { $0 }.joined(separator: ", ")
      return "“\(w.title)” (\(what))"
    }
    let more = work.count > 3 ? " and \(work.count - 3) more" : ""
    return "Not merged yet: \(named.joined(separator: ", "))\(more). Walrus keeps this work on Git branches, "
      + "but no thread will point to it any more."
  }

  /// "a, b and 2 more": short enough for a notification's two lines.
  public static func branchList(_ branches: [String]) -> String {
    branches.prefix(2).joined(separator: ", ") + (branches.count > 2 ? " and \(branches.count - 2) more" : "")
  }
}

// A subagent works on a branch Walrus named and nobody asked for. Once its chat is archived or
// deleted the branch is only worth keeping if it still holds work. `git branch -d` can't tell:
// it compares with the main checkout's HEAD, while a subagent's work is merged into its
// parent's branch, and the snapshot of the parent's uncommitted edits it started from is never
// merged anywhere.
extension Git {
  /// What every branch Walrus makes for a subagent starts with. Only these are ever cleaned up.
  package static let subagentBranchPrefix = "subagent/"

  /// Where a deleted subagent branch's last commit stays reachable.
  package static let deletedSubagentRefs = "refs/walrus/deleted/"

  /// One at a time: two branches on the same commits each vouch for the other, so checking
  /// both before deleting either would delete both.
  private static let subagentBranchLock = NSLock()

  /// A branch or tag, exactly as git stores its name.
  private struct Holder {
    var oid: String
    var name: String
    var isSymbolic: Bool
  }

  private enum BranchVerdict: Equatable {
    case landed(tip: String)
    case work(commits: Int)
    case missing
    case unknown
  }

  /// Delete a subagent's branch if its work is somewhere else (see `verdict`), leaving a
  /// backup ref. `requireNote` (archiving, where the thread can come back) also needs the
  /// noted commit `recreateWorktree` makes the branch again from.
  public static func cleanUpSubagentBranch(
    repo: String, thread: ThreadInfo, landedIn: [String] = [], requireNote: Bool
  ) -> SubagentBranchCleanup {
    guard !removalPending(thread.effectiveWorktreePath), let branch = ownSubagentBranch(thread) else { return .untouched }
    subagentBranchLock.lock()
    defer { subagentBranchLock.unlock() }

    let checkouts = worktrees(repo)
    guard let main = checkouts.first, !isInUse(branch, repo: repo) else { return .untouched }
    let verdict = verdict(on: branch, of: thread, repo: repo, landedIn: landedIn + [main.branch].compactMap { $0 })
    guard case .landed(let tip) = verdict else {
      if case .work(let commits) = verdict { return .kept(commits: commits) }
      return .untouched
    }
    if requireNote {
      let noted = removedWorktreeRefBases(thread.effectiveWorktreePath).contains {
        output(g(repo, ["rev-parse", "--verify", "--quiet", "\($0)/head^{commit}"])) == tip
      }
      guard noted else { return .untouched }
    }
    // Again: comparing can take a while, and a checkout made meanwhile wouldn't move the branch.
    guard !isInUse(branch, repo: repo) else { return .untouched }
    // Both or neither, and only if the branch hasn't moved since it was checked.
    guard refTransaction(repo, [
      "update \(deletedSubagentRefs)\(branch)-\(tip.prefix(12)) \(tip)", "delete refs/heads/\(branch) \(tip)",
    ]) else { return .untouched }
    // As `git branch -d` does. Fails when the branch had no settings, which is the usual case.
    _ = g(repo, ["config", "--local", "--remove-section", "branch.\(branch)"])
    return .deleted
  }

  /// What deleting `threads` would leave on branches or in recovery branches, without
  /// changing anything. Nil when git couldn't say. In order, as the deletion goes: a branch that would be gone no longer
  /// vouches for the next one.
  public static func unmergedSubagentWork(
    repo: String, threads: [ThreadInfo], landedIn: [UUID: [String]]
  ) -> [UnmergedSubagentWork]? {
    let mainBranch = worktrees(repo).first?.branch
    var gone: Set<String> = []
    var found: [UnmergedSubagentWork] = []
    for thread in threads {
      guard let branch = ownSubagentBranch(thread) else { continue }
      let landing = (landedIn[thread.id] ?? []) + [mainBranch].compactMap { $0 }
      var commits = 0
      switch verdict(on: branch, of: thread, repo: repo, landedIn: landing, gone: gone) {
      case .landed: gone.insert(branch)
      case .work(let count): commits = count
      case .missing: break
      case .unknown: return nil
      }
      let path = thread.effectiveWorktreePath
      var uncommitted = false
      if isSubagentCheckout(repo: repo, thread: thread) {
        guard let status = status(path) else { return nil }
        uncommitted = !status.files.isEmpty
        // The agent may have left its branch: what it did since is on another, or on none.
        let current = currentBranch(path)
        if current != branch {
          guard let head = resolveCommit(path) else { return nil }
          switch verdict(on: current, at: head, of: thread, repo: repo, landedIn: landing, gone: gone) {
          case .work(let count): commits = max(commits, count)
          case .landed: break
          case .missing, .unknown: return nil
          }
        }
      } else if entryExists(path) {
        return nil  // not recognizably the subagent's, so no telling what is in it
      } else {
        // Removed earlier with changes in it, and never recreated: they are on the recovery
        // branch its note names.
        uncommitted = removedWorktreeRefBases(path).contains { base in
          output(g(repo, ["symbolic-ref", "--quiet", "--no-recurse", "\(base)/recovery"]))
            .flatMap(recoveryBranch(fromNote:))
            .map { g(repo, ["show-ref", "--verify", "--quiet", "refs/heads/\($0)"]).ok } ?? false
        }
      }
      guard commits > 0 || uncommitted else { continue }
      found.append(UnmergedSubagentWork(title: thread.title, branch: branch, commits: commits, uncommitted: uncommitted))
    }
    return found
  }

  /// Whether the folder at the subagent's worktree path is still the checkout Walrus made for
  /// it. The path alone doesn't say: once the worktree is gone or moved, the user (or another
  /// tool) can put a worktree there, even one of another repository. So this asks the folder
  /// itself, not this repository's list, and looks for the mark left when it was made.
  public static func isSubagentCheckout(repo: String, thread: ThreadInfo) -> Bool {
    guard let branch = ownSubagentBranch(thread) else { return false }
    let path = thread.effectiveWorktreePath
    var info = stat()
    // A link in its place leads to a checkout somewhere else.
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
    guard let top = topLevel(path), canonicalPath(top) == canonicalPath(path),
      let common = gitDir(path, "--git-common-dir"), let expected = gitDir(repo, "--git-common-dir"),
      canonicalPath(common) == canonicalPath(expected),
      let own = gitDir(path, "--git-dir"), canonicalPath(own) != canonicalPath(common)
    else { return false }
    if entryExists(own + "/" + subagentMark) {
      return (try? String(contentsOfFile: own + "/" + subagentMark, encoding: .utf8)) == branch
    }
    // Made before checkouts were marked. Not one Walrus noted removing: whoever put this here
    // since, even on the same branch, it wasn't for the subagent.
    let removed = removedWorktreeRefBases(path).contains {
      g(repo, ["rev-parse", "--verify", "--quiet", "\($0)/head^{commit}"]).ok
    }
    return !removed && currentBranch(path) == branch
  }

  /// Clearing a previous chat's notes would make this look like an unmarked
  /// legacy subagent checkout. An empty mark explicitly rejects that fallback.
  /// A real spawn replaces it with its branch before publishing the thread.
  static func markReplacement(_ path: String, repo: String, bases: [String]) throws(GitError) {
    guard let name = checkedOutBranch(path), name.hasPrefix(subagentBranchPrefix),
      bases.contains(where: { commitID(repo, $0 + "/head") != nil }) else { return }
    guard let own = gitDir(path, "--git-dir"), let common = gitDir(repo, "--git-common-dir"),
      checkoutKey((own as NSString).deletingLastPathComponent) == checkoutKey(common + "/worktrees") else {
      throw GitError("Cannot identify the replacement checkout at \(path).")
    }
    // Any mark already settles whose it is. Recovery can get here twice.
    if entryExists(own + "/" + subagentMark) { return }
    do { try Data().write(to: URL(fileURLWithPath: own + "/" + subagentMark), options: .withoutOverwriting) }
    catch { throw GitError("Cannot protect the new checkout at \(path) from an older chat. \(error.localizedDescription)") }
  }

  /// Note in a checkout's own Git folder, which goes with it, that Walrus made it for the
  /// subagent on `branch`. The agent may switch branches; the mark stays.
  static func markSubagentCheckout(_ path: String, branch: String) {
    guard branch.hasPrefix(subagentBranchPrefix), let own = gitDir(path, "--git-dir") else { return }
    try? branch.write(toFile: own + "/" + subagentMark, atomically: true, encoding: .utf8)
  }

  private static let subagentMark = "walrus-subagent"

  private static func gitDir(_ path: String, _ which: String) -> String? {
    output(g(path, ["rev-parse", "--path-format=absolute", which]))
  }

  /// The branch Walrus made for a subagent that has a worktree of its own.
  private static func ownSubagentBranch(_ thread: ThreadInfo) -> String? {
    guard thread.isSubagent, thread.isWorktree, let branch = thread.branch, branch.hasPrefix(subagentBranchPrefix)
    else { return nil }
    return branch
  }

  /// Whether everything on `branch` (or on `head`, for a detached checkout) is somewhere else. Either each commit is on another local
  /// branch or a tag (the baseline snapshot Walrus committed at the spawn aside), or merging
  /// the branch into one of `landedIn` would change nothing, which a squash merge or a
  /// cherry-pick leaves behind.
  ///
  /// Not accepted: recovery branches (the user's to delete once looked at), remote-tracking
  /// refs (the next `fetch --prune` can drop them), symbolic refs (they can point back at this
  /// very branch), and `git cherry`, which ignores whitespace even inside a string.
  private static func verdict(
    on branch: String?, at head: String? = nil, of thread: ThreadInfo, repo: String, landedIn: [String],
    gone: Set<String> = []
  ) -> BranchVerdict {
    let ref = branch.map { "refs/heads/\($0)" }
    let listed = g(repo, ["for-each-ref", "--format=%(objectname) %(refname) %(symref)", "refs/heads", "refs/tags"])
    guard listed.ok, !listed.truncated else { return .unknown }
    let refs = listed.stdout.split(separator: "\n").compactMap { line -> Holder? in
      let parts = line.split(separator: " ", omittingEmptySubsequences: false)
      guard parts.count >= 2 else { return nil }
      return Holder(oid: String(parts[0]), name: String(parts[1]), isSymbolic: parts.count > 2 && !parts[2].isEmpty)
    }
    // By its stored name. On a disk that ignores case, looking `subagent/x` up also finds the
    // user's `Subagent/X`; then nothing here can be trusted to be about this branch.
    let tip: String
    if let ref {
      let named = refs.filter { $0.name.caseInsensitiveCompare(ref) == .orderedSame }
      if named.isEmpty { return .missing }
      guard named.count == 1, let own = named.first, own.name == ref, !own.isSymbolic else { return .unknown }
      tip = own.oid
    } else if let head {
      tip = head
    } else {
      return .missing
    }

    let holders = refs.filter {
      $0.name != ref && !$0.isSymbolic && !$0.name.hasPrefix("refs/heads/\(deleteBranchPrefix)")
        && !gone.contains(String($0.name.dropFirst("refs/heads/".count)))
    }
    guard let git = Shell.which("git") else { return .unknown }
    let input = ([tip] + holders.map { "^\($0.oid)" }).joined(separator: "\n") + "\n"
    let unique = Shell.runWithInput(
      git, ["--no-replace-objects", "-C", repo, "rev-list", "--parents", "--stdin"], input: input, cwd: nil,
      timeout: 30, env: Shell.gitEnvironment())
    guard unique.ok, !unique.truncated else { return .unknown }
    let only = unique.stdout.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
      .filter { !isBaselineSnapshot($0, of: thread) }
    if only.isEmpty { return .landed(tip: tip) }

    let targets = holders.filter { holder in landedIn.contains { "refs/heads/\($0)" == holder.name } }
    if targets.contains(where: { mergeAddsNothing(tip, to: $0.oid, repo: repo) }) { return .landed(tip: tip) }
    return .work(commits: only.count)
  }

  /// Whether merging `commit` into `target` would leave `target`'s files exactly as they are.
  /// Merged in an empty repository that only borrows this one's objects: a merge driver set up
  /// here ("ours") could drop the commit's changes and make them look like nothing.
  private static func mergeAddsNothing(_ commit: String, to target: String, repo: String) -> Bool {
    guard let git = Shell.which("git"), let common = gitDir(repo, "--git-common-dir"),
      let tree = output(g(repo, ["--no-replace-objects", "rev-parse", "--verify", "--quiet", "\(target)^{tree}"]))
    else { return false }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-merge-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: scratch) }
    var env = Shell.gitEnvironment()
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_ATTR_NOSYSTEM"] = "1"
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    func run(_ args: [String]) -> Shell.Result {
      Shell.capture(git, args, env: env, cwd: nil, timeout: 60, input: nil)
    }
    guard run(["init", "-q", "--bare", "--template=", scratch]).ok,
      (try? FileManager.default.createDirectory(atPath: scratch + "/objects/info", withIntermediateDirectories: true)) != nil,
      (try? (common + "/objects\n").write(toFile: scratch + "/objects/info/alternates", atomically: true, encoding: .utf8)) != nil
    else { return false }
    // `/dev/null`: the user's own attributes file is read even with no configuration.
    return output(run([
      "-c", "core.attributesFile=/dev/null", "-C", scratch, "merge-tree", "--write-tree", "--no-messages", target, commit,
    ])) == tree
  }

  /// `commit` (its ID, then its parents) is the snapshot of the parent's uncommitted edits a
  /// spawn committed on top of the base. The parent's work, not the subagent's.
  private static func isBaselineSnapshot(_ commit: [String], of thread: ThreadInfo) -> Bool {
    guard let base = thread.worktreeBaseSHA, let baseline = thread.worktreeBaselineSHA, base != baseline
    else { return false }
    return commit == [baseline, base]
  }

  /// Checked out somewhere, or about to be written by an operation. Unreadable counts as yes.
  private static func isInUse(_ branch: String, repo: String) -> Bool {
    let checkouts = worktrees(repo)
    return checkouts.isEmpty || checkouts.contains { $0.branch?.caseInsensitiveCompare(branch) == .orderedSame }
      || isReservedByOperation(branch, repo: repo)
  }

  /// A rebase or bisect under way in any checkout will write `branch` when it ends, though
  /// that checkout reads as detached meanwhile. Unreadable counts as yes.
  private static func isReservedByOperation(_ branch: String, repo: String) -> Bool {
    guard let common = output(g(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"])) else { return true }
    let fm = FileManager.default
    let linked = (try? fm.contentsOfDirectory(atPath: common + "/worktrees")) ?? []
    for dir in [common] + linked.map({ common + "/worktrees/" + $0 }) {
      for file in ["rebase-merge/head-name", "rebase-merge/update-refs", "rebase-apply/head-name", "BISECT_START"] {
        let path = dir + "/" + file
        guard fm.fileExists(atPath: path) else { continue }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return true }
        if text.range(of: branch, options: .caseInsensitive) != nil { return true }
      }
    }
    return false
  }
}
