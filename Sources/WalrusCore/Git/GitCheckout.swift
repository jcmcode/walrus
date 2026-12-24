import Foundation

extension Git {
  package struct Branch: Equatable, Sendable {
    package let name: String
    package let tip: String
    package let remote: Bool

    package var localName: String {
      remote ? String(name.drop(while: { $0 != "/" }).dropFirst()) : name
    }
  }

  /// The checkout and refs shown to the user. Re-read both after confirmation, including
  /// the checkout's path (a missing linked worktree can leave a parent repo in its place).
  package struct Checkouts: Sendable {
    package let current: GitWorktree
    package let trees: [GitWorktree]
    package let branches: [Branch]
    let gitDir: String
  }

  private static func checkoutGit(_ cwd: String, _ args: [String]) -> Shell.Result {
    Shell.runBytes(
      ["git", "-C", cwd, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
       "-c", "core.quotePath=false"] + args, env: Shell.gitEnvironment()).result
  }

  package static func checkouts(_ cwd: String) throws(GitError) -> Checkouts {
    let root = try checked(checkoutGit(cwd, ["rev-parse", "--show-toplevel"]))
    let dir = try checked(checkoutGit(cwd, ["rev-parse", "--absolute-git-dir"]))
    let listed = parseWorktrees(try checked(checkoutGit(cwd, ["worktree", "list", "--porcelain", "-z"])))
    let trees = placingMainFolder(listed, seenFrom: cwd)
      .filter { !$0.isBare }
    guard let current = trees.first(where: { $0.path == root && !$0.isPrunable }) else {
      throw GitError("Git couldn't verify the checkout at \(root).")
    }
    let refs = try checked(checkoutGit(cwd, [
      "for-each-ref", "--sort=-committerdate", "--format=%(objectname) %(refname) %(symref)%00%(upstream)",
      "refs/heads/", "refs/remotes/",
    ]))
    var local: [Branch] = [], remote: [Branch] = []
    var tracked = Set<String>()
    for line in refs.split(separator: "\n") {
      let columns = line.split(separator: "\0", omittingEmptySubsequences: false)
      guard columns.count == 2 else { continue }
      let fields = columns[0].split(separator: " ")
      guard fields.count == 2 else { continue }  // omit symbolic refs such as origin/HEAD
      let ref = fields[1], tip = String(fields[0])
      if ref.hasPrefix("refs/heads/") {
        if !columns[1].isEmpty { tracked.insert(String(columns[1])) }
        local.append(Branch(name: String(ref.dropFirst(11)), tip: tip, remote: false))
      } else if ref.hasPrefix("refs/remotes/") {
        remote.append(Branch(name: String(ref.dropFirst(13)), tip: tip, remote: true))
      }
    }
    let names = Set(local.map(\.name))
    let available = remote.filter {
      !$0.localName.isEmpty && !names.contains($0.localName) && !tracked.contains("refs/remotes/" + $0.name)
    }
    return Checkouts(current: current, trees: trees, branches: local + available, gitDir: dir)
  }

  package static func checkoutDirty(_ path: String) -> Bool? {
    let result = checkoutGit(path, ["--no-optional-locks", "status", "--porcelain", "-z"])
    return result.ok ? !result.stdout.isEmpty : nil
  }

  /// `--branch` expands @{-1}. Only a literal name can be confirmed.
  private static func validate(_ name: String, in cwd: String) throws(GitError) {
    guard !name.isEmpty, !name.hasPrefix("-"), !name.utf8.contains(0), !name.contains("@{"),
      checkoutGit(cwd, ["check-ref-format", "--branch", name]).ok
    else { throw GitError("“\(name)” isn't a valid Git branch name.") }
  }

  private static func recheck(_ cwd: String, _ shown: Checkouts, branch: Branch?, name: String?) throws(GitError) {
    if let name { try validate(name, in: cwd) }
    let fresh = try checkouts(cwd)
    guard shown.current == fresh.current, shown.gitDir == fresh.gitDir,
      branch.map({ fresh.branches.contains($0) }) ?? !fresh.branches.contains(where: { !$0.remote && $0.name == name })
    else { throw GitError("The checkout or branch changed. Open the switcher again and review it.") }
    if let name, let tree = fresh.trees.first(where: { $0.branch == name }) {
      throw GitError("“\(name)” is checked out at \(tree.path). Go to that worktree instead.")
    }
    if let operation = inProgressOperations.first(where: {
      FileManager.default.fileExists(atPath: fresh.gitDir + "/" + $0)
    }) {
      throw GitError("Finish or abort the Git operation (\(operation)) before changing branches.")
    }
  }

  package static func switchBranch(_ cwd: String, to branch: Branch, reviewed: Checkouts) throws(GitError) {
    try recheck(cwd, reviewed, branch: branch, name: branch.localName)
    let args = branch.remote
      ? ["--track", "--create", branch.localName, "--", "refs/remotes/" + branch.name]
      : ["--", branch.name]
    try switchTo(cwd, args)
  }

  /// `start` is a full commit ID, never a name; without one the branch starts at HEAD.
  package static func createBranch(
    _ cwd: String, named name: String, start: String? = nil, reviewed: Checkouts
  ) throws(GitError) {
    try recheck(cwd, reviewed, branch: nil, name: name)
    try switchTo(cwd, ["--create", name] + (start.map { [$0] } ?? []))
  }

  /// Checks out `commit`, a full commit ID, without a branch.
  package static func checkoutDetached(_ cwd: String, at commit: String, reviewed: Checkouts) throws(GitError) {
    try recheck(cwd, reviewed, branch: nil, name: nil)
    try switchTo(cwd, ["--detach", commit])
  }

  private static func switchTo(_ cwd: String, _ args: [String]) throws(GitError) {
    // Git normally overwrites ignored files. Keep those too, and preserve Git's list of
    // obstructing paths and instructions for resolving a refusal.
    _ = try checked(checkoutGit(cwd, ["switch", "--no-guess", "--no-overwrite-ignore", "--no-recurse-submodules"] + args))
  }

  /// Same destination and setup receipt as New Thread. An existing branch and a new
  /// branch are distinct requests here, so never fall back from one to the other. A new
  /// branch starts at `start` (a full commit ID), or at this checkout's HEAD.
  package static func newWorktree(
    _ cwd: String, repo: String, root: String, name: String, existing: Branch?, start: String? = nil, reviewed: Checkouts
  ) throws(GitError) -> (path: String, start: String?, token: FreshWorktrees.Token?) {
    try recheck(cwd, reviewed, branch: existing, name: name)
    guard let head = reviewed.current.head, !head.allSatisfy({ $0 == "0" }),
      existing.map({ !$0.remote && $0.name == name }) ?? true,
      let projectRoot = topLevel(repo), reviewed.trees.contains(where: { $0.path == projectRoot })
    else { throw GitError("Couldn't verify the project and branch for the new worktree.") }
    let path = worktreePath(repo: repo, branch: name, root: root)
    guard !FileManager.default.fileExists(atPath: path) else {
      throw GitError("The worktree destination already exists at \(path).")
    }
    let first = start ?? head
    // Made on its own, so that a checkout that fails (a filter) leaves no branch behind, and a
    // name someone else took meanwhile is never deleted for it.
    if existing == nil { _ = try checked(checkoutGit(cwd, ["branch", "--no-track", "--", name, first])) }
    let added = checkoutGit(cwd, ["worktree", "add", "--", path, name])
    guard added.ok else {
      // After a timeout the checkout may still be going on.
      if existing == nil, added.status != 124, !worktrees(cwd).contains(where: { $0.branch == name }) {
        _ = checkoutGit(cwd, ["update-ref", "--no-deref", "-d", "refs/heads/" + name, first])
      }
      throw fail(added)
    }
    return (path, existing == nil ? first : nil, FreshWorktrees.note(path))
  }
}
