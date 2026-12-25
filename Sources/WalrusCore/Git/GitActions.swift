import Foundation

/// Why `Git.mergeIntoBase` didn't merge, and what it left behind.
public struct MergeFailure: Error, Sendable {
  public var message: String
  /// True when the main checkout was checked afterwards and is exactly as it was.
  public var nothingChanged: Bool
  /// The branch no longer points at the commit the user confirmed.
  public var sourceMoved = false
  /// The main checkout is no longer on the base branch at the commit the user confirmed.
  public var baseMoved = false
  /// The merge commit is on the base branch even so: what failed came after it was
  /// published (bringing the checkout's files along).
  public var landed = false
}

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

  /// What a successful command printed, without the whitespace around it. Nil when it
  /// failed or printed nothing.
  static func output(_ r: Shell.Result) -> String? {
    let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// "a, b, c and 2 more": the first three of `paths`, for a message.
  static func firstFew(_ paths: [String]) -> String {
    paths.prefix(3).joined(separator: ", ") + (paths.count > 3 ? " and \(paths.count - 3) more" : "")
  }

  /// `origin/feat` style upstream of the current branch, nil when none.
  public static func currentUpstream(_ cwd: String) -> String? {
    output(g(cwd, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"]))
  }

  /// Push the current branch; sets upstream on `origin` (or the only remote) when none exists.
  public static func push(_ cwd: String) -> Result<String, GitError> {
    guard let branch = currentBranch(cwd) else { return .failure(GitError("detached HEAD: nothing to push")) }
    // Never prompts, like the rail's pull and fetch (`GitSync.swift`).
    if currentUpstream(cwd) != nil {
      let r = Git.remote(cwd, ["push"], timeout: 120)
      return r.ok ? .success(summary(r)) : .failure(fail(r))
    }
    let remotes = g(cwd, ["remote"]).stdout.split(separator: "\n").map(String.init)
    guard let remote = remotes.contains("origin") ? "origin" : remotes.first else {
      return .failure(GitError("no git remote configured"))
    }
    let r = Git.remote(cwd, ["push", "--set-upstream", remote, branch], timeout: 120)
    return r.ok ? .success(summary(r)) : .failure(fail(r))
  }

  /// The push behind Create Pull Request: one commit to one branch of one named remote,
  /// whatever `push.default`, `remote.pushDefault` or `push.followTags` say. A bare
  /// `git push` can publish other branches (`push.default=matching`) or go somewhere the
  /// user wasn't shown, and `push.recurseSubmodules` (or `submodule.recurse`) would push
  /// every submodule's commits to their own remotes as well. It goes to `url`, the push
  /// address that was shown and checked, not to `remote` by name, whose `pushurl` could
  /// have been changed since. `remote` only names the remote-tracking ref and the upstream,
  /// which are set the way a push by name would set them (the upstream only when the branch
  /// has none).
  public static func pushForPullRequest(_ cwd: String, branch: String, tip: String, remote: String, url: String)
    -> Result<String, GitError>
  {
    // Never prompts (`Git.remote`): nobody is there to answer.
    let r = Git.remote(
      cwd, ["push", "--no-follow-tags", "--recurse-submodules=no", "--", url, "\(tip):refs/heads/\(branch)"],
      timeout: 120)
    guard r.ok else { return .failure(fail(r)) }
    // A push by address updates no remote-tracking ref. Record the one the push made, as
    // a push by name would have, when the remote fetches branches to the usual place.
    let tracking = "refs/remotes/\(remote)/\(branch)"
    let fetch = g(cwd, ["config", "--get-all", "remote.\(remote).fetch"]).stdout
    if fetch.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "+refs/heads/*:refs/remotes/\(remote)/*" }) {
      _ = g(cwd, ["update-ref", "-m", "push for a pull request", tracking, tip])
    }
    let upstream = g(cwd, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "\(branch)@{upstream}"])
    if !upstream.ok {
      // Best effort: the push already made the remote-tracking ref `gh` looks for.
      _ = g(cwd, ["branch", "--set-upstream-to=\(remote)/\(branch)", branch])
    }
    return .success(summary(r))
  }

  private static func summary(_ r: Shell.Result) -> String {
    (r.stderr + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Base branch for merges/PRs: origin/HEAD target, else main, else master (local).
  public static func baseBranch(_ cwd: String) -> String? {
    if let s = output(g(cwd, ["--no-optional-locks", "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])),
      s.hasPrefix("origin/"), s.count > 7
    {
      return String(s.dropFirst(7))
    }
    for b in ["main", "master"] where g(cwd, ["--no-optional-locks", "rev-parse", "--verify", "--quiet", "refs/heads/\(b)"]).ok {
      return b
    }
    return nil
  }

  /// Path of the main checkout (first entry of `git worktree list`).
  public static func mainWorktreePath(_ cwd: String) -> String? {
    worktrees(cwd).first?.path
  }

  /// True when the work tree has uncommitted changes to tracked files or untracked files.
  /// `--no-optional-locks`: an agent may be running Git in this worktree, and a status
  /// that writes its stat refresh back takes `index.lock`, failing the agent's command.
  public static func isDirty(_ cwd: String) -> Bool {
    let r = g(cwd, ["--no-optional-locks", "status", "--porcelain"])
    return !r.ok || !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Merge `branch` into `base` inside the MAIN checkout, without ever switching its branch:
  /// only runs when the main checkout is already on `base`, clean, and not in the middle of
  /// another Git operation. `tip` and `baseTip` are the two commits the user confirmed: `tip`
  /// is what gets merged and `baseTip` is what it is merged onto. A branch or a base that
  /// has moved since is refused (`sourceMoved`, `baseMoved`) so the caller asks again.
  /// Merges into one main checkout run one at a time, across processes.
  ///
  /// The merge commit is built outside the checkout and published by moving `base` from
  /// the confirmed commit only (`git update-ref` with the old value), so a switch or a commit
  /// that slips in after the last check can't make it land anywhere else. The checkout's
  /// index and files are brought along first, refusing rather than overwriting, and undone
  /// file by file if that fails partway; `base` moves last.
  /// `stage` is called at each step after the merge commit exists.
  package static func mergeIntoBase(
    mainRepo: String, branch: String, base: String, tip confirmed: String? = nil, baseTip confirmedBase: String? = nil,
    linkFile: (String, String) -> Bool = { linkat(AT_FDCWD, $0, AT_FDCWD, $1, 0) == 0 },
    stage: (MergeStage) -> Void = { _ in }
  ) -> Result<String, MergeFailure> {
    guard let gitDir = absoluteGitDir(mainRepo) else { return refuse("The main checkout isn't a Git repository.") }
    // Without the lock two merges could interleave their checks and their cleanup, so a
    // lock that can't be taken refuses the merge.
    let lock: Int32
    do throws(GitError) { lock = try lockCheckout(gitDir) } catch { return refuse(error.message) }
    defer { close(lock) }
    return mergeIntoBaseLocked(
      mainRepo: mainRepo, gitDir: gitDir, source: GitBranchName(branch), base: base, confirmed: confirmed,
      confirmedBase: confirmedBase, linkFile: linkFile, stage: stage)
  }

  /// Takes the lock that keeps Walrus's own operations in one checkout apart, across
  /// processes. Closing the returned descriptor releases it. It belongs to the descriptor, not
  /// the process: taking it twice in one operation would wait forever. Without `wait` a lock
  /// someone else holds is a refusal.
  static func lockCheckout(_ gitDir: String, wait: Bool = true) throws(GitError) -> Int32 {
    let lock = open(gitDir + "/walrus-merge.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else {
      throw GitError("Couldn't open the merge lock in \(gitDir) (\(String(cString: strerror(errno)))).")
    }
    let mode = wait ? LOCK_EX : LOCK_EX | LOCK_NB
    var locked = flock(lock, mode)
    while locked != 0, errno == EINTR { locked = flock(lock, mode) }
    guard locked == 0 else {
      let reason = errno
      close(lock)
      throw GitError(
        reason == EWOULDBLOCK
          ? "Walrus is running another Git operation in this folder. Wait for it to finish."
          : "Couldn't lock the checkout for merging (\(String(cString: strerror(reason)))).")
    }
    return lock
  }

  /// The checked-out branch, nil when detached. `currentBranch` asks Git for a short name,
  /// which is `heads/main` when a tag is also called `main`.
  static func checkedOutBranch(_ cwd: String) -> String? {
    output(g(cwd, ["symbolic-ref", "--quiet", "HEAD"]))
      .flatMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : nil }
  }

  /// "~/walrus.worktrees/fix", for a message.
  static func shownPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

  private static func refuse(_ message: String) -> Result<String, MergeFailure> {
    .failure(MergeFailure(message: message, nothingChanged: true))
  }

  /// The refusal for files Git doesn't track sitting where the merge would write.
  private static func refuseToOverwrite(_ blocked: [String], in folder: String) -> Result<String, MergeFailure> {
    refuse(
      "The merge would overwrite files in \(folder) that Git doesn't track (\(firstFew(blocked))). Move them out of the way first.")
  }

  /// `mergeIntoBase` for a caller that already holds `lockCheckout`. `source` may be a remote
  /// branch, and `mainRepo` any checkout that has `base` checked out.
  static func mergeIntoBaseLocked(
    mainRepo: String, gitDir: String, source: GitBranchName, base: String, confirmed: String?, confirmedBase: String?,
    linkFile: (String, String) -> Bool = { linkat(AT_FDCWD, $0, AT_FDCWD, $1, 0) == 0 },
    stage: (MergeStage) -> Void = { _ in }
  ) -> Result<String, MergeFailure> {
    let branch = source.name
    let linked = mainWorktreePath(mainRepo).map { realPath($0) != realPath(mainRepo) } ?? false
    let folder = linked ? shownPath(mainRepo) : "the main checkout"
    let folderStart = linked ? folder : "The main checkout"
    func mergeHead() -> String? {
      (try? String(contentsOfFile: gitDir + "/MERGE_HEAD", encoding: .utf8))?
        .split(whereSeparator: \.isNewline).first.map(String.init)
    }
    func baseMoved() -> Result<String, MergeFailure> {
      .failure(
        MergeFailure(
          message: "'\(base)' or \(folder) changed after you confirmed the merge.", nothingChanged: true,
          baseMoved: true))
    }

    if let refusal = baseCheckoutRefusal(
      base: base, current: checkedOutBranch(mainRepo), dirty: hasTrackedChanges(mainRepo),
      busy: operationInProgress(mainRepo), linkedFolder: linked ? folder : nil)
    {
      return refuse(refusal.message)
    }
    do throws(GitError) {
      let hidden = try hiddenEdits(mainRepo)
      if !hidden.isEmpty { return refuse(hiddenEditsMessage(hidden)) }
    } catch { return refuse(error.message) }
    guard let tip = commitID(mainRepo, source.fullRef) else {
      return refuse("The branch '\(branch)' no longer exists.")
    }
    if let confirmed, confirmed != tip {
      return .failure(
        MergeFailure(
          message: "'\(branch)' changed after you confirmed the merge.", nothingChanged: true, sourceMoved: true))
    }
    guard let before = commitID(mainRepo, "HEAD") else { return refuse("\(folderStart) has no commits yet.") }
    if let confirmedBase, confirmedBase != before { return baseMoved() }
    // Nothing to merge: like `git merge`, say so and change nothing.
    if g(mainRepo, ["merge-base", "--is-ancestor", tip, before]).ok { return .success("Already up to date.") }

    // What the merge would write, worked out without touching the checkout.
    let result: ProspectiveMerge
    switch prospectiveMerge(mainRepo, onto: before, incoming: tip) {
    case .failure(let e): return refuse(e.message)
    case .success(let r): result = r
    }
    if !result.conflicts.isEmpty {
      return refuse(
        "'\(branch)' conflicts with '\(base)' in \(firstFew(result.conflicts)). Merge '\(base)' into '\(branch)' in the worktree and resolve it there, then try again."
      )
    }
    switch untrackedPathsInTheWay(mainRepo, head: before, result: result.tree) {
    case .failure(let e):
      return refuse(
        "Couldn't check whether the merge would overwrite untracked files in \(folder), so it wasn't started. \(e.message)"
      )
    case .success(let blocked) where !blocked.isEmpty: return refuseToOverwrite(blocked, in: folder)
    case .success: break
    }

    // Hooks a merge would run before committing it. Running it can take long and run anything,
    // so the checks after it are the ones that count.
    if let refusal = runPreMergeCommitHook(mainRepo, gitDir: gitDir, tree: result.tree) { return refuse(refusal) }

    // The checks above took time. Look once more that this is still the confirmed branch at
    // the confirmed commit; from here on nothing depends on it staying so, because the
    // merge is published by moving `base` only if it is still at `before`.
    guard checkedOutBranch(mainRepo) == base, commitID(mainRepo, "HEAD") == before, mergeHead() == nil else {
      return baseMoved()
    }
    // The checkout was clean before the hook. Found only after its files were updated, an edit
    // would leave the merge staged and unpublished.
    let edited: [String]
    do throws(GitError) { edited = try hiddenEdits(mainRepo) } catch { return refuse(error.message) }
    if hasTrackedChanges(mainRepo) || !edited.isEmpty {
      return refuse("Tracked files in \(folder) changed while the pre-merge-commit hook ran, so nothing was merged. Commit or discard them first.")
    }

    // The merge commit is built outside the checkout from the tree checked above, with the two
    // confirmed commits as its parents. Merging the commit loses the branch name Git would put
    // in the message, so say it. Signed when the user signs commits, as `git merge` would.
    let into = ["main", "master"].contains(base) ? "" : " into \(base)"
    let kind = source.remote ? "remote-tracking branch" : "branch"
    let sign = g(mainRepo, ["config", "--type=bool", "--get", "commit.gpgsign"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    let made = g(
      mainRepo,
      ["commit-tree", result.tree, "-p", before, "-p", tip, "-m", "Merge \(kind) '\(branch)'\(into)"] + (sign ? ["-S"] : []),
      timeout: 120)
    let merge = made.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard made.ok, merge.count >= 40, merge.allSatisfy(\.isHexDigit) else {
      return refuse("Git couldn't write the merge commit, so nothing was merged. \(fail(made).message)")
    }
    let ref = "refs/heads/\(base)"
    let reason = "merge \(branch): Merge made by the 'ort' strategy."
    let short = merge.prefix(8)
    func headRef() -> String { g(mainRepo, ["symbolic-ref", "-q", "HEAD"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    func place(_ head: String) -> String {
      head.hasPrefix("refs/heads/") ? "'\(head.dropFirst("refs/heads/".count))'" : "a detached HEAD"
    }
    stage(.publishing)

    // `read-tree` refuses to overwrite untracked files but, like `git merge`, replaces
    // ignored ones (a local `.env`), so they are looked for again: one may have appeared
    // since the first scan, during the hook.
    switch untrackedPathsInTheWay(mainRepo, head: before, result: result.tree) {
    case .failure(let e):
      return refuse("Couldn't check for untracked files in the way, so nothing was merged. \(e.message)")
    case .success(let blocked) where !blocked.isEmpty: return refuseToOverwrite(blocked, in: folder)
    case .success: break
    }
    stage(.updatingCheckout)
    // What each path the merge touches is now, so a failed update can be undone without
    // touching anything that wasn't this attempt's doing.
    let snapshot: CheckoutSnapshot
    switch CheckoutSnapshot.take(mainRepo, gitDir: gitDir, from: before, to: merge, linkFile: linkFile, stage: stage) {
    case .failure(let e):
      return refuse("Couldn't record \(folder)'s files before updating them, so nothing was merged. \(e.message)")
    case .success(let taken): snapshot = taken
    }
    var retainOriginals = false
    defer { if !retainOriginals { snapshot.discard() } }
    // Something appeared where the merge adds a file since the scan (a build wrote an ignored
    // `.env`): `read-tree` would replace it, so nothing is written.
    if !snapshot.inTheWay.isEmpty { return refuseToOverwrite(snapshot.inTheWay, in: folder) }
    // Git locks HEAD and its resolved branch when preparing an update through HEAD.
    // If we observed another checkout, lock HEAD for verification as well as the named
    // base. A switch between the observation and prepare is checked under those locks.
    _ = g(mainRepo, ["update-index", "-q", "--refresh"])
    let observed = headRef()
    stage(.observedHead)
    let onBase = observed == ref
    guard let expectedHead = onBase ? before : commitID(mainRepo, "HEAD") else { return baseMoved() }
    func errorDetail(_ error: Error) -> String { (error as? GitError)?.message ?? error.localizedDescription }
    let transaction: MergeRefTransaction
    do {
      transaction = try MergeRefTransaction(repo: mainRepo, reason: reason, scratch: snapshot.keep)
    } catch {
      return refuse("Couldn't start the Git ref transaction. \(errorDetail(error))")
    }
    defer { transaction.close() }
    do {
      try transaction.prepare(
        ref: onBase ? "HEAD" : ref, old: before, new: merge, verifyingHead: onBase ? nil : expectedHead)
    } catch {
      if headRef() != observed || commitID(mainRepo, "HEAD") != expectedHead || commitID(mainRepo, ref) != before {
        return baseMoved()
      }
      return refuse("Couldn't lock the confirmed refs for merging. \(errorDetail(error))")
    }
    guard headRef() == observed, commitID(mainRepo, "HEAD") == expectedHead, mergeHead() == nil else {
      return baseMoved()
    }
    func publish() -> MergeFailure? {
      do {
        try transaction.commit()
        return nil
      } catch {
        transaction.close()
        retainOriginals = onBase
        let recovery = onBase ? " Check the staged changes. Copies of the originals are in \(snapshot.keep)." : ""
        return MergeFailure(
          message: "Couldn't confirm publication of merge \(short) on '\(base)'. Check its history.\(recovery) \(errorDetail(error))",
          nothingChanged: false, landed: commitID(mainRepo, ref) == merge)
      }
    }
    if !onBase {
      if let failure = publish() { return .failure(failure) }
      return .failure(
        MergeFailure(
          message:
            "'\(branch)' was merged into '\(base)' (merge commit \(short)), but \(folder) had switched to \(place(observed)) by then, so its files were left as they are. Switch it to '\(base)' to see the merge.",
          nothingChanged: false, landed: true))
    }
    stage(.checkoutLocked)
    // A real switch can install its checkout before it discovers our HEAD lock. Its
    // staged files can be outside every path in the snapshot.
    guard stagedTree(mainRepo) == snapshot.baseTree else {
      return .failure(MergeFailure(
        message: "Couldn't verify the staged tree against the confirmed base. The merge stopped before updating the checkout. Inspect the staged changes with `git status`.",
        nothingChanged: false))
    }
    // Refusal in the unpack-trees preflight owns no files. In particular, an editor
    // may have already saved the incoming bytes before we recorded that path's inode.
    let preview = g(mainRepo, ["read-tree", "-n", "-m", "-u", before, merge], timeout: 120)
    guard preview.ok else {
      return refuse("\(folderStart) couldn't be updated. Its files were left as found. \(fail(preview).message)")
    }
    if let changed = snapshot.changedPath() {
      return refuse("'\(changed)' changed while \(folder) was being recorded. Its files were left as found.")
    }
    var checkoutStart = timespec()
    guard clock_gettime(CLOCK_REALTIME, &checkoutStart) == 0 else {
      return refuse("Couldn't record when Git would start writing the checkout.")
    }
    stage(.startingCheckout)
    let (checkout, enteredFileUpdates) = snapshot.update(from: before, to: merge)
    guard checkout.ok else {
      let why = fail(checkout).message
      guard enteredFileUpdates else {
        retainOriginals = true
        return .failure(MergeFailure(
          message: "Nothing was merged. Git didn't confirm that it started updating files, so recovery left the checkout as found. Inspect it with `git status`. Copies of the originals are in \(snapshot.keep). \(why)",
          nothingChanged: false))
      }
      do {
        let leftAsFound = try withVerifiedIndex(mainRepo, tree: snapshot.baseTree, scratch: snapshot.keep) {
          stage(.recoveringCheckout)
          return try snapshot.undo(checkoutStart: checkoutStart)
        }
        let note = leftAsFound.isEmpty ? "" : " Changes that weren't the merge's were left as found: \(leftAsFound.prefix(3).joined(separator: ", "))."
        return .failure(
          MergeFailure(
            message:
              "\(folderStart)'s files couldn't be brought to the merge, so nothing was merged, and every file it had already changed was put back. \(why)\(note)",
            nothingChanged: true))
      } catch {
        retainOriginals = true
        return .failure(
          MergeFailure(
            message:
              "Nothing was merged ('\(base)' is still at \(before.prefix(8))), but \(folder)'s files couldn't be brought to the merge and not all of them could be put back (\(errorDetail(error)); copies of the originals are in \(snapshot.keep)). \(why) Run `git status` in \(mainRepo).",
            nothingChanged: false))
      }
    }
    stage(.checkoutUpdated)
    do {
      let failure = try withVerifiedIndex(mainRepo, tree: result.tree, scratch: snapshot.keep, checkingFiles: true,
        perform: publish)
      if let failure { return .failure(failure) }
    } catch {
      retainOriginals = true
      return .failure(MergeFailure(
        message: "Nothing was published. \(errorDetail(error)) Inspect the checkout with `git status`. Copies of the originals are in \(snapshot.keep).",
        nothingChanged: false))
    }
    func checkPublishedCheckout() -> MergeFailure? {
      let reason: String
      if headRef() != ref || commitID(mainRepo, "HEAD") != merge {
        reason = "\(folderStart) changed again."
      } else {
        do {
          try withVerifiedIndex(mainRepo, tree: result.tree, scratch: snapshot.keep, checkingFiles: true) {}
          return nil
        } catch { reason = errorDetail(error) }
      }
      return MergeFailure(
        message: "'\(branch)' was merged into '\(base)' (merge commit \(short)). \(reason) Inspect the checkout with `git status`.",
        nothingChanged: false, landed: true)
    }
    if let failure = checkPublishedCheckout() { return .failure(failure) }
    _ = g(mainRepo, ["update-ref", "ORIG_HEAD", before])
    runPostMergeHook(mainRepo)
    if let failure = checkPublishedCheckout() { return .failure(failure) }
    return .success("Merge made by the 'ort' strategy.")
  }

  /// write-tree takes Git's index lock. A switch still writing its checkout may have the
  /// old tree on disk, so an unlocked comparison can miss a competing checkout.
  static func stagedTree(_ repo: String, indexFile: String? = nil) -> String? {
    var environment = Shell.repositoryNeutral()
    if let indexFile { environment["GIT_INDEX_FILE"] = indexFile }
    let index = Shell.runBytes(["git", "-C", repo, "-c", "core.hooksPath=/dev/null", "write-tree"], env: environment).result
    return index.ok ? index.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
  }

  /// read-tree has released the index by now. Take Git's lock before reading it again
  /// and keep it through recovery or ref publication. A switch that won the lock
  /// first may already have installed a different tree.
  private static func withVerifiedIndex<T>(
    _ repo: String, tree: String, scratch: String, checkingFiles: Bool = false, perform: () throws -> T
  ) throws -> T {
    let path = g(repo, ["rev-parse", "--path-format=absolute", "--git-path", "index"])
    guard path.ok, path.stdout.first == "/", path.stdout.last == "\n" else {
      throw GitError("Couldn't locate the checkout's index.")
    }
    let index = URL(fileURLWithPath: String(path.stdout.dropLast())).resolvingSymlinksInPath().path
    let lock = index + ".lock"
    let fd = open(lock, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw GitError("Couldn't lock the staged tree (\(String(cString: strerror(errno)))).") }
    defer {
      var held = stat(), named = stat()
      if fstat(fd, &held) == 0, lstat(lock, &named) == 0,
        held.st_dev == named.st_dev, held.st_ino == named.st_ino {
        unlink(lock)
      }
      close(fd)
    }
    // write-tree needs its own lock, so run it against a private copy of the locked
    // index. A diff can hide a missing empty blob behind an intent-to-add entry.
    let copy = scratch + "/verified-index"
    defer { unlink(copy) }
    guard copyfile(index, copy, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_CLONE | COPYFILE_EXCL)) == 0,
      let actual = stagedTree(repo, indexFile: copy) else {
      throw GitError("Couldn't read the staged tree while holding the index lock.")
    }
    guard actual == tree else {
      throw GitError("The staged tree (\(actual.prefix(12))) differs from the expected tree (\(tree.prefix(12))).")
    }
    if checkingFiles {
      // A failed sibling switch can replace files without writing the index. Check
      // even assume-unchanged entries. Git's sparse mode checks a skip-worktree
      // entry when it is present and lets a genuinely absent sparse file stay out.
      // Work only on the copy so the user's flags and filesystem-monitor state survive.
      var environment = Shell.repositoryNeutral()
      environment["GIT_INDEX_FILE"] = copy
      let git = ["git", "-C", repo, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
        "-c", "core.sparseCheckout=true", "-c", "sparse.expectFilesOutsideOfPatterns=false"]
      for args in [
        ["update-index", "--ignore-submodules", "--really-refresh"],
        // `read-tree` moves a submodule's pointer and leaves its checkout, as `git merge` does.
        ["diff", "--quiet", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all", "--"],
      ] {
        let files = Shell.runBytes(git + args, env: environment).result
        guard files.ok else {
          if files.status == 1 { throw GitError("The tracked files differ from the staged merge.") }
          throw GitError("Couldn't verify the tracked files. \(fail(files).message)")
        }
      }
    }
    return try perform()
  }

  /// Fast-forwards `worktree`'s branch to `commit` (a pull request's head, possibly a fork's)
  /// without running anything from it or losing a local file: Git replaces ignored files on
  /// a fast-forward even with `--no-overwrite-ignore` in some cases, so files in the way
  /// (untracked or ignored) are looked for first and refused; hooks are off
  /// (`core.hooksPath=/dev/null`), since a tracked hooks folder would be the incoming code's.
  package static func fastForwardWithoutHooks(_ worktree: String, to commit: String) -> Result<Void, GitError> {
    guard let head = commitID(worktree, "HEAD"), let target = commitID(worktree, commit) else {
      return .failure(GitError("Couldn't read the worktree's commit or the one to update it to."))
    }
    if head == target { return .success(()) }
    guard g(worktree, ["merge-base", "--is-ancestor", head, target]).ok else {
      return .failure(GitError("The worktree's branch has commits the pull request doesn't, so it wasn't updated."))
    }
    switch untrackedPathsInTheWay(worktree, head: head, result: target + "^{tree}") {
    case .failure(let e):
      return .failure(GitError("Couldn't check the worktree for files in the way, so it wasn't updated. \(e.message)"))
    case .success(let blocked) where !blocked.isEmpty:
      return .failure(GitError(
        "Updating the worktree would overwrite files Git doesn't track (\(firstFew(blocked))). Move them out of the way first."))
    case .success: break
    }
    let r = g(
      worktree, ["-c", "core.hooksPath=/dev/null", "merge", "--ff-only", "--no-overwrite-ignore", "--quiet", target],
      timeout: 60)
    return r.ok ? .success(()) : .failure(fail(r))
  }

  /// The state, just before `read-tree -m -u <from> <to>`, of every path that update
  /// touches, so that one failing partway can be undone. Git checks everything before
  /// writing, but then deletes and writes files one at a time, and a smudge filter or a full
  /// disk can stop it in the middle, leaving the index at `from` and some files changed.
  ///
  /// Each clean file is kept in its working-tree form, including smudged bytes and link
  /// targets. When hard linking is unavailable a separate copy must exist before Git
  /// gets to remove anything. A change during the snapshot invalidates the checkout.
  struct CheckoutSnapshot {
    struct Stamp: Equatable {
      let device: dev_t
      let inode: ino_t
      let mode: mode_t
      let size: off_t
      let owner: uid_t
      let group: gid_t
      let birthSeconds: Int
      let birthNanoseconds: Int
      let seconds: Int
      let nanoseconds: Int

      init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
        mode = st.st_mode
        size = st.st_size
        owner = st.st_uid
        group = st.st_gid
        birthSeconds = st.st_birthtimespec.tv_sec
        birthNanoseconds = st.st_birthtimespec.tv_nsec
        seconds = st.st_mtimespec.tv_sec
        nanoseconds = st.st_mtimespec.tv_nsec
      }

      static func read(_ path: String) throws -> Stamp? {
        var st = stat()
        if lstat(path, &st) == 0 { return Stamp(st) }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw GitError("Couldn't inspect \(path): \(String(cString: strerror(errno)))")
      }
    }

    struct Entry {
      let path: String
      let oldMode: mode_t
      var newMode: mode_t
      let oldBlob: String
      var newBlob: String
      /// This entry is the removed half of such a rename.
      var respelled = false
      var added: Bool { oldMode == 0 }
      var old = false
      var stamp: Stamp?
      var mode: mode_t { (stamp?.mode ?? 0) & 0o7777 }
      var kept: String?
      var copied = false
      /// The added half of a rename that only changes case, on a disk that ignores case: the
      /// file here is the removed half's, whose entry takes care of both.
      var alias = false
    }
    let top: String
    let baseTree: String
    /// This attempt's own folder under `walrus-merge-undo`: another attempt's, kept after a
    /// failed undo or a crash, is never touched.
    let keep: String
    var entries: [Entry]
    /// Something is at a path the merge adds (appeared since the obstacle scan): the update
    /// must not run, or `read-tree` would replace it.
    var inTheWay: [String] = []

    static func take(
      _ cwd: String, gitDir: String, from: String, to: String,
      linkFile: (String, String) -> Bool, stage: (MergeStage) -> Void
    ) -> Result<CheckoutSnapshot, GitError> {
      guard let top = topLevel(cwd) else { return .failure(GitError("the checkout's top folder is missing")) }
      let tree = g(top, ["rev-parse", "--verify", "\(from)^{tree}"])
      guard tree.ok else { return .failure(fail(tree)) }
      let baseTree = tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      let parent = gitDir + "/walrus-merge-undo"
      if mkdir(parent, 0o700) != 0, errno != EEXIST { return .failure(GitError("can't make \(parent)")) }
      let keep = parent + "/" + UUID().uuidString.lowercased()
      guard mkdir(keep, 0o700) == 0 else { return .failure(GitError("can't make \(keep)")) }
      func failed(_ e: GitError) -> Result<CheckoutSnapshot, GitError> {
        try? FileManager.default.removeItem(atPath: keep)
        return .failure(e)
      }
      let listed = g(top, ["diff", "--raw", "-z", "--no-abbrev", "--no-renames", from, to, "--"])
      guard listed.ok else { return failed(fail(listed)) }
      let fields = listed.stdout.split(separator: "\0")
      var entries: [Entry] = []
      var i = 0
      while i < fields.count {
        let header = fields[i].dropFirst().split(separator: " ")
        guard fields[i].first == ":", header.count == 5, i + 1 < fields.count,
          let oldMode = mode_t(header[0], radix: 8), let newMode = mode_t(header[1], radix: 8)
        else { return failed(GitError("Couldn't read the merge's changed paths.")) }
        entries.append(Entry(path: String(fields[i + 1]), oldMode: oldMode, newMode: newMode,
          oldBlob: String(header[2]), newBlob: String(header[3])))
        i += 2
      }
      // Tracked paths whose file differs from the index (stat-refreshed just before).
      var dirty: Set<String> = []
      var rest = entries.filter { !$0.added }.map(\.path)[...]
      while !rest.isEmpty {
        let chunk = Array(rest.prefix(200))
        rest = rest.dropFirst(200)
        let d = g(top, ["--literal-pathspecs", "diff", "--name-only", "-z", "--"] + chunk)
        guard d.ok else { return failed(fail(d)) }
        dirty.formUnion(d.stdout.split(separator: "\0").map(String.init))
      }
      var inTheWay: [String] = []
      let removed = Dictionary(
        entries.indices.filter { entries[$0].newMode == 0 }.map { (entries[$0].path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
      for k in entries.indices where entries[k].added {
        guard let twin = removed[entries[k].path.lowercased()],
          sameFile(top + "/" + entries[k].path, top + "/" + entries[twin].path) else { continue }
        entries[k].alias = true
        entries[twin].respelled = true
        (entries[twin].newMode, entries[twin].newBlob) = (entries[k].newMode, entries[k].newBlob)
      }
      for k in entries.indices {
        let full = top + "/" + entries[k].path
        do { entries[k].stamp = try Stamp.read(full) } catch { return failed(GitError("Couldn't inspect \(full).")) }
        let exists = entries[k].stamp != nil
        let kind = (entries[k].stamp?.mode ?? 0) & S_IFMT
        if entries[k].added {
          entries[k].old = !exists
          // A folder of tracked files the merge removes (a folder becoming a file) is Git's to
          // replace; anything else there is someone's.
          if exists, !entries[k].alias {
            let others = kind == S_IFDIR
              ? g(top, ["--literal-pathspecs", "ls-files", "--others", "-z", "--", entries[k].path]) : nil
            if others.map({ !$0.ok || !$0.stdout.isEmpty }) ?? true { inTheWay.append(entries[k].path) }
          }
        } else {
          entries[k].old = exists && (kind == S_IFREG || kind == S_IFLNK) && !dirty.contains(entries[k].path)
          if entries[k].old {
            let backup = keep + "/\(k)"
            if !linkFile(full, backup) {
              guard copyOriginal(full, to: backup) else { return failed(GitError("Couldn't keep a copy of \(full).")) }
              entries[k].copied = true
            }
            entries[k].kept = backup
          }
        }
        stage(.recordedPath(entries[k].path))
      }
      return .success(CheckoutSnapshot(top: top, baseTree: baseTree, keep: keep, entries: entries, inTheWay: inTheWay))
    }

    private static func copyOriginal(_ source: String, to destination: String) -> Bool {
      var original = stat(), copy = stat()
      return lstat(source, &original) == 0
        && copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)) == 0
        && lstat(destination, &copy) == 0 && copy.st_mode == original.st_mode
        && copy.st_uid == original.st_uid && copy.st_gid == original.st_gid && copy.st_size == original.st_size
    }

    /// An atomic save can have exactly the incoming bytes. Its new inode still invalidates
    /// the snapshot, including a save after this path was recorded but before later paths.
    func changedPath() -> String? {
      entries.first { entry in
        do { return try Stamp.read(top + "/" + entry.path) != entry.stamp } catch { return true }
      }?.path
    }

    /// The real read-tree repeats its preflight. If it refuses there, even a brand-new
    /// inode with the incoming bytes belongs to someone else. Git starts its verbose
    /// "Updating files" progress region inside check_updates, just before the first unlink.
    func update(from: String, to: String) -> (Shell.Result, enteredFileUpdates: Bool) {
      let trace = keep + "/checkout-trace"
      defer { unlink(trace) }
      var env = Shell.repositoryNeutral()
      env["GIT_TRACE2_EVENT"] = trace
      env["GIT_TRACE2_EVENT_NESTING"] = "5"
      env["GIT_TEXTDOMAINDIR"] = "/dev/null"  // Keep Git's label stable without changing a filter's locale.
      let result = Shell.runBytes(
        ["git", "-c", "core.quotepath=off", "-C", top, "read-tree", "-v", "-m", "-u", from, to],
        timeout: 120, env: env
      ).result
      return (result, !result.ok && Self.enteredFileUpdates(trace))
    }

    /// Filters can run Git before the parent has accepted the checkout. Only the
    /// parent read-tree's own event permits undo. Missing evidence keeps the backups.
    private static func enteredFileUpdates(_ trace: String) -> Bool {
      struct Event: Decodable {
        let event, sid: String
        let name, thread, category, label: String?
      }
      guard let file = FileHandle(forReadingAtPath: trace) else { return false }
      defer { try? file.close() }
      guard let data = try? file.read(upToCount: 1024 * 1024) else { return false }
      let decoder = JSONDecoder()
      var root: String?
      var readTree = false
      for line in data.split(separator: 10) {
        guard let record = try? decoder.decode(Event.self, from: line) else { return false }
        if root == nil {
          guard record.event == "version", !record.sid.isEmpty else { return false }
          root = record.sid
        } else if record.sid == root && record.thread == "main" {
          if record.event == "cmd_name" { readTree = record.name == "read-tree" }
          if readTree && record.event == "region_enter" && record.category == "progress" && record.label == "Updating files" {
            return true
          }
        }
      }
      return false
    }

    /// Stage a copy on the checkout's volume before installing it. The saved copy survives
    /// a failed write. Check the destination again after the copy and never replace a file
    /// that appeared where Git had left a hole.
    private func restore(_ e: Entry, replacing observed: Stamp?) -> Bool {
      guard let kept = e.kept, !passesThroughLink(e.path) else { return false }
      let full = top + "/" + e.path
      let parent = (full as NSString).deletingLastPathComponent
      do { try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true) } catch { return false }
      let staging = parent + "/.walrus-restore-" + UUID().uuidString
      if e.copied, mkdir(staging, 0o700) != 0 { return false }
      defer {
        if e.copied {
          unlink(staging + "/original")
          rmdir(staging)
        }
      }
      let source = e.copied ? staging + "/original" : kept
      if e.copied, !Self.copyOriginal(kept, to: source) { return false }
      do {
        guard !passesThroughLink(e.path), try Stamp.read(full) == observed else { return false }
      } catch { return false }
      return renameatx_np(AT_FDCWD, source, AT_FDCWD, full, observed == nil ? UInt32(RENAME_EXCL) : 0) == 0
    }

    /// Removes this attempt's folder only.
    func discard() { try? FileManager.default.removeItem(atPath: keep) }

    /// True when a folder on the way to `path` (below the checkout's top) is now a link: a
    /// file put back through it could land outside the checkout.
    private func passesThroughLink(_ path: String) -> Bool {
      var prefix = top
      for part in path.split(separator: "/").dropLast() {
        prefix += "/" + part
        var st = stat()
        if lstat(prefix, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { return true }
      }
      return false
    }

    /// Git's id for what is at `full` now (a file through the path's filters, or a link's
    /// target), nil for anything else.
    private func objectHere(_ path: String) -> String? {
      let full = top + "/" + path
      var st = stat()
      guard lstat(full, &st) == 0 else { return nil }
      switch st.st_mode & S_IFMT {
      case S_IFREG:
        let r = g(top, ["hash-object", "--path=\(path)", "--", path])
        return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
      case S_IFLNK:
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: full)).flatMap {
          let r = Shell.runWithInput(Shell.which("git") ?? "git", ["-C", top, "hash-object", "--stdin"], input: $0, cwd: nil, timeout: 30)
          return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
      default:
        return nil
      }
    }

    /// Puts back what this attempt changed. The paths that were already someone's own
    /// changes, left alone, come back by name; a path of ours that can't be put back is a
    /// failure, and then the kept copies stay in the git dir.
    func undo(checkoutStart: timespec) throws -> [String] {
      var leftAsFound: [String] = []
      var stuck: [String] = []
      for e in entries where !e.alias {
        guard e.old else {
          leftAsFound.append(e.path)
          continue
        }
        let full = top + "/" + e.path
        // Nothing is restored, removed or re-moded through a folder that became a link.
        if passesThroughLink(e.path) {
          stuck.append(e.path)
          continue
        }
        let observed: Stamp?
        do { observed = try Stamp.read(full) } catch { stuck.append(e.path); continue }
        if observed == e.stamp, !e.copied || objectHere(e.path) == e.oldBlob { continue }
        if let current = observed {
          // A copied backup doesn't pin the inode. Even reuse of its number says nothing
          // about who wrote the current bytes. Require the incoming type and blob as well.
          let regular = current.mode & S_IFMT == S_IFREG
          guard current.mode & S_IFMT == e.newMode & S_IFMT,
            !regular || current.mode & 0o100 == e.newMode & 0o100,
            objectHere(e.path) == e.newBlob, (try? Stamp.read(full)) == current
          else { stuck.append(e.path); continue }
          if let original = e.stamp, current.device == original.device, current.inode == original.inode,
            current.birthSeconds == original.birthSeconds, current.birthNanoseconds == original.birthNanoseconds {
            // Git can flip the executable bit in place. Change only that original, through
            // its hard link when available. A copied original is installed with a fresh check.
            guard regular, e.oldBlob == e.newBlob, e.oldMode != e.newMode, let kept = e.kept,
              e.copied ? restore(e, replacing: current) : chmod(kept, e.mode) == 0
            else { stuck.append(e.path); continue }
            continue
          }
          // The last identity check and Git's own preflight span many paths. An editor
          // can still rename its save into place during that gap. Git did not create
          // a replacement inode that already existed before the command started.
          guard (current.birthSeconds, current.birthNanoseconds) > (checkoutStart.tv_sec, checkoutStart.tv_nsec)
          else { stuck.append(e.path); continue }
        }
        if e.added {
          // It was absent and now holds the merge's file: this attempt's.
          if unlink(full) == 0 {
            var dir = (full as NSString).deletingLastPathComponent
            while dir.count > top.count, rmdir(dir) == 0 { dir = (dir as NSString).deletingLastPathComponent }
          } else {
            stuck.append(e.path)
          }
        } else if e.respelled, observed != nil {
          // Replacing the file would keep the spelling the merge gave it.
          if unlink(full) != 0 || !restore(e, replacing: nil) { stuck.append(e.path) }
        } else if !restore(e, replacing: observed) {
          stuck.append(e.path)
        }
      }
      // Verified, not assumed: each of ours is `from`'s version again.
      for e in entries where e.old && !e.alias && !stuck.contains(e.path) {
        let restored: Stamp?
        do { restored = try Stamp.read(top + "/" + e.path) } catch { stuck.append(e.path); continue }
        let back = e.added ? restored == nil :
          restored != nil && restored?.mode == e.stamp?.mode && restored?.owner == e.stamp?.owner
          && restored?.group == e.stamp?.group && objectHere(e.path) == e.oldBlob
        if !back { stuck.append(e.path) }
      }
      if !stuck.isEmpty {
        throw GitError("still changed: \(stuck.prefix(3).joined(separator: ", "))")
      }
      return leftAsFound
    }
  }

  /// Where `mergeIntoBase` is between building the merge commit and finishing, for tests
  /// that put another process's change into exactly that gap.
  package enum MergeStage: Equatable, Sendable {
    case publishing, updatingCheckout, recordedPath(String), observedHead, checkoutLocked, startingCheckout, recoveringCheckout, checkoutUpdated
  }

  /// The `pre-merge-commit` hook, run the way `git merge` runs it but with the merge result
  /// in a temporary index instead of the checkout's: the checkout isn't touched until the
  /// merge is published. Nil when there is no hook or it agrees; otherwise why the merge
  /// was refused. `commit-msg` and `prepare-commit-msg` don't run: the message is fixed.
  private static func runPreMergeCommitHook(_ cwd: String, gitDir: String, tree: String) -> String? {
    let index = gitDir + "/walrus-merge-index"
    try? FileManager.default.removeItem(atPath: index)
    defer { try? FileManager.default.removeItem(atPath: index) }
    var env = Shell.repositoryNeutral()
    env["GIT_INDEX_FILE"] = index
    let load = Shell.runBytes(["git", "-C", cwd, "read-tree", tree], env: env).result
    guard load.ok else { return "Couldn't prepare the merge for the pre-merge-commit hook. \(fail(load).message)" }
    let r = Shell.runBytes(
      ["git", "-C", cwd, "hook", "run", "--ignore-missing", "pre-merge-commit"], timeout: 600, env: env
    ).result
    if r.ok { return nil }
    let detail = fail(r).message
    return "The pre-merge-commit hook refused the merge, so nothing was merged." + (r.status == 124 ? " It timed out." : " \(detail)")
  }

  /// `post-merge`, as `git merge` runs it after a merge that wasn't squashed. What it says or
  /// how it exits doesn't change the merge, which has already landed.
  private static func runPostMergeHook(_ cwd: String) {
    _ = g(cwd, ["hook", "run", "--ignore-missing", "post-merge", "--", "0"], timeout: 600)
  }

  /// The tree a merge of `incoming` onto `onto` would produce, and the paths it can't
  /// resolve, from `git merge-tree`: the same merge machinery and the same `merge.*`
  /// settings as `git merge`, with nothing written to the checkout or the index.
  package struct ProspectiveMerge {
    package var tree: String
    package var conflicts: [String]
  }

  /// What merging `incoming` onto `onto` would give, changing nothing. `mergeBase` replaces the
  /// common ancestor: with a commit's parent it is what a rebase does to copy that commit.
  /// `onto` and `mergeBase` may then be trees (Git 2.45 or newer).
  package static func prospectiveMerge(
    _ cwd: String, onto: String, incoming: String, mergeBase: String? = nil
  ) -> Result<ProspectiveMerge, GitError> {
    let r = g(
      cwd,
      ["--no-optional-locks", "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z"] + (mergeBase.map { ["--merge-base=" + $0] } ?? [])
        + [onto, incoming], timeout: 120)
    // 0 is a clean merge and 1 a conflicted one; both print the tree first.
    let fields = r.stdout.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    guard r.status == 0 || r.status == 1, let tree = fields.first, tree.count >= 40, tree.allSatisfy(\.isHexDigit)
    else {
      let detail = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      if r.status == 129 || detail.contains("usage: git merge-tree") {
        return .failure(
          GitError("This Git is too old to check a merge before running it (it needs Git 2.38 or newer), so the merge wasn't started."))
      }
      return .failure(
        GitError("Git couldn't work out the merge in advance, so it wasn't started." + (detail.isEmpty ? "" : " \(detail)")))
    }
    var seen: Set<String> = []
    let conflicts = fields.dropFirst().filter { seen.insert($0).inserted }
    if r.status == 1, conflicts.isEmpty {
      return .failure(GitError("Git reported a conflict without naming a file, so the merge wasn't started."))
    }
    return .success(ProspectiveMerge(tree: tree, conflicts: r.status == 1 ? conflicts : []))
  }

  /// Untracked files in the checkout that sit where the merge result `result` (a tree) has a
  /// path `head` doesn't. Git refuses to overwrite untracked files but silently replaces
  /// ignored ones (a local `.env`), and `--no-overwrite-ignore` only protects fast-forwards,
  /// so this is checked here. The result tree is compared, not the incoming branch: with
  /// `merge.directoryRenames` a file the branch adds under a folder the base renamed lands
  /// under the new name. Assumes the index matches `head`, which the caller has verified.
  /// A scan that can't be completed is a failure, never "nothing in the way".
  package static func untrackedPathsInTheWay(_ cwd: String, head: String, result: String) -> Result<[String], GitError> {
    let r = g(cwd, ["diff", "--name-only", "-z", "--no-renames", "--diff-filter=A", head, result])
    guard r.ok else { return .failure(fail(r)) }
    guard let top = topLevel(cwd) else { return .failure(GitError("Couldn't find the checkout's top folder.")) }
    func kind(_ path: String) -> mode_t? {
      var st = stat()
      return lstat(path, &st) == 0 ? st.st_mode & S_IFMT : nil
    }
    // What is on disk at each added path, or at the first parent that isn't a folder (a
    // file where the merge needs a folder is in the way too).
    var obstacles: [String] = []
    var seen: Set<String> = []
    for path in r.stdout.split(separator: "\0") {
      var prefix = ""
      let parts = path.split(separator: "/")
      for (i, part) in parts.enumerated() {
        prefix += (prefix.isEmpty ? "" : "/") + part
        guard let k = kind(top + "/" + prefix) else { break }
        if i == parts.count - 1 || k != S_IFDIR {
          if seen.insert(prefix).inserted { obstacles.append(prefix) }
          break
        }
      }
    }
    // Git decides which of those are untracked, so a file tracked under another spelling
    // on a case-insensitive disk (a rename that only changes case) doesn't block the merge,
    // and an untracked one does. Git ignores case for ASCII letters only: anything on disk it
    // can't account for either way is in the way too.
    var blocked: [String] = []
    var rest = obstacles[...]
    while !rest.isEmpty {
      let chunk = rest.prefix(200)
      rest = rest.dropFirst(200)
      let specs = chunk.map { ":(icase,literal)" + $0 }
      let l = g(top, ["ls-files", "--others", "-z", "--"] + specs)
      guard l.ok else { return .failure(fail(l)) }
      let c = g(top, ["ls-files", "--cached", "-z", "--"] + specs)
      guard c.ok else { return .failure(fail(c)) }
      let tracked = c.stdout.split(separator: "\0").map(String.init)
      let others = l.stdout.split(separator: "\0").map(String.init).filter { path in
        !tracked.contains { $0.lowercased() == path.lowercased() && sameFile(top + "/" + $0, top + "/" + path) }
      }
      blocked += others
      for path in chunk {
        let name = path.lowercased()
        let known = (tracked + others).contains {
          let other = $0.lowercased()
          return other == name || other.hasPrefix(name + "/")
        }
        if !known, holdsAnything(top + "/" + path) { blocked.append(path) }
      }
    }
    var seenBlocked: Set<String> = []
    return .success(blocked.filter { seenBlocked.insert($0).inserted })
  }

  /// Two spellings of one file, on a disk that ignores case.
  private static func sameFile(_ a: String, _ b: String) -> Bool {
    var first = stat(), second = stat()
    return lstat(a, &first) == 0 && lstat(b, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
  }

  /// False for folders with nothing but folders in them, which Git replaces without a loss.
  private static func holdsAnything(_ path: String) -> Bool {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return true }
    guard let inside = FileManager.default.enumerator(atPath: path) else { return true }
    for case let name as String in inside {
      if lstat(path + "/" + name, &info) != 0 || info.st_mode & S_IFMT != S_IFDIR { return true }
    }
    return false
  }

  /// Files whose edits Git was told not to look for (`assume-unchanged`, `skip-worktree`) and
  /// that have some. `git status` calls them clean, and `git rebase --abort` overwrites them.
  /// A skipped file that isn't on disk, as in a sparse checkout, is fine.
  static func hiddenEdits(_ cwd: String) throws(GitError) -> [String] {
    guard let top = topLevel(cwd) else { throw GitError("Couldn't find the checkout's top folder.") }
    let marked = try checked(g(top, ["ls-files", "-v", "-z"], timeout: 60)).split(separator: "\0")
      .filter { $0.first == "S" || $0.first?.isLowercase == true }.map { String($0.dropFirst(2)) }
      .filter { entryExists(top + "/" + $0) }
    if marked.isEmpty { return [] }
    let index = try checked(g(top, ["rev-parse", "--path-format=absolute", "--git-path", "index"]))
    // Ask again with the marks taken off, in a copy. Its times decide which files Git reads.
    let copy = NSTemporaryDirectory() + "walrus-index-" + UUID().uuidString
    defer { unlink(copy) }
    guard copyfile(index, copy, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
      throw GitError("Couldn't read the checkout's index.")
    }
    for mark in ["--no-assume-unchanged", "--no-skip-worktree"] {
      _ = try checked(gitWithIndex(
        copy, ["-C", top] + throwawayIndexConfig + ["update-index", mark, "-z", "--stdin"], input: marked.joined(separator: "\0") + "\0"))
    }
    let edited = Set(try checked(gitWithIndex(
      copy, ["-C", top] + throwawayIndexConfig + ["diff", "--name-only", "--no-relative", "--no-ext-diff", "--ignore-submodules=all", "-z"]
    )).split(separator: "\0").map(String.init))
    return marked.filter(edited.contains)
  }

  static func hiddenEditsMessage(_ paths: [String]) -> String {
    "Git was told to ignore changes to \(firstFew(paths)), and there are some. Take the mark off with `git update-index --no-assume-unchanged` or `--no-skip-worktree`, then commit or discard them."
  }

  /// Keep the original branch. A recovery branch anchors detached HEAD and saves the working
  /// tree, with a separate parent for the staged tree when both versions are needed.
  public static func removeWorktreeKeepingBranch(path: String) -> Result<String?, GitError> {
    // Nobody will recreate this one, so name earlier work now if there is nothing newer.
    removeWorktreeSaving(path: path).map { $0.recoveryBranch ?? $0.earlierBranches.last }
  }

  /// What `removeWorktreeSaving` kept of a checkout it removed.
  struct WorktreeSave: Equatable, Sendable {
    /// The repository's main checkout.
    var main: String
    /// The commit the checkout was on.
    var head: String
    /// The `walrus-wt-delete-<n>` branch made for it: uncommitted work, or a detached HEAD.
    var recoveryBranch: String?
    /// The commit holding the files as they were on disk, when anything was uncommitted.
    var workingCommit: String?
    var extras: String?
    /// The index's tree, whenever `workingCommit` is set (it equals HEAD's when nothing was staged).
    var indexTree: String?
    /// Work saved at this path before and never put back, on branches of its own.
    var earlierBranches = [String]()
  }

  /// `removeWorktreeKeepingBranch`, saying exactly what was saved, so a caller that brings
  /// the checkout back doesn't have to infer it from the shape of the recovery commits.
  static func removeWorktreeSaving(
    path: String, listed: ListedWorktreeRemoval? = nil, cleanCheckout: GitWorktree? = nil,
    requireNoIgnored: Bool = false, keepNotes: Bool = false, checkoutLocked: Bool = false, skills: SkillStore? = nil,
    dropping: RemovalJournal.DoomedBranch? = nil
  ) -> Result<WorktreeSave, GitError> {
    do throws(GitError) {
      let lock = try removalLock(path)
      defer { close(lock) }
      if case .cleared(let kept, let main) = try finishRecreate(path) {
        // Cut off while it was coming back: it is gone again, with its saved work still noted.
        guard kept.isEmpty, listed == nil, cleanCheckout == nil, keepNotes,
          case let notes = try RemovalNotes(path, main: main), let head = notes.head else {
          throw GitError("The worktree was still being recreated, so it was cleared away. "
            + (kept.isEmpty ? "" : keptMessage(kept) + " ") + "Its saved work is kept.")
        }
        return .success(WorktreeSave(main: main, head: head, recoveryBranch: notes.recovery, workingCommit: notes.work))
      }
      guard !removalPending(path) else { throw GitError("Interrupted worktree removal at \(path). Recover it before retrying.") }
      let key = checkoutKey(path)
      let wts = worktrees(path)
      guard let main = wts.first, checkoutKey(main.path) != key,
        let wt = wts.dropFirst().first(where: { !$0.isBare && checkoutKey($0.path) == key }),
        let head = wt.head, wt.isDetached || wt.branch != nil else { throw GitError("Not a linked worktree with a commit.") }
      guard !wt.isLocked else { throw GitError("Unlock the worktree before removing it.") }
      guard (listed?.row.checkout ?? wt) == wt, (cleanCheckout ?? wt) == wt else {
        throw GitError("The confirmed checkout changed.")
      }
      try listed?.checkActivity()
      var job = try RemovalJournal(wt, main: main.path)
      // The graph already owns this lock while it rechecks the review.
      let operation = checkoutLocked ? nil : try lockCheckout(job.admin, wait: false)
      defer { if let operation { close(operation) } }
      let bulk = listed?.managedRoot != nil
      // Git can't see skill copies. Held until the folder is gone, so what is saved below is
      // what the fingerprints then prove unchanged.
      let held = try holdSkills(wt.path, common: job.common, skills)
      defer { held?.release() }
      let savesNothing = bulk || requireNoIgnored
      if savesNothing { try held?.refuseLeftovers() }
      let inventory = try inspectRemoval(wt.path, skills: held, bulk: savesNothing)
      try listed?.checkRegistration()
      var registration = RemovalInventory()
      try registration.walk(job.admin, administrative: true)
      let cleanOnly = bulk || cleanCheckout != nil
      let before = try WorktreeContents(wt.path, main: main.path, head: head, cleanOnly: cleanOnly,
                                        bulk: bulk, inventory: inventory)
      if requireNoIgnored {
        // Skill files Walrus placed and nobody changed can be placed again. Anything beside them counts.
        let ignored = try checked(g(wt.path, ["ls-files", "-z", "--others", "--ignored", "--exclude-standard"]))
        guard ignored.split(separator: "\0").allSatisfy({ inventory.exempt.contains(String($0)) }) else { throw GitError("Unexpected ignored files in the new checkout.") }
      }
      do { try held?.confirm() } catch { throw keptForSkills(error) }
      let bases = removedWorktreeRefBases(wt.path)
      job.discardNotes = !keepNotes
      job.doomed = dropping
      job.savedIndex = before.index
      var save = WorktreeSave(main: main.path, head: head)
      let tree = try checked(g(wt.path, ["rev-parse", "--verify", "\(head)^{tree}"]))
      let dirty = before.index != tree || before.working != tree || !before.extra.restricted.isEmpty
      var commit = head
      if !before.commits.isEmpty {
        let parents = before.commits.flatMap { ["-p", $0] }
        commit = try checked(g(wt.path, ["commit-tree", tree, "-p", head] + parents + ["-m", "Preserve worktree-only history"]))
      }
      if dirty {
        if before.index != tree && before.index != before.working {
          commit = try checked(g(wt.path, ["commit-tree", before.index, "-p", commit, "-m",
                                           "WIP: staged changes from a deleted Walrus thread"]))
        }
        let from = wt.branch.map { " on \($0)" } ?? ""
        commit = try checked(g(wt.path, ["commit-tree", before.working, "-p", commit, "-m",
                                        "WIP: uncommitted changes\(from) from a deleted Walrus thread"]))
        save.workingCommit = commit
        save.indexTree = before.index
      }
      var extras = before.extra
      if dirty { extras.exact = true }
      save.extras = try extras.save(in: wt.path)
      try job.record()
      removalCheckpoint?(.prepared)
      do throws(GitError) {
        do { try held?.save(removal: job.id, returning: keepNotes) } catch { throw keptForSkills(error) }
        removalCheckpoint?(.skills)
        if dirty || wt.isDetached || !before.commits.isEmpty {
          if let previous = job.retry(before, head: head) {
            job.branch = previous.branch
            save.recoveryBranch = previous.branch
            commit = previous.tip
            if dirty { save.workingCommit = commit }
          } else {
            let name = try createDeleteBranch(wt.path, commit: commit, job: &job)
            save.recoveryBranch = name
            let receipt = RemovalJournal.Receipt(branch: name, tip: commit, head: head, index: before.index,
                                                  working: before.working, extras: before.extra, root: job.rootID)
            try? JSONEncoder().encode(receipt).write(to: job.receipt, options: .atomic)
          }
        }
        removalCheckpoint?(.branch)
        save.earlierBranches = try keepEarlierWork(wt.path, main: main.path)
        job.wroteNotes = true
        try job.record()
        try saveRemovalNotes(save, bases: bases)
        removalCheckpoint?(.notes)
        guard worktrees(main.path).contains(wt) else { throw GitError("Worktree changed during the save.") }
        try job.lockRegistration()
        removalCheckpoint?(.locked)
        var locked = RemovalInventory()
        try locked.walk(job.admin, administrative: true, expected: job.adminID)
        try job.move()
        removalCheckpoint?(.moved)
        guard job.rootID.matches(job.parked), absoluteGitDir(job.parked).map(checkoutKey) == checkoutKey(job.admin),
          topLevel(job.parked).map(checkoutKey) == checkoutKey(job.parked) else { throw GitError("Worktree identity changed.") }
        let moved = try inspectRemoval(job.parked, movedFrom: wt.path, skills: held, bulk: savesNothing)
        let after = try WorktreeContents(job.parked, main: main.path, head: head, cleanOnly: cleanOnly,
          bulk: bulk, inventory: moved, lockedIndex: job.admin + "/index")
        guard before.working == after.working, before.index == after.index, after.commits.isEmpty,
          before.extra.raw == after.extra.raw, before.extra.restricted == after.extra.restricted,
          before.ignored == after.ignored, before.fingerprint == after.fingerprint else {
          throw GitError("Changes were made during the save. Review the worktree and retry.")
        }
        removalCheckpoint?(.verified)
        if let listed, bulk, let base = listed.row.base {
          guard baseBranch(main.path) == base, commitID(main.path, "refs/heads/" + base) == listed.row.baseTip else {
            throw GitError("The base changed during removal.")
          }
        }
        if let branch = save.recoveryBranch, commitID(main.path, "refs/heads/" + branch) != commit {
          throw GitError("The recovery branch changed during removal.")
        }
        guard worktrees(main.path).contains(where: {
          $0.path == wt.path && $0.branch == wt.branch && $0.head == head && $0.isLocked
        }) else { throw GitError("Git registration or HEAD changed during removal.") }
        try verifyRemovalNotes(save, base: bases[0])
        // Git has no atomic compare-and-remove. The old name cannot target these
        // files after rename. Open descriptors and external ref writers can still race.
        try job.unregister()
        removalCheckpoint?(.unregistered)
        // Both renames are still reversible. Catch changes from writers already
        // inside either directory during the slower Git checks.
        var final = RemovalInventory(), admin = RemovalInventory()
        try final.walk(job.parked, expected: job.rootID)
        try admin.walk(job.registration, administrative: true, expected: job.adminID)
        guard final.fingerprint == before.fingerprint, admin.fingerprint == locked.fingerprint else {
          throw GitError("Checkout or registration changed during verification.")
        }
        var decision = job
        decision.committed = true
        try decision.record()
        job = decision
        removalCheckpoint?(.committed)
        try job.finish()
        return .success(save)
      } catch {
        if job.committed { job.noteCleanupFailure(); throw GitError(job.remaining(error)) }
        do throws(GitError) {
          if try !job.rollback() { return .failure(GitError("Checkout moved or replaced at \(wt.path).\(job.recovery)")) }
        }
        catch { throw GitError(job.remaining(error)) }
        held?.undo()
        throw GitError("Worktree restored at \(wt.path). \(error.message)\(job.recovery)")
      }
    } catch { return .failure(error) }
  }

  static let deleteBranchPrefix = "walrus-wt-delete-"

  /// Git-dir markers of an unfinished merge, rebase, cherry-pick, revert or bisect.
  static let inProgressOperations = [
    "MERGE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_START",
  ]

  static func checked(_ r: Shell.Result) throws(GitError) -> String {
    guard r.ok else { throw fail(r) }
    // Paths may end in CR or LF. Drop only Git's terminating LF, even after a CR.
    let bytes = r.stdout.utf8
    return bytes.last == 10 ? String(decoding: bytes.dropLast(), as: UTF8.self) : r.stdout
  }

  /// Settings that would let an index other than the live one hide edits or start helpers:
  /// hooks, a split index (whose shared part git looks for beside the live index), a file
  /// system monitor's cached answers, and `core.ignoreStat`.
  static let throwawayIndexConfig = [
    "-c", "core.hooksPath=/dev/null", "-c", "core.splitIndex=false", "-c", "core.fsmonitor=false",
    "-c", "core.ignoreStat=false", "-c", "core.fileMode=true",
  ]

  /// Git reading and writing `index` instead of the checkout's own index. It runs in
  /// `gitEnvironment`, not through `/usr/bin/env`: an inherited `GIT_CONFIG_COUNT`,
  /// `GIT_CONFIG_PARAMETERS` or `GIT_CONFIG_KEY_*` would otherwise add settings after the
  /// `-c` overrides were read, and `GIT_DIR` or `GIT_WORK_TREE` would point it elsewhere.
  static func gitWithIndex(_ index: String, _ args: [String], input: String? = nil, timeout: TimeInterval = 60)
    -> Shell.Result
  {
    guard let git = Shell.which("git") else { return Shell.Result(status: 127, stdout: "", stderr: "not found: git") }
    var env = Shell.gitEnvironment()
    env["GIT_INDEX_FILE"] = index
    return Shell.capture(git, args, env: env, cwd: nil, timeout: timeout, input: input)
  }

  /// A fresh index hashes files tracked by either HEAD or the live index, plus nonignored
  /// untracked files. Neither cached stat information nor status settings can hide edits.
  static func workingTreeForRemoval(_ path: String, headTree: String) throws(GitError) -> String {
    let inventory = try inspectRemoval(path)
    var extra = WorktreeExtras()
    return try workingTreeForRemoval(path, headTree: headTree, inventory: inventory, extra: &extra)
  }

  static func workingTreeForRemoval(_ path: String, headTree: String, inventory: RemovalInventory,
                                    extra: inout WorktreeExtras) throws(GitError) -> String {
    let sparse = try checked(g(path, ["config", "--type=bool", "--default=false", "--get", "core.sparseCheckout"]))
    guard sparse == "false" else {
      throw GitError("Save your work and disable sparse checkout before retrying removal.")
    }
    let gitDir = try checked(g(path, ["rev-parse", "--absolute-git-dir"]))
    guard !inProgressOperations.contains(where: { FileManager.default.fileExists(atPath: gitDir + "/" + $0) }) else {
      throw GitError("Finish or abort the Git operation in this worktree before retrying removal.")
    }
    // Deinitialized submodules can still have local-only commits in this worktree's git dir.
    guard !FileManager.default.fileExists(atPath: gitDir + "/modules") else {
      throw GitError("Back up the worktree's local submodule repositories and remove the worktree manually.")
    }
    let index = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-wt-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    let config = throwawayIndexConfig + (volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"])
    func gi(_ args: [String], input: String? = nil) throws(GitError) -> String {
      try checked(gitWithIndex(index, ["-C", path] + config + args, input: input))
    }
    _ = try gi(["read-tree", headTree])
    // Overlay live entries, including intent-to-add. A staged deletion leaves its HEAD path
    // tracked here so even a newly ignored working copy is saved. Git C-quotes raw path bytes
    // for the line-oriented --index-info format.
    let stagedEntries = g(path, ["-c", "core.quotePath=true", "ls-files", "--stage"])
    guard stagedEntries.ok else { throw fail(stagedEntries) }
    _ = try gi(["update-index", "--index-info"], input: stagedEntries.stdout)
    /// Where case doesn't count, a file whose rename was staged is here under both names. Keep
    /// the one it has now. Returns what is left, by its form without case.
    func oneSpelling(_ spellings: [String: String]) throws(GitError) -> [String: [String]] {
      let names = try gi(["ls-files", "-z"]).split(separator: "\0").map(String.init)
      var same = Dictionary(grouping: names) { checkoutKey($0, ignoringCase: true) }
      guard same.contains(where: { $0.value.count > 1 }) else { return same }
      let old = Set(try gi(["ls-tree", "-r", "-z", "--name-only", headTree]).split(separator: "\0").map(String.init))
      var stale = [String]()
      for (key, both) in same where both.count > 1 {
        // A commit can have both names, on a disk that can't. That is how it was.
        if both.allSatisfy(old.contains) { continue }
        guard let kept = both.first(where: { $0 == spellings[key] }) ?? both.first(where: { !old.contains($0) }) else { continue }
        stale += both.filter { $0 != kept }
        same[key] = [kept]
      }
      if !stale.isEmpty { _ = try gi(["update-index", "--force-remove", "-z", "--stdin"], input: stale.map { $0 + "\0" }.joined()) }
      return same
    }
    // Git refuses to add a file while it is listed under another spelling.
    if let spellings = inventory.spellings { _ = try oneSpelling(spellings) }
    _ = try gi(["add", "-A"])
    if !inventory.copies.isEmpty {
      _ = try gi(["rm", "-r", "-q", "-f", "--cached", "--ignore-unmatch", "--"] + inventory.copies.map { ":(top,literal)" + $0 })
    }
    if let spellings = inventory.spellings {
      for (key, names) in try oneSpelling(spellings) {
        guard names.count == 1, let disk = spellings[key], disk != names[0] else { continue }
        extra.spellings = extra.spellings ?? [:]
        extra.spellings?[names[0]] = disk
      }
    }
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
    // git add runs clean filters, including EOL conversion. Hash the actual regular
    // files in one batch. Feed C-quoted paths back to Git to preserve tabs and newlines.
    let regular = entries.split(separator: "\0").filter { $0.hasPrefix("100") }
    let quoted = try gi(["-c", "core.quotePath=true", "ls-files", "--stage"])
      .split(separator: "\n").filter { $0.hasPrefix("100") }
    guard regular.count == quoted.count, !entries.contains("\u{fffd}") else {
      throw GitError("Can't identify all files to save.")
    }
    if !regular.isEmpty {
      let paths = quoted.map { String($0.drop(while: { $0 != "\t" }).dropFirst()) + "\n" }.joined()
      let hashes = try gi(["hash-object", "-w", "--no-filters", "--stdin-paths"], input: paths).split(separator: "\n")
      guard hashes.count == regular.count else { throw GitError("Incomplete raw file comparison.") }
      var changes = ""
      for (i, raw) in hashes.enumerated() {
        let entry = regular[i]
        guard let tab = entry.firstIndex(of: "\t") else { throw GitError("Unreadable index path.") }
        let name = String(entry[entry.index(after: tab)...])
        if inventory.privateFiles.contains(name) { extra.restricted.append(name) }
        if entry.dropFirst(7).prefix(raw.count) != raw {
          extra.raw[name] = String(raw)
          changes += "\(entry.prefix(6)) \(raw)\t\(name)\0"
        }
      }
      if !changes.isEmpty { _ = try gi(["update-index", "-z", "--index-info"], input: changes) }
    }
    return try gi(["write-tree"])
  }

  /// Undo a checkout acquired for an abandoned spawn. Even a checkout hook can leave
  /// local work, so only discard a pristine checkout and compare-and-delete its original ref.
  package static func discardUnusedWorktree(_ wt: NewWorktree) -> Result<Void, GitError> {
    discardUnusedWorktree(wt, skills: nil)
  }

  package static func discardUnusedWorktree(_ wt: NewWorktree, skills: SkillStore?) -> Result<Void, GitError> {
    // Whatever happens next, no thread will start in this checkout as a new one.
    FreshWorktrees.forget(wt.path, token: wt.freshToken)
    let target = realPath(wt.path)
    let trees = worktrees(wt.repo)
    let doomed = RemovalJournal.DoomedBranch(wt.branch, in: wt.repo, unused: true)
    let kept = GitError("Couldn't verify that the new checkout and branch are safe to discard.")
    do throws(GitError) {
      guard !trees.isEmpty, !trees.contains(where: { $0.branch == wt.branch && $0.path != target }) else {
        throw kept
      }
      if let checkout = trees.first(where: { $0.path == target }) {
        guard checkout.branch == wt.branch, checkout.head == wt.head, !checkout.isLocked else { throw kept }
        _ = try removeWorktreeSaving(path: wt.path, cleanCheckout: checkout, requireNoIgnored: true, skills: skills,
                                     dropping: doomed).get()
        if commitID(wt.repo, "refs/heads/" + wt.branch) == nil { return .success(()) }
        throw GitError("The checkout is gone, but its branch stays because it is in use or changed.")
      }
      guard let doomed, doomed.tip == wt.head, doomed.delete(in: wt.repo) else { throw kept }
      return .success(())
    } catch {
      return .failure(GitError("\(error.message) Inspect branch '\(wt.branch)' and worktree \(wt.path)."))
    }
  }

  private static func createDeleteBranch(_ path: String, commit: String, job: inout RemovalJournal) throws(GitError) -> String {
    // A number can be blocked by a lock Git left behind, so each attempt takes another.
    // An empty expected old value ensures a concurrent cleanup cannot overwrite a branch.
    for attempt in 0..<5 {
      let name = deleteBranchPrefix + String(try nextDeleteBranchNumber(path) + attempt)
      job.branch = name
      try job.record()
      if g(path, ["update-ref", "refs/heads/\(name)", commit, ""]).ok { return name }
      job.branch = nil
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
  static func realPath(_ path: String) -> String { existingRealPath(path) ?? path }

  /// realpath(3), nil when `path` doesn't exist.
  static func existingRealPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
  }

  /// Unattended cleanup must preserve local work even when Git reports a clean checkout.
  public static func removeWorktreeAndBranch(
    repo: String, path: String, branch: String?, force: Bool
  ) -> Result<Void, GitError> {
    let tip = branch.flatMap { commitID(repo, "refs/heads/" + $0) }
    if force {
      if case .failure(let error) = removeWorktree(repo: repo, path: path, force: true) { return .failure(error) }
    } else {
      do throws(GitError) {
        let target = realPath(path)
        guard let checkout = worktrees(repo).dropFirst().first(where: { $0.path == target }),
          checkout.head != nil, let current = checkout.branch, !checkout.isLocked,
          branch == nil || branch == "" || branch == current
        else { throw GitError("Worktree kept. Check its branch, HEAD and lock status before removing it.") }
        _ = try removeWorktreeSaving(path: path, cleanCheckout: checkout, 
                                     dropping: branch == current ? .init(current, in: repo, unused: false) : nil).get()
        if branch == current, commitID(repo, "refs/heads/" + current) != nil {
          throw GitError("Worktree removed, but branch '\(current)' was kept: it isn't merged, is in use or changed.")
        }
        return .success(())
      } catch {
        return .failure(error)
      }
    }
    if let branch, !branch.isEmpty {
      if let now = commitID(repo, "refs/heads/" + branch), now != tip {
        return .failure(GitError("Worktree removed, but branch '\(branch)' was kept: it has new commits."))
      }
      let r = g(repo, ["branch", "-D", branch])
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
    var cut = false
    /// Only the first `maxBytes` of a tracked diff are ever used, so git is stopped there
    /// instead of holding a monorepo-sized diff in memory first.
    func bounded(_ args: [String]) -> String {
      let r = Shell.runBounded(
        ["git", "-c", "core.quotepath=off", "-C", root] + args, timeout: 30, maxStdoutBytes: maxBytes)
      cut = r.truncated
      return r.stdout
    }
    // `--no-ext-diff`: a `diff.external` tool would print its own format (or open a window).
    if hasStaged {
      text = bounded(["diff", "--cached", "--no-color", "--no-ext-diff", "-M"])
    } else {
      let hasHead = g(root, ["rev-parse", "--verify", "--quiet", "HEAD"]).ok
      text = hasHead ? bounded(["diff", "HEAD", "--no-color", "--no-ext-diff", "-M"]) : ""
      for f in files where f.area == .untracked && text.utf8.count < maxBytes {
        // Only the first `maxBytes` are kept, so a large new file (a log, a build output)
        // isn't read whole into memory just to be cut.
        let size = (try? FileManager.default.attributesOfItem(atPath: root + "/" + f.path))?[.size] as? Int ?? 0
        text += size > maxBytes ? "New file \(f.path) (\(size) bytes, not shown)\n" : untrackedDiff(root, path: f.path)
      }
    }
    if cut || text.utf8.count > maxBytes {
      text = CommitMessageAI.utf8Prefix(text, bytes: maxBytes) + "\n[diff truncated]\n"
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

  /// Cursor only reads stdin without a positional prompt. Its read-only ask
  /// mode uses --trust in the scratch directory to avoid a workspace prompt.
  private static let commandsByAgent = [
    "claude": [["claude", "-p", "--model", "haiku", prompt], ["claude", "-p", prompt]],
    "codex": [["codex", "exec", prompt]],
    "agy": [["agy", "-p", prompt]],
    "grok": [["grok", "-p", combinedPromptArg]],
    "cursor": [["cursor-agent", "-p", "--mode", "ask", "--trust"]],
  ]

  public static func commands(agent: String) -> [[String]] {
    commandsByAgent[agent] ?? [["claude", "-p", prompt]]
  }

  /// Exclude the fallback so a custom agent never sends the diff to another provider.
  package static let supportedAgents = Set(commandsByAgent.keys)

  /// The agent whose CLI may write a commit message for a thread running `agent`, or nil when
  /// the button must not be offered. `available` is the agents that are on and installed.
  package static func generator(for agent: String, available: [AgentSpec]) -> AgentSpec? {
    supportedAgents.contains(agent) ? available.first { $0.id == agent } : nil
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

  public static func generate(agent: String, cwd: String, diff: String) -> Result<String, GitError> {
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
      let r = Shell.runWithInput(exe, args, input: input, cwd: dir, timeout: 60)
      let out = clean(r.stdout)
      if r.ok, !out.isEmpty { return .success(out) }
      lastErr = r.status == 124 ? "timed out" : (r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
      if lastErr.isEmpty { lastErr = "no output (exit \(r.status))" }
    }
    return .failure(GitError(lastErr))
  }
}
