import Foundation

/// Git write actions used by the diff panel: commit, push, merge, worktree cleanup, PRs.
/// Synchronous: call off the main thread.
extension Git {
  static func g(_ cwd: String, _ args: [String], timeout: TimeInterval = 30) -> Shell.Result {
    Shell.run(["git", "-c", "core.quotepath=off", "-C", cwd] + args, timeout: timeout)
  }

  static func fail(_ r: Shell.Result) -> GitError {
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

  /// Keep the original branch. A recovery branch anchors detached HEAD and saves the working
  /// tree, with a separate parent for the staged tree when both versions are needed.
  public static func removeWorktreeKeepingBranch(path: String) -> Result<String?, GitError> {
    let wts = worktrees(path)
    guard let main = wts.first else { return .failure(GitError("not a git worktree")) }
    let target = realPath(path)
    guard realPath(main.path) != target,
      let wt = wts.dropFirst().first(where: { !$0.isBare && realPath($0.path) == target })
    else { return .failure(GitError("not a linked worktree")) }
    guard !wt.isLocked else { return .failure(GitError("Unlock the worktree before removing it.")) }
    guard let head = wt.head, wt.isDetached || wt.branch != nil else {
      return .failure(GitError("Check out a commit before removing the worktree."))
    }

    var savedBranch: String?
    do throws(GitError) {
      let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
      let writeStagedTree = ["-c", "core.hooksPath=/dev/null", "write-tree"]
      let staged = try checked(g(path, writeStagedTree))
      let working = try workingTreeForRemoval(path, headTree: headTree)
      let dirty = staged != headTree || working != staged
      if dirty || wt.isDetached {
        var commit = head
        if staged != headTree && staged != working {
          let msg = "WIP: staged changes from a deleted Walrus thread"
          commit = try checked(g(path, ["commit-tree", staged, "-p", head, "-m", msg]))
        }
        if dirty {
          let from = wt.branch.map { " on \($0)" } ?? ""
          let msg = "WIP: uncommitted changes\(from) from a deleted Walrus thread"
          commit = try checked(g(path, ["commit-tree", working, "-p", commit, "-m", msg]))
        }
        let name = try createDeleteBranch(path, commit: commit)
        savedBranch = name

        // Ref creation can run hooks, and an editor or another Git process can change the
        // checkout during the save. Compare contents, even if the porcelain status is identical.
        guard try workingTreeForRemoval(path, headTree: headTree) == working,
          try checked(g(path, writeStagedTree)) == staged,
          try checked(g(path, ["rev-parse", "--verify", "refs/heads/\(name)"])) == commit
        else { throw GitError("Changes were made during the save. Review the worktree and retry.") }
      }
      guard worktrees(main.path).contains(where: {
        $0.path == wt.path && $0.head == head && $0.branch == wt.branch && !$0.isLocked
      }) else { throw GitError("The worktree or its HEAD changed. Review it before retrying.") }
      // Git has no atomic compare-and-remove. Keep the final identity check next to removal.
      let remove = ["-c", "status.showUntrackedFiles=all", "worktree", "remove"]
      _ = try checked(g(main.path, remove + (dirty ? ["--force"] : []) + ["--", target]))
      return .success(savedBranch)
    } catch {
      let saved = savedBranch.map { " The recovery branch is \($0)." } ?? ""
      return .failure(GitError("Worktree kept. \(error.message)\(saved)"))
    }
  }

  static let deleteBranchPrefix = "walrus-wt-delete-"

  private static func checked(_ r: Shell.Result) throws(GitError) -> String {
    guard r.ok else { throw fail(r) }
    // Paths may end in CR or LF. Drop only Git's terminating LF, even after a CR.
    let bytes = r.stdout.utf8
    return bytes.last == 10 ? String(decoding: bytes.dropLast(), as: UTF8.self) : r.stdout
  }

  /// A fresh index hashes files tracked by either HEAD or the live index, plus nonignored
  /// untracked files. Neither cached stat information nor status settings can hide edits.
  private static func workingTreeForRemoval(_ path: String, headTree: String) throws(GitError) -> String {
    let sparse = try checked(g(path, ["config", "--type=bool", "--default=false", "--get", "core.sparseCheckout"]))
    guard sparse == "false" else {
      throw GitError("Save your work and disable sparse checkout before retrying removal.")
    }
    let gitDir = try checked(g(path, ["rev-parse", "--absolute-git-dir"]))
    let operations = ["MERGE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_START"]
    guard !operations.contains(where: { FileManager.default.fileExists(atPath: gitDir + "/" + $0) }) else {
      throw GitError("Finish or abort the Git operation in this worktree before retrying removal.")
    }
    // Deinitialized submodules can still have local-only commits in this worktree's git dir.
    guard !FileManager.default.fileExists(atPath: gitDir + "/modules") else {
      throw GitError("Back up the worktree's local submodule repositories and remove the worktree manually.")
    }
    let index = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-wt-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    let tempGit = ["GIT_INDEX_FILE=\(index)", "git", "-C", path, "-c", "core.hooksPath=/dev/null",
                   "-c", "core.splitIndex=false", "-c", "core.fsmonitor=false", "-c", "core.ignoreStat=false"]
    func gi(_ args: [String]) throws(GitError) -> String {
      try checked(Shell.run(["env"] + tempGit + args, timeout: 60))
    }
    _ = try gi(["read-tree", headTree])
    // Overlay live entries, including intent-to-add. A staged deletion leaves its HEAD path
    // tracked here so even a newly ignored working copy is saved. Git C-quotes raw path bytes
    // for the line-oriented --index-info format.
    let stagedEntries = g(path, ["-c", "core.quotePath=true", "ls-files", "--stage"])
    guard stagedEntries.ok else { throw fail(stagedEntries) }
    _ = try checked(Shell.runWithInput("/usr/bin/env", tempGit + ["update-index", "--index-info"],
      input: stagedEntries.stdout, cwd: path, timeout: 60))
    _ = try gi(["add", "-A"])
    // A gitlink records only a commit ID. Removing a populated submodule or embedded repo
    // could discard its files, index and even its object database.
    let entries = try gi(["ls-files", "--stage", "-z"])
    for entry in entries.split(separator: "\0") where entry.hasPrefix("160000 ") {
      guard let tab = entry.firstIndex(of: "\t") else { throw GitError("Couldn't identify a submodule.") }
      let child = String(entry[entry.index(after: tab)...])
      let contents = try? FileManager.default.contentsOfDirectory(atPath: path + "/" + child)
      guard contents?.isEmpty == true else {
        throw GitError("Back up the submodule or embedded repository at '\(child)' and remove it manually.")
      }
    }
    try checkForNestedRepositories(in: path)
    return try gi(["write-tree"])
  }

  /// Git can index a nested repository's files as ordinary blobs and omit its .git entirely.
  /// Check the checkout itself, including ignored directories, on each snapshot and recheck.
  private static func checkForNestedRepositories(in path: String) throws(GitError) {
    // A physical walk never follows directory symlinks. Prune only the root's own .git.
    let scan = Shell.run(
      ["/usr/bin/find", "-P", ".", "-path", "./.git", "-prune", "-o", "-iname", ".git", "-print0", "-quit"],
      cwd: path, timeout: 60)
    if let marker = scan.stdout.split(separator: "\0").first {
      throw GitError("Found nested Git metadata at '\(marker)'. Move the nested repository before retrying, "
        + "or back it up and remove the worktree manually.")
    }
    guard scan.ok else {
      let detail = scan.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw GitError("Couldn't finish checking for nested repositories. Check directory access and retry."
        + (detail.isEmpty ? "" : "\n\(detail)"))
    }
  }

  /// Both the index and the files on disk must match the commit before unattended cleanup.
  private static func worktreeMatchesHead(_ path: String, head: String) throws(GitError) -> Bool {
    let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
    let index = try checked(g(path, ["-c", "core.hooksPath=/dev/null", "write-tree"]))
    guard index == headTree else { return false }
    return try workingTreeForRemoval(path, headTree: headTree) == headTree
  }

  /// Undo a checkout acquired for an abandoned spawn. Even a checkout hook can leave
  /// local work, so only discard a pristine checkout and compare-and-delete its original ref.
  package static func discardUnusedWorktree(_ wt: NewWorktree) -> Result<Void, GitError> {
    let target = realPath(wt.path)
    let trees = worktrees(wt.repo)
    let kept = GitError("Couldn't verify that the new checkout and branch are safe to discard.")
    do throws(GitError) {
      guard !trees.isEmpty, !trees.contains(where: { $0.branch == wt.branch && $0.path != target }) else {
        throw kept
      }
      if let checkout = trees.first(where: { $0.path == target }) {
        guard checkout.branch == wt.branch, checkout.head == wt.head, !checkout.isLocked else { throw kept }
        let ignored = try checked(g(wt.path, ["ls-files", "-z", "--others", "--ignored", "--exclude-standard"]))
        guard ignored.isEmpty, try worktreeMatchesHead(wt.path, head: wt.head),
          worktrees(wt.repo).contains(checkout)
        else { throw kept }
        _ = try checked(g(wt.repo, ["-c", "status.showUntrackedFiles=all", "worktree", "remove", "--", wt.path]))
      }
      let remaining = worktrees(wt.repo)
      guard !remaining.isEmpty, !remaining.contains(where: { $0.branch == wt.branch }) else { throw kept }
      _ = try checked(g(wt.repo, ["update-ref", "--no-deref", "-d", "refs/heads/\(wt.branch)", wt.head]))
      return .success(())
    } catch {
      return .failure(GitError("\(error.message) Inspect branch '\(wt.branch)' and worktree \(wt.path)."))
    }
  }

  private static func createDeleteBranch(_ path: String, commit: String) throws(GitError) -> String {
    // An empty expected old value ensures a concurrent cleanup cannot overwrite a branch.
    for _ in 0..<5 {
      let name = deleteBranchPrefix + String(try nextDeleteBranchNumber(path))
      if g(path, ["update-ref", "refs/heads/\(name)", commit, ""]).ok { return name }
    }
    throw GitError("Couldn't create a \(deleteBranchPrefix)<n> branch. Check the repository's refs before retrying.")
  }

  /// One past the highest existing `walrus-wt-delete-<n>`, so numbers are never reused.
  private static func nextDeleteBranchNumber(_ path: String) throws(GitError) -> Int {
    let refs = try checked(g(path, ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads/\(deleteBranchPrefix)*"]))
    let last = refs.split(separator: "\n").reduce(0) { highest, name in
      max(highest, Int(name.dropFirst(deleteBranchPrefix.count)) ?? 0)
    }
    guard last < Int.max else { throw GitError("No recovery branch number is available.") }
    return last + 1
  }

  /// Symlink-free path: git reports realpaths (/private/var/... for /var/...).
  private static func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
  }

  /// Unattended cleanup must preserve local work even when Git reports a clean checkout.
  public static func removeWorktreeAndBranch(
    repo: String, path: String, branch: String?, force: Bool
  ) -> Result<Void, GitError> {
    if force {
      if case .failure(let error) = removeWorktree(repo: repo, path: path, force: true) { return .failure(error) }
    } else {
      do throws(GitError) {
        let target = realPath(path)
        guard let checkout = worktrees(repo).dropFirst().first(where: { $0.path == target }),
          let head = checkout.head, let current = checkout.branch, !checkout.isLocked,
          branch == nil || branch == "" || branch == current
        else { throw GitError("Worktree kept. Check its branch, HEAD and lock status before removing it.") }
        guard try worktreeMatchesHead(path, head: head) else {
          throw GitError("The worktree has uncommitted changes. Commit them or force removal.")
        }
        guard worktrees(repo).contains(checkout) else {
          throw GitError("The worktree or its HEAD changed during cleanup. Review it before retrying.")
        }
        _ = try checked(g(repo, ["-c", "status.showUntrackedFiles=all", "worktree", "remove", "--", path]))
      } catch {
        return .failure(error)
      }
    }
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
    guard maxBytes > 0, let root = topLevel(cwd) else { return "" }
    let files = changedFiles(root)
    let hasStaged = files.contains { $0.area == .staged }
    var text: String
    if hasStaged {
      text = g(root, ["diff", "--cached", "--no-color", "-M"]).stdout
    } else {
      let hasHead = g(root, ["rev-parse", "--verify", "--quiet", "HEAD"]).ok
      text = hasHead ? g(root, ["diff", "HEAD", "--no-color", "-M"]).stdout : ""
      for f in files where f.area == .untracked && text.utf8.count < maxBytes {
        text += untrackedDiff(root, path: f.path)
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

  /// Stands in for "instruction + diff" in an argv, for CLIs that take the whole prompt from
  /// their `-p` argument and ignore stdin (Grok).
  public static let combinedPromptArg = "{prompt+diff}"
  /// Argv has to fit macOS's ~1 MB ARG_MAX (bytes, shared with the environment), so a diff
  /// passed inline is capped in UTF-8 bytes with plenty of headroom.
  static let inlineDiffLimit = 200_000
  /// CLIs that run from Walrus's scratch folder rather than the repo: they get everything on
  /// stdin, and Cursor's `--trust` would otherwise mark the user's repo trusted for good.
  static let scratchDirCommands: Set<String> = ["cursor-agent"]
  static var scratchDir: URL { Paths.supportDir.appendingPathComponent("commit-message") }

  /// One-shot print-mode command lines to try in order, per agent id. Commands that carry
  /// `prompt` get the diff on stdin; commands without it get instruction and diff together on
  /// stdin (Cursor reads stdin only when there is no positional prompt).
  public static func commands(agent: String) -> [[String]] {
    switch agent {
    case "claude": [["claude", "-p", "--model", "haiku", prompt], ["claude", "-p", prompt]]
    case "codex": [["codex", "exec", prompt]]
    case "agy": [["agy", "-p", prompt]]
    case "grok": [["grok", "-p", combinedPromptArg]]
    // Read-only ask mode; --trust skips the workspace-trust prompt that blocks print mode.
    case "cursor": [["cursor-agent", "-p", "--mode", "ask", "--trust"]]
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

  /// The longest prefix of whole characters that fits in `bytes` of UTF-8.
  package static func utf8Prefix(_ s: String, bytes: Int) -> String {
    guard s.utf8.count > bytes else { return s }
    var end = s.utf8.index(s.utf8.startIndex, offsetBy: bytes)
    // Step back to a character boundary (String.Index(_:within:) is nil inside one).
    while String.Index(end, within: s) == nil { end = s.utf8.index(before: end) }
    return String(s[..<end])
  }

  /// Arguments (after the executable) and stdin for one command line; see `commands`.
  package static func invocation(_ cmd: [String], diff: String) -> (args: [String], input: String) {
    let args = Array(cmd.dropFirst())
    if let i = args.firstIndex(of: combinedPromptArg) {
      var inline = args
      inline[i] = prompt + "\n\n" + utf8Prefix(diff, bytes: inlineDiffLimit)
      return (inline, "")
    }
    if args.contains(prompt) { return (args, diff) }
    return (args, prompt + "\n\n" + diff)
  }

  public static func generate(agent: String, cwd: String, diff: String, timeout: TimeInterval = 60)
    -> Result<String, GitError>
  {
    guard !diff.isEmpty else { return .failure(GitError("No changes to describe.")) }
    var lastErr = "agent CLI not found"
    for cmd in commands(agent: agent) {
      guard let exe = Shell.which(cmd[0]) else { lastErr = "'\(cmd[0])' not found in PATH"; continue }
      let (args, input) = invocation(cmd, diff: diff)
      var dir = cwd
      if scratchDirCommands.contains(cmd[0]) {
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        dir = scratchDir.path
      }
      let r = Shell.runWithInput(exe, args, input: input, cwd: dir, timeout: timeout)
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
