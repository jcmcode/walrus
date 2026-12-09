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
  public static func mergeIntoBase(
    mainRepo: String, branch: String, base: String, tip confirmed: String? = nil, baseTip confirmedBase: String? = nil
  ) -> Result<String, MergeFailure> {
    mergeIntoBase(mainRepo: mainRepo, branch: branch, base: base, tip: confirmed, baseTip: confirmedBase, stage: { _ in })
  }

  /// `mergeIntoBase`, calling `stage` at each step after the merge commit exists.
  package static func mergeIntoBase(
    mainRepo: String, branch: String, base: String, tip confirmed: String?, baseTip confirmedBase: String?,
    stage: (MergeStage) -> Void
  ) -> Result<String, MergeFailure> {
    func refuse(_ message: String) -> Result<String, MergeFailure> {
      .failure(MergeFailure(message: message, nothingChanged: true))
    }
    guard let gitDir = absoluteGitDir(mainRepo) else { return refuse("The main checkout isn't a Git repository.") }
    // Without the lock two merges could interleave their checks and their cleanup, so a
    // lock that can't be taken refuses the merge.
    let lock = open(gitDir + "/walrus-merge.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else {
      return refuse("Couldn't open the merge lock in \(gitDir) (\(String(cString: strerror(errno)))).")
    }
    defer { close(lock) }  // closing the descriptor releases the lock
    var locked = flock(lock, LOCK_EX)
    while locked != 0, errno == EINTR { locked = flock(lock, LOCK_EX) }
    guard locked == 0 else {
      return refuse("Couldn't lock the main checkout for merging (\(String(cString: strerror(errno)))).")
    }
    return mergeIntoBaseLocked(
      mainRepo: mainRepo, gitDir: gitDir, branch: branch, base: base, confirmed: confirmed, confirmedBase: confirmedBase,
      stage: stage)
  }

  private static func mergeIntoBaseLocked(
    mainRepo: String, gitDir: String, branch: String, base: String, confirmed: String?, confirmedBase: String?,
    stage: (MergeStage) -> Void
  ) -> Result<String, MergeFailure> {
    func refuse(_ message: String) -> Result<String, MergeFailure> {
      .failure(MergeFailure(message: message, nothingChanged: true))
    }
    func mergeHead() -> String? {
      (try? String(contentsOfFile: gitDir + "/MERGE_HEAD", encoding: .utf8))?
        .split(whereSeparator: \.isNewline).first.map(String.init)
    }
    func baseMoved() -> Result<String, MergeFailure> {
      .failure(
        MergeFailure(
          message: "'\(base)' or the main checkout changed after you confirmed the merge.", nothingChanged: true,
          baseMoved: true))
    }

    if let refusal = baseCheckoutRefusal(
      base: base, current: currentBranch(mainRepo), dirty: hasTrackedChanges(mainRepo),
      busy: operationInProgress(mainRepo))
    {
      return refuse(refusal.message)
    }
    guard let tip = commitID(mainRepo, "refs/heads/\(branch)") else {
      return refuse("The branch '\(branch)' no longer exists.")
    }
    if let confirmed, confirmed != tip {
      return .failure(
        MergeFailure(
          message: "'\(branch)' changed after you confirmed the merge.", nothingChanged: true, sourceMoved: true))
    }
    guard let before = commitID(mainRepo, "HEAD") else { return refuse("The main checkout has no commits yet.") }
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
      let files = result.conflicts
      let names = files.prefix(3).joined(separator: ", ") + (files.count > 3 ? " and \(files.count - 3) more" : "")
      return refuse(
        "'\(branch)' conflicts with '\(base)' in \(names). Merge '\(base)' into '\(branch)' in the worktree and resolve it there, then try again."
      )
    }
    switch untrackedPathsInTheWay(mainRepo, head: before, result: result.tree) {
    case .failure(let e):
      return refuse(
        "Couldn't check whether the merge would overwrite untracked files in the main checkout, so it wasn't started. \(e.message)"
      )
    case .success(let blocked) where !blocked.isEmpty:
      let names = blocked.prefix(3).joined(separator: ", ") + (blocked.count > 3 ? " and \(blocked.count - 3) more" : "")
      return refuse(
        "The merge would overwrite files in the main checkout that Git doesn't track (\(names)). Move them out of the way first.")
    case .success: break
    }

    // Hooks a merge would run before committing it. Running it can take long and run anything,
    // so the checks after it are the ones that count.
    if let refusal = runPreMergeCommitHook(mainRepo, gitDir: gitDir, tree: result.tree) { return refuse(refusal) }

    // The checks above took time. Look once more that this is still the confirmed branch at
    // the confirmed commit; from here on nothing depends on it staying so, because the
    // merge is published by moving `base` only if it is still at `before`.
    guard currentBranch(mainRepo) == base, commitID(mainRepo, "HEAD") == before, mergeHead() == nil else {
      return baseMoved()
    }

    // The merge commit is built outside the checkout from the tree checked above, with the two
    // confirmed commits as its parents. Merging the commit loses the branch name Git would put
    // in the message, so say it. Signed when the user signs commits, as `git merge` would.
    let into = ["main", "master"].contains(base) ? "" : " into \(base)"
    let sign = g(mainRepo, ["config", "--type=bool", "--get", "commit.gpgsign"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    let made = g(
      mainRepo,
      ["commit-tree", result.tree, "-p", before, "-p", tip, "-m", "Merge branch '\(branch)'\(into)"] + (sign ? ["-S"] : []),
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

    // The order, chosen for the smallest window that can't be undone: the checkout's index and
    // files are brought to the merge first, while `base` still points at the confirmed
    // commit, and `base` moves last, only from that commit (`update-ref` with the old value).
    // A checkout update that fails partway is undone file by file before anything else
    // happens; a base that moved meanwhile gets the files taken back. If Walrus dies between
    // the two steps, the checkout holds the merge result as staged changes on top of the
    // confirmed commit: nothing is lost, and `git read-tree -m -u <merge> <base>` undoes it.

    // `read-tree` refuses to overwrite untracked files but, like `git merge`, replaces
    // ignored ones (a local `.env`), so they are looked for again: one may have appeared
    // since the first scan, during the hook.
    switch untrackedPathsInTheWay(mainRepo, head: before, result: result.tree) {
    case .failure(let e):
      return refuse("Couldn't check for untracked files in the way, so nothing was merged. \(e.message)")
    case .success(let blocked) where !blocked.isEmpty:
      let names = blocked.prefix(3).joined(separator: ", ") + (blocked.count > 3 ? " and \(blocked.count - 3) more" : "")
      return refuse(
        "The merge would overwrite files in the main checkout that Git doesn't track (\(names)). Move them out of the way first.")
    case .success: break
    }
    stage(.updatingCheckout)
    // What each path the merge touches is now, so a failed update can be undone without
    // touching anything that wasn't this attempt's doing.
    let snapshot: CheckoutSnapshot
    switch CheckoutSnapshot.take(mainRepo, gitDir: gitDir, from: before, to: merge) {
    case .failure(let e):
      return refuse("Couldn't record the main checkout's files before updating them, so nothing was merged. \(e.message)")
    case .success(let taken): snapshot = taken
    }
    // Something appeared where the merge adds a file since the scan (a build wrote an ignored
    // `.env`): `read-tree` would replace it, so nothing is written.
    if !snapshot.inTheWay.isEmpty {
      snapshot.discard()
      let blocked = snapshot.inTheWay
      let names = blocked.prefix(3).joined(separator: ", ") + (blocked.count > 3 ? " and \(blocked.count - 3) more" : "")
      return refuse(
        "The merge would overwrite files in the main checkout that Git doesn't track (\(names)). Move them out of the way first.")
    }
    // Keeping a file changes its ctime, which the index records: refreshed after, and before
    // the HEAD check, so nothing runs between that check and `read-tree`.
    _ = g(mainRepo, ["update-index", "-q", "--refresh"])
    // Bound to the expected HEAD, checked last before the files are touched: a checkout
    // switched to another branch keeps that branch's files, and the merge still goes to `base`.
    let headNow = headRef()
    guard headNow == ref else {
      snapshot.discard()
      guard g(mainRepo, ["update-ref", "-m", reason, ref, merge, before]).ok else { return baseMoved() }
      return .failure(
        MergeFailure(
          message:
            "'\(branch)' was merged into '\(base)' (merge commit \(short)), but the main checkout had switched to \(place(headNow)) by then, so its files were left as they are. Switch it to '\(base)' to see the merge.",
          nothingChanged: false, landed: true))
    }
    guard commitID(mainRepo, "HEAD") == before, mergeHead() == nil else {
      snapshot.discard()
      return baseMoved()
    }
    let checkout = g(mainRepo, ["read-tree", "-m", "-u", before, merge], timeout: 120)
    guard checkout.ok else {
      let why = fail(checkout).message
      switch snapshot.undo() {
      case .success(let leftAsFound):
        let note = leftAsFound.isEmpty ? "" : " Changes that weren't the merge's were left as found: \(leftAsFound.prefix(3).joined(separator: ", "))."
        return .failure(
          MergeFailure(
            message:
              "The main checkout's files couldn't be brought to the merge, so nothing was merged, and every file it had already changed was put back. \(why)\(note)",
            nothingChanged: true))
      case .failure(let e):
        return .failure(
          MergeFailure(
            message:
              "Nothing was merged ('\(base)' is still at \(before.prefix(8))), but the main checkout's files couldn't be brought to the merge and not all of them could be put back (\(e.message)). \(why) Run `git status` in \(mainRepo).",
            nothingChanged: false))
      }
    }
    snapshot.discard()
    guard g(mainRepo, ["update-ref", "-m", reason, ref, merge, before]).ok else {
      // Something moved `base` during the update: take the files back to the confirmed commit.
      let back = g(mainRepo, ["read-tree", "-m", "-u", merge, before], timeout: 120)
      if back.ok, g(mainRepo, ["write-tree"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        == objectID(mainRepo, "\(before)^{tree}")
      {
        return baseMoved()
      }
      return .failure(
        MergeFailure(
          message:
            "'\(base)' moved while the main checkout's files were being brought to the merge, so the merge wasn't published, and the files couldn't all be taken back: they may still show the merge as staged changes. Run `git status` in \(mainRepo). \(fail(back).message)",
          nothingChanged: false))
    }
    _ = g(mainRepo, ["update-ref", "ORIG_HEAD", before])
    if headRef() != ref {
      return .failure(
        MergeFailure(
          message:
            "'\(branch)' was merged into '\(base)' (merge commit \(short)), but the main checkout switched to \(place(headRef())) while its files were being updated. Run `git status` in \(mainRepo) before you commit there.",
          nothingChanged: false, landed: true))
    }
    runPostMergeHook(mainRepo)
    return .success("Merge made by the 'ort' strategy.")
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
      let names = blocked.prefix(3).joined(separator: ", ") + (blocked.count > 3 ? " and \(blocked.count - 3) more" : "")
      return .failure(
        GitError("Updating the worktree would overwrite files Git doesn't track (\(names)). Move them out of the way first."))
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
  /// Only a path that held exactly `from`'s version (clean against the index, or absent
  /// where `from` has nothing) is ever put back, and only when it now shows something only
  /// this attempt could have produced: absent, a new file where it was, or `to`'s version.
  /// A path that was already the user's (an edit, even one equal to `to`'s version, or a
  /// folder in place of a file) is never touched, nor is one that now holds neither. Each
  /// clean file is kept as a hard link in the git dir: Git replaces a file rather than
  /// rewriting it, so the link keeps the original, which goes back with its inode, mode and
  /// times. Taken under the merge lock.
  struct CheckoutSnapshot {
    struct Entry {
      var path: String
      /// Not in `from`: the update would add it.
      var added: Bool
      /// It held `from`'s version.
      var old: Bool
      var device: dev_t = 0
      var inode: ino_t = 0
      var existed = false
      /// Its permission bits, which a merge that only flips the executable bit changes in
      /// place, on the same inode.
      var mode: mode_t = 0
      /// The hard link that keeps it, when it existed and was `from`'s.
      var kept: String?
    }
    let top: String
    let from: String
    let to: String
    /// This attempt's own folder under `walrus-merge-undo`: another attempt's, kept after a
    /// failed undo or a crash, is never touched.
    let keep: String
    var entries: [Entry]
    /// Something is at a path the merge adds (appeared since the obstacle scan): the update
    /// must not run, or `read-tree` would replace it.
    var inTheWay: [String] = []

    static func take(_ cwd: String, gitDir: String, from: String, to: String) -> Result<CheckoutSnapshot, GitError> {
      guard let top = topLevel(cwd) else { return .failure(GitError("the checkout's top folder is missing")) }
      let parent = gitDir + "/walrus-merge-undo"
      if mkdir(parent, 0o700) != 0, errno != EEXIST { return .failure(GitError("can't make \(parent)")) }
      let keep = parent + "/" + UUID().uuidString.lowercased()
      guard mkdir(keep, 0o700) == 0 else { return .failure(GitError("can't make \(keep)")) }
      func failed(_ e: GitError) -> Result<CheckoutSnapshot, GitError> {
        try? FileManager.default.removeItem(atPath: keep)
        return .failure(e)
      }
      let listed = g(top, ["--literal-pathspecs", "diff", "--name-status", "-z", "--no-renames", from, to])
      guard listed.ok else { return failed(fail(listed)) }
      let fields = listed.stdout.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
      var entries: [Entry] = []
      var i = 0
      while i + 1 < fields.count {
        entries.append(Entry(path: fields[i + 1], added: fields[i] == "A", old: false))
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
      for k in entries.indices {
        let full = top + "/" + entries[k].path
        var st = stat()
        let exists = lstat(full, &st) == 0
        let kind = exists ? st.st_mode & S_IFMT : 0
        entries[k].existed = exists
        if exists {
          entries[k].device = st.st_dev
          entries[k].inode = st.st_ino
          entries[k].mode = st.st_mode & 0o7777
        }
        if entries[k].added {
          entries[k].old = !exists
          // A folder of tracked files the merge removes (a folder becoming a file) is Git's to
          // replace; anything else there is someone's.
          if exists {
            let others = kind == S_IFDIR
              ? g(top, ["--literal-pathspecs", "ls-files", "--others", "-z", "--", entries[k].path]) : nil
            if others.map({ !$0.ok || !$0.stdout.isEmpty }) ?? true { inTheWay.append(entries[k].path) }
          }
        } else {
          entries[k].old = exists && (kind == S_IFREG || kind == S_IFLNK) && !dirty.contains(entries[k].path)
          if entries[k].old {
            let link = keep + "/\(k)"
            if linkat(AT_FDCWD, full, AT_FDCWD, link, 0) == 0 { entries[k].kept = link }
          }
        }
      }
      return .success(CheckoutSnapshot(top: top, from: from, to: to, keep: keep, entries: entries, inTheWay: inTheWay))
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
          Shell.runWithInput(Shell.which("git") ?? "git", ["-C", top, "hash-object", "--stdin"], input: $0, cwd: nil, timeout: 30)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
      default:
        return nil
      }
    }

    /// Puts back what this attempt changed. The paths that were already someone's own
    /// changes, left alone, come back by name; a path of ours that can't be put back is a
    /// failure, and then the kept copies stay in the git dir.
    func undo() -> Result<[String], GitError> {
      guard g(top, ["write-tree"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        == objectID(top, "\(from)^{tree}")
      else {
        return .failure(GitError("the index no longer matches the confirmed commit; copies of the files are in \(keep)"))
      }
      var leftAsFound: [String] = []
      var stuck: [String] = []
      var fromIndex: [String] = []
      for e in entries {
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
        var st = stat()
        let exists = lstat(full, &st) == 0
        let kind = exists ? st.st_mode & S_IFMT : 0
        // As it was: the same file (its mode put back if only that changed), or still nothing.
        if e.existed, exists, st.st_dev == e.device, st.st_ino == e.inode {
          if kind == S_IFREG, st.st_mode & 0o7777 != e.mode, chmod(full, e.mode) != 0 { stuck.append(e.path) }
          continue
        }
        if !e.existed, !exists { continue }
        // A folder is never anything this attempt wrote at a file's path, nor anything it removes.
        if kind == S_IFDIR {
          stuck.append(e.path)
          continue
        }
        let here = exists ? objectHere(e.path) : nil
        // Rewritten with the same contents (a mode-only change): the original goes back, or
        // at least its mode.
        if !e.added, exists, here != nil, here == objectID(top, "\(from):\(e.path)") {
          if let kept = e.kept {
            if rename(kept, full) != 0 { stuck.append(e.path) }
          } else if kind == S_IFREG, st.st_mode & 0o7777 != e.mode, chmod(full, e.mode) != 0 {
            stuck.append(e.path)
          }
          continue
        }
        let theirs = exists && here != objectID(top, "\(to):\(e.path)")
        if theirs {
          stuck.append(e.path)
          continue
        }
        if e.added {
          // It was absent and now holds the merge's file: this attempt's.
          if unlink(full) == 0 {
            var dir = (full as NSString).deletingLastPathComponent
            while dir.count > top.count, rmdir(dir) == 0 { dir = (dir as NSString).deletingLastPathComponent }
          } else {
            stuck.append(e.path)
          }
        } else if let kept = e.kept {
          // The original itself goes back over the merge's file, or into the empty place.
          let parent = (full as NSString).deletingLastPathComponent
          try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
          if rename(kept, full) != 0 { stuck.append(e.path) }
        } else {
          fromIndex.append(e.path)
        }
      }
      if !fromIndex.isEmpty {
        let r = Shell.runWithInput(
          Shell.which("git") ?? "git", ["-C", top, "checkout-index", "-f", "-u", "-z", "--stdin"],
          input: fromIndex.joined(separator: "\0") + "\0", cwd: nil, timeout: 120)
        if !r.ok {
          stuck += fromIndex
        } else {
          for e in entries where fromIndex.contains(e.path) && e.existed {
            var st = stat()
            if lstat(top + "/" + e.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG { _ = chmod(top + "/" + e.path, e.mode) }
          }
        }
      }
      // Verified, not assumed: each of ours is `from`'s version again.
      for e in entries where e.old && !stuck.contains(e.path) {
        var st = stat()
        let exists = lstat(top + "/" + e.path, &st) == 0
        let sameMode = st.st_mode & S_IFMT != S_IFREG || st.st_mode & 0o7777 == e.mode
        let back =
          e.added ? !exists : (exists && sameMode && objectHere(e.path) == objectID(top, "\(from):\(e.path)"))
        if !back { stuck.append(e.path) }
      }
      if !stuck.isEmpty {
        return .failure(GitError("still changed: \(stuck.prefix(3).joined(separator: ", ")); copies of the originals are in \(keep)"))
      }
      discard()
      return .success(leftAsFound)
    }
  }

  /// The object `rev` (`<commit>:<path>`, `<commit>^{tree}`) names, nil when there is none.
  fileprivate static func objectID(_ cwd: String, _ rev: String) -> String? {
    let r = g(cwd, ["rev-parse", "--verify", "--quiet", rev])
    let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// Where `mergeIntoBase` is between building the merge commit and finishing, for tests
  /// that put another process's change into exactly that gap.
  package enum MergeStage: Sendable { case publishing, updatingCheckout }

  /// The `pre-merge-commit` hook, run the way `git merge` runs it but with the merge result
  /// in a temporary index instead of the checkout's: the checkout isn't touched until the
  /// merge is published. Nil when there is no hook or it agrees; otherwise why the merge
  /// was refused. `commit-msg` and `prepare-commit-msg` don't run: the message is fixed.
  private static func runPreMergeCommitHook(_ cwd: String, gitDir: String, tree: String) -> String? {
    let index = gitDir + "/walrus-merge-index"
    try? FileManager.default.removeItem(atPath: index)
    defer { try? FileManager.default.removeItem(atPath: index) }
    var env = Shell.environment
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

  package static func prospectiveMerge(_ cwd: String, onto: String, incoming: String) -> Result<ProspectiveMerge, GitError> {
    let r = g(cwd, ["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", onto, incoming], timeout: 120)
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
    // on a case-insensitive disk (a rename that only changes case) doesn't block the merge.
    var blocked: [String] = []
    var rest = obstacles[...]
    while !rest.isEmpty {
      let chunk = rest.prefix(200)
      rest = rest.dropFirst(200)
      let l = g(top, ["--literal-pathspecs", "ls-files", "--others", "-z", "--"] + chunk)
      guard l.ok else { return .failure(fail(l)) }
      blocked += l.stdout.split(separator: "\0").map(String.init)
    }
    return .success(blocked)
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

  /// Git-dir markers of an unfinished merge, rebase, cherry-pick, revert or bisect.
  static let inProgressOperations = [
    "MERGE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_START",
  ]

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
    // Whatever happens next, no thread will start in this checkout as a new one.
    FreshWorktrees.forget(wt.path, token: wt.freshToken)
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
