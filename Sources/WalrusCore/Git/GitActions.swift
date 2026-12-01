import Foundation

/// Git write actions used by the diff panel: commit, push, merge, worktree cleanup, PRs.
/// Synchronous: call off the main thread.
extension Git {
  private static func g(_ cwd: String, _ args: [String], timeout: TimeInterval = 30) -> Shell.Result {
    Shell.run(["git", "-c", "core.quotepath=off", "-C", cwd] + args, timeout: timeout)
  }

  private static func fail(_ r: Shell.Result) -> GitError {
    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let o = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return GitError(e.isEmpty ? (o.isEmpty ? "git failed (exit \(r.status))" : o) : e)
  }

  /// `origin/feat` style upstream of the current branch, nil when none.
  public static func currentUpstream(_ cwd: String) -> String? {
    let r = g(cwd, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
    let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// Push the current branch; sets upstream on `origin` (or the only remote) when none exists.
  public static func push(_ cwd: String) -> Result<String, GitError> {
    guard let branch = currentBranch(cwd) else { return .failure(GitError("detached HEAD: nothing to push")) }
    if currentUpstream(cwd) != nil {
      let r = g(cwd, ["push"], timeout: 120)
      return r.ok ? .success(summary(r)) : .failure(fail(r))
    }
    let remotes = g(cwd, ["remote"]).stdout.split(separator: "\n").map(String.init)
    guard let remote = remotes.contains("origin") ? "origin" : remotes.first else {
      return .failure(GitError("no git remote configured"))
    }
    let r = g(cwd, ["push", "--set-upstream", remote, branch], timeout: 120)
    return r.ok ? .success(summary(r)) : .failure(fail(r))
  }

  private static func summary(_ r: Shell.Result) -> String {
    (r.stderr + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Base branch for merges/PRs: origin/HEAD target, else main, else master (local).
  public static func baseBranch(_ cwd: String) -> String? {
    let r = g(cwd, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
    var s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if r.ok, s.hasPrefix("origin/") {
      s = String(s.dropFirst(7))
      if !s.isEmpty { return s }
    }
    for b in ["main", "master"] where g(cwd, ["rev-parse", "--verify", "--quiet", "refs/heads/\(b)"]).ok {
      return b
    }
    return nil
  }

  /// Path of the main checkout (first entry of `git worktree list`).
  public static func mainWorktreePath(_ cwd: String) -> String? {
    worktrees(cwd).first?.path
  }

  /// True when the work tree has uncommitted changes to tracked files or untracked files.
  public static func isDirty(_ cwd: String) -> Bool {
    let r = g(cwd, ["status", "--porcelain"])
    return !r.ok || !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Merge `branch` into `base` inside the MAIN checkout, without ever switching its branch:
  /// only runs when the main checkout is already on `base` and clean.
  public static func mergeIntoBase(mainRepo: String, branch: String, base: String)
    -> Result<String, GitError>
  {
    guard let cur = currentBranch(mainRepo) else {
      return .failure(GitError("The main checkout is on a detached HEAD."))
    }
    guard cur == base else {
      return .failure(
        GitError(
          "The main checkout is on '\(cur)', not '\(base)'. Switch it to '\(base)' (or merge via a pull request); walrus never changes your main checkout's branch."
        ))
    }
    let dirty = g(mainRepo, ["status", "--porcelain", "--untracked-files=no"])
    guard dirty.ok, dirty.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return .failure(GitError("The main checkout has uncommitted changes; commit or stash them first."))
    }
    let r = g(mainRepo, ["merge", "--no-ff", "--no-edit", branch], timeout: 120)
    if r.ok { return .success(summary(r)) }
    _ = g(mainRepo, ["merge", "--abort"])
    return .failure(fail(r))
  }

  /// Remove a thread's worktree directory but keep its branch, so committed work stays reachable
  /// after the thread is deleted. Uncommitted and untracked changes live only in the directory, so
  /// when there are any they're first saved as a commit on a new `walrus-wt-delete-<n>` branch
  /// (the thread's own branch is left as it was). Returns that branch's name, nil when the
  /// worktree was clean. Refuses (leaving everything in place) when `path` isn't a linked
  /// worktree, so the user's own checkout can never go, and whenever the changes can't be saved.
  public static func removeWorktreeKeepingBranch(path: String) -> Result<String?, GitError> {
    let wts = worktrees(path)
    guard let main = wts.first else { return .failure(GitError("not a git worktree")) }
    let target = realPath(path)
    guard realPath(main.path) != target,
      wts.dropFirst().contains(where: { !$0.isBare && realPath($0.path) == target })
    else { return .failure(GitError("not a linked worktree")) }
    guard isDirty(path) else {
      return removeWorktree(repo: main.path, path: path).map { nil }
    }
    switch saveToDeleteBranch(path) {
    case .failure(let e):
      return .failure(GitError("Couldn't save uncommitted changes, so the worktree was kept: \(e.message)"))
    case .success(let branch):
      // Forced only because git won't remove a dirty tree; everything is in `branch` now.
      return removeWorktree(repo: main.path, path: path, force: true).map { branch }
    }
  }

  static let deleteBranchPrefix = "walrus-wt-delete-"

  /// Commit the whole working tree (untracked files too, ignored ones not) on top of HEAD as a new
  /// `walrus-wt-delete-<n>` branch, without touching HEAD, the index or the current branch: it's
  /// built in a throwaway index, and `commit-tree` runs no hooks that could block it.
  private static func saveToDeleteBranch(_ path: String) -> Result<String, GitError> {
    let headR = g(path, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
    let head = headR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard headR.ok, !head.isEmpty else { return .failure(GitError("no commit to build on")) }
    let index = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-wt-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    func gi(_ args: [String]) -> Shell.Result {
      Shell.run(
        ["env", "GIT_INDEX_FILE=\(index)", "git", "-c", "core.quotepath=off", "-C", path] + args,
        timeout: 60)
    }
    for args in [["read-tree", head], ["add", "-A"]] {
      let r = gi(args)
      guard r.ok else { return .failure(fail(r)) }
    }
    let treeR = gi(["write-tree"])
    let tree = treeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard treeR.ok, !tree.isEmpty else { return .failure(fail(treeR)) }
    let from = currentBranch(path).map { " on \($0)" } ?? ""
    let msg = "WIP: uncommitted changes\(from) from a deleted Walrus thread"
    let commitR = g(path, ["commit-tree", tree, "-p", head, "-m", msg])
    let commit = commitR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard commitR.ok, !commit.isEmpty else { return .failure(fail(commitR)) }
    // Next free number; `update-ref <ref> <new> ""` only creates, so a race just retries.
    for _ in 0..<5 {
      let name = deleteBranchPrefix + String(nextDeleteBranchNumber(path))
      if g(path, ["update-ref", "refs/heads/\(name)", commit, ""]).ok { return .success(name) }
    }
    return .failure(GitError("couldn't create a \(deleteBranchPrefix)<n> branch"))
  }

  /// One past the highest existing `walrus-wt-delete-<n>`, so numbers are never reused.
  static func nextDeleteBranchNumber(_ path: String) -> Int {
    let r = g(path, ["for-each-ref", "--format=%(refname:short)", "refs/heads/\(deleteBranchPrefix)*"])
    let used = r.stdout.split(separator: "\n").compactMap {
      Int($0.trimmingCharacters(in: .whitespaces).dropFirst(deleteBranchPrefix.count))
    }
    return (used.max() ?? 0) + 1
  }

  /// Symlink-free path: git reports realpaths (/private/var/... for /var/...).
  private static func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
  }

  /// Remove a worktree and delete its branch. Refuses when dirty unless `force`.
  public static func removeWorktreeAndBranch(
    repo: String, path: String, branch: String?, force: Bool
  ) -> Result<Void, GitError> {
    if !force, isDirty(path) {
      return .failure(GitError("The worktree has uncommitted changes. Commit them or force removal."))
    }
    if case .failure(let e) = removeWorktree(repo: repo, path: path, force: force) { return .failure(e) }
    if let branch, !branch.isEmpty {
      let r = g(repo, ["branch", force ? "-D" : "-d", branch])
      if !r.ok {
        return .failure(GitError("Worktree removed, but branch '\(branch)' was kept: \(fail(r).message)"))
      }
    }
    return .success(())
  }

  /// Commits on `branch` not on `base`.
  public static func commitsAhead(_ cwd: String, base: String, branch: String) -> Int {
    Int(g(cwd, ["rev-list", "--count", "\(base)..\(branch)"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
  }

  /// Diff text to describe a commit: staged changes, or all changes (tracked + untracked) when
  /// nothing is staged. Capped at `maxBytes`.
  public static func diffForCommitMessage(_ cwd: String, maxBytes: Int = 60_000) -> String {
    guard let root = topLevel(cwd) else { return "" }
    let files = changedFiles(root)
    let hasStaged = files.contains { $0.area == .staged }
    var text: String
    if hasStaged {
      text = g(root, ["diff", "--cached", "--no-color", "-M"]).stdout
    } else {
      let hasHead = g(root, ["rev-parse", "--verify", "--quiet", "HEAD"]).ok
      text = hasHead ? g(root, ["diff", "HEAD", "--no-color", "-M"]).stdout : ""
      for f in files where f.area == .untracked && text.utf8.count < maxBytes {
        text += g(root, ["diff", "--no-index", "--no-color", "--", "/dev/null", f.path]).stdout
      }
    }
    if text.utf8.count > maxBytes {
      text = String(decoding: Array(text.utf8.prefix(maxBytes)), as: UTF8.self) + "\n[diff truncated]\n"
    }
    return text
  }
}

// MARK: - Commit message generation

public enum CommitMessageAI {
  public static let prompt =
    "Write a concise conventional commit message (subject ≤ 72 chars, optional body) for this diff. Output only the message."

  /// One-shot print-mode command lines to try in order, per agent id.
  public static func commands(agent: String) -> [[String]] {
    switch agent {
    case "claude": [["claude", "-p", "--model", "haiku", prompt], ["claude", "-p", prompt]]
    case "codex": [["codex", "exec", prompt]]
    case "agy": [["agy", "-p", prompt]]
    default: [["claude", "-p", prompt]]
    }
  }

  /// Strip code fences / surrounding quotes the model may add.
  public static func clean(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("```") {
      var lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      lines.removeFirst()
      if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
      s = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return s
  }

  public static func generate(agent: String, cwd: String, diff: String, timeout: TimeInterval = 60)
    -> Result<String, GitError>
  {
    guard !diff.isEmpty else { return .failure(GitError("No changes to describe.")) }
    var lastErr = "agent CLI not found"
    for cmd in commands(agent: agent) {
      guard let exe = Shell.which(cmd[0]) else { lastErr = "'\(cmd[0])' not found in PATH"; continue }
      let r = Shell.runWithInput(exe, Array(cmd.dropFirst()), input: diff, cwd: cwd, timeout: timeout)
      let out = clean(r.stdout)
      if r.ok, !out.isEmpty { return .success(out) }
      lastErr = r.status == 124 ? "timed out" : (r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
      if lastErr.isEmpty { lastErr = "no output (exit \(r.status))" }
    }
    return .failure(GitError(lastErr))
  }
}

// MARK: - Pull requests

extension GitHub {
  /// `gh pr create --fill --head <branch>`; returns the PR URL. Fails soft with a message.
  public static func createPR(repo: String, branch: String, base: String?) -> Result<String, GitError> {
    guard Shell.which("gh") != nil else {
      return .failure(GitError("GitHub CLI (gh) not found. Install it with `brew install gh`."))
    }
    var args = ["gh", "pr", "create", "--fill", "--head", branch]
    if let base { args += ["--base", base] }
    let r = Shell.run(args, cwd: repo, timeout: 60)
    let out = (r.stdout + "\n" + r.stderr)
    let url = out.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      .last { $0.hasPrefix("https://") && $0.contains("/pull/") }
    if let url { return .success(url) }  // also covers "already exists" messages
    return .failure(GitError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}

extension Shell {
  /// Like `run` but feeds `input` on stdin. Single deadline; kills the child on timeout.
  public static func runWithInput(
    _ exe: String, _ args: [String], input: String, cwd: String?, timeout: TimeInterval
  ) -> Result {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = environment
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let inp = Pipe(), out = Pipe(), err = Pipe()
    p.standardInput = inp
    p.standardOutput = out
    p.standardError = err
    let lock = NSLock()
    var outData = Data(), errData = Data()
    let drained = DispatchGroup()
    for (pipe, isOut) in [(out, true), (err, false)] {
      drained.enter()
      pipe.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        if chunk.isEmpty { h.readabilityHandler = nil; drained.leave(); return }
        lock.lock()
        if isOut { outData.append(chunk) } else { errData.append(chunk) }
        lock.unlock()
      }
    }
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch {
      out.fileHandleForReading.readabilityHandler = nil
      err.fileHandleForReading.readabilityHandler = nil
      return Result(status: 126, stdout: "", stderr: error.localizedDescription)
    }
    let data = Data(input.utf8)
    DispatchQueue.global().async {
      try? inp.fileHandleForWriting.write(contentsOf: data)
      try? inp.fileHandleForWriting.close()
    }
    var timedOut = false
    let deadline = DispatchTime.now() + timeout
    if exited.wait(timeout: deadline) == .timedOut {
      timedOut = true
      p.terminate()
      if exited.wait(timeout: .now() + 1) == .timedOut {
        kill(p.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + 1)
      }
    }
    _ = drained.wait(timeout: timedOut ? .now() + 0.2 : .now() + 2)
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    lock.lock()
    defer { lock.unlock() }
    return Result(
      status: timedOut ? 124 : p.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self))
  }
}
