import Foundation
import WalrusCore

/// A plan as `Git.planOperation` would confirm it now: the checkout, its branch and the tips.
private func plan(_ operation: GitOperation, _ checkout: String, refs: [String] = []) -> GitOperationPlan {
  var plan = GitOperationPlan(
    operation: operation, checkout: checkout, title: "", headline: "", actionTitle: "", command: "")
  let head = rev(checkout, ["symbolic-ref", "-q", "HEAD"])
  plan.branch = head.isEmpty ? nil : String(head.dropFirst("refs/heads/".count))
  for ref in ["HEAD"] + refs { plan.tips[ref] = rev(checkout, ["rev-parse", "--verify", "-q", ref + "^{commit}"]) }
  return plan
}

private func mergePlan(_ source: String, into target: String, _ checkout: String, remote: Bool = false, fast: Bool = false) -> GitOperationPlan {
  let name = GitBranchName(source, remote: remote)
  return plan(.merge(name, into: target, fastForward: fast), checkout, refs: [name.fullRef, "refs/heads/" + target])
}

private func rebasePlan(_ branch: String, _ checkout: String, onto: GitBranchName = .init("main")) -> GitOperationPlan {
  plan(.rebase(branch, onto: onto), checkout, refs: [onto.fullRef, "refs/heads/" + branch])
}

/// Runs `plan`. `meanwhile` happens after the plan was made again, so only the runner's own
/// checks can notice it.
private func run(_ plan: GitOperationPlan, repo: String? = nil, meanwhile: () -> Void = {})
  -> Result<GitOperationResult, GitOperationFailure>
{
  Git.runOperation(plan, repo: repo ?? plan.checkout, root: "sibling") { meanwhile(); return $0 }
}

/// Everything an operation that refuses must leave alone: HEAD, its branch, all branches, the
/// status with ignored files, and what the files hold.
private func picture(_ dir: String) -> String {
  let files = (FileManager.default.enumerator(atPath: dir)?.allObjects as? [String] ?? []).sorted()
    .filter { !$0.hasPrefix(".git") }
  return ([
    rev(dir, ["symbolic-ref", "-q", "HEAD"]), rev(dir, ["rev-parse", "HEAD"]),
    rev(dir, ["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/walrus"]),
    rev(dir, ["status", "--porcelain", "--ignored"]),
  ] + files.map { $0 + "=" + ((try? String(contentsOfFile: dir + "/" + $0, encoding: .utf8)) ?? "") }).joined(separator: "\n")
}

/// main: base, main1. topic: base, one, two. The two sides touch different files. On main.
private func forkedRepo() throws -> String {
  let dir = makeRepo()
  write(dir, "a.txt", "a\n")
  write(dir, ".gitignore", ".env\n")
  try commit(dir, "base")
  try git(dir, ["switch", "-qc", "topic"])
  write(dir, "one.txt", "1\n")
  try commit(dir, "one")
  write(dir, "two.txt", "2\n")
  try commit(dir, "two")
  try git(dir, ["switch", "-q", "main"])
  write(dir, "m.txt", "m\n")
  try commit(dir, "main1")
  return dir
}

private func commit(_ dir: String, _ message: String) throws {
  try git(dir, ["add", "-A"])
  try git(dir, ["commit", "-qm", message])
}

private func hook(_ dir: String, _ name: String, _ script: String) {
  write(dir, ".git/hooks/" + name, "#!/bin/sh\n" + script + "\n")
  chmod(dir + "/.git/hooks/" + name, 0o755)
}

func gitOperationRunTests(_ t: T) throws {
  func repo(_ body: (String) throws -> Void) throws {
    let dir = try forkedRepo()
    defer { removeCheckout(dir) }
    try body(dir)
  }
  /// The run refuses with a message containing `part` (nil: `.changed`) and changes nothing.
  func refuses(
    _ plan: GitOperationPlan, _ part: String?, meanwhile: () -> Void = {}, line: UInt = #line
  ) {
    var before = ""
    let result = run(plan) { meanwhile(); before = picture(plan.checkout) }
    switch (result, part) {
    case (.success(let r), _): t.fail("ran: \(r.message)", line: line)
    case (.failure(.changed), nil): break
    case (.failure(.failed(let message)), let part?): t.expect(message.contains(part), message, line: line)
    case (.failure(let failure), _): t.fail("\(failure)", line: line)
    }
    t.eq(picture(plan.checkout), before, line: line)
  }
  func undoRefuses(_ undo: GitUndo, _ part: String, line: UInt = #line) {
    let before = picture(undo.checkout)
    t.expect(Git.undoBlocker(undo)?.contains(part) == true, "\(Git.undoBlocker(undo) ?? "no blocker")", line: line)
    if case .failure(let e) = Git.undoOperation(undo) { t.expect(e.message.contains(part), e.message, line: line) } else {
      t.fail("undone", line: line)
    }
    t.eq(picture(undo.checkout), before, line: line)
  }
  func undoes(_ undo: GitUndo?, line: UInt = #line) {
    guard let undo else { return t.fail("no undo", line: line) }
    t.eq(Git.undoBlocker(undo), nil, line: line)
    if case .failure(let e) = Git.undoOperation(undo) { t.fail(e.message, line: line) }
    t.eq(rev(undo.checkout, ["for-each-ref", "refs/walrus/undo"]), "", line: line)
  }

  // Switching, and going back. A tag with a branch's name never wins.
  try repo { dir in
    try git(dir, ["tag", "topic", "main"])
    try git(dir, ["tag", "main", "topic~1"])
    let main = rev(dir, ["rev-parse", "refs/heads/main"]), topic = rev(dir, ["rev-parse", "refs/heads/topic"])
    let done = try run(plan(.switchBranch(.init("topic")), dir, refs: ["refs/heads/topic"])).get()
    t.eq(done.message, "Switched to topic.")
    t.eq(done.commit, topic)
    t.eq(rev(dir, ["rev-parse", "HEAD"]), topic)
    t.eq(done.undo?.kind, .switchBack(branch: "main", commit: main))
    t.eq(rev(dir, ["rev-parse", Git.undoRef(dir)]), main)
    undoes(done.undo)
    t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
    t.eq(rev(dir, ["rev-parse", "HEAD"]), main)

    // A remote branch gets a local one that tracks it.
    try git(dir, ["remote", "add", "origin", dir])
    try git(dir, ["update-ref", "refs/remotes/origin/far", topic])
    _ = try run(plan(.switchBranch(.init("origin/far", remote: true)), dir, refs: ["refs/remotes/origin/far"])).get()
    t.eq(rev(dir, ["rev-parse", "--abbrev-ref", "@{u}"]), "origin/far")
    // A linked folder has the branch.
    let made = try run(plan(.newWorktree(branch: "topic", start: nil), dir, refs: ["refs/heads/topic"])).get()
    t.eq(rev(made.worktree?.path ?? "", ["rev-parse", "HEAD"]), topic)
    t.eq(made.worktree?.start, nil)
    t.expect(made.undo == nil)
    refuses(plan(.switchBranch(.init("topic")), dir, refs: ["refs/heads/topic"]), "is checked out at")
  }

  // A commit without a branch; commits made there are never left behind.
  try repo { dir in
    let main = rev(dir, ["rev-parse", "main"]), old = rev(dir, ["rev-parse", "main~1"])
    let looked = try run(plan(.checkoutCommit(old), dir)).get()
    t.eq(rev(dir, ["symbolic-ref", "-q", "HEAD"]), "")
    t.eq(looked.commit, old)
    write(dir, "loose.txt", "x")
    try commit(dir, "loose")
    undoRefuses(looked.undo!, "belong to no branch")
    refuses(plan(.switchBranch(.init("main")), dir, refs: ["refs/heads/main"]), "belong to no branch")
    refuses(plan(.newBranch(name: "elsewhere", start: main), dir), "belong to no branch")
    let loose = rev(dir, ["rev-parse", "HEAD"])
    let kept = try run(plan(.newBranch(name: "kept", start: loose), dir)).get()
    t.eq(kept.message, "Created kept at \(loose.prefix(7)).")
    t.eq(kept.undo?.kind, .switchBack(branch: nil, commit: loose))
    // An older undo works too, and leaves the newer one's commit kept.
    t.expect(Git.undoOperation(looked.undo!).isOK)
    t.eq(rev(dir, ["rev-parse", Git.undoRef(dir)]), loose)
    t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
    // Only a complete ID is a commit: not a short one, a name or a preview's placeholder.
    for id in [String(old.prefix(7)), "topic", "preview:1", "--orphan"] {
      refuses(plan(.checkoutCommit(id), dir), "Couldn't find the commit")
      refuses(plan(.newBranch(name: "n", start: id), dir), "Couldn't find the commit")
    }
    refuses(plan(.newBranch(name: "topic", start: old), dir), "changed")

    // Going back refuses where it would lose an edit or an ignored file.
    let started = try run(plan(.newBranch(name: "early", start: old), dir)).get()
    write(dir, "a.txt", "edited\n")
    t.eq(Git.undoBlocker(started.undo!), nil)  // the same on both sides, so it comes along
    write(dir, ".git/info/exclude", "m.txt\n")
    write(dir, "m.txt", "mine\n")
    undoRefuses(started.undo!, "m.txt")
    try FileManager.default.removeItem(atPath: dir + "/m.txt")
    undoes(started.undo)
    t.eq(rev(dir, ["diff", "--name-only"]), "a.txt")
    undoRefuses(started.undo!, "already checked out")
  }

  // New and removed folders.
  try repo { dir in
    let start = rev(dir, ["rev-parse", "main~1"])
    let made = try run(plan(.newWorktree(branch: "side", start: start), dir)).get()
    let path = made.worktree?.path ?? ""
    t.eq(made.worktree?.start, start)
    t.eq(rev(path, ["rev-parse", "HEAD"]), start)
    t.expect(FreshWorktrees.claim(made.worktree?.token, at: path))
    write(path, "wip.txt", "wip\n")
    refuses(plan(.removeWorktree(path: dir), dir), "main folder")
    let marker = rev(path, ["rev-parse", "--absolute-git-dir"]) + "/MERGE_HEAD"
    try start.write(toFile: marker, atomically: true, encoding: .utf8)
    refuses(plan(.removeWorktree(path: path), dir), "unfinished")
    try FileManager.default.removeItem(atPath: marker)
    // Another operation of ours is running there.
    let lock = open(rev(path, ["rev-parse", "--absolute-git-dir"]) + "/walrus-merge.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    flock(lock, LOCK_EX)
    if case .failure(.failed(let message)) = run(plan(.removeWorktree(path: path), dir)) {
      t.expect(message.contains("another Git operation"), message)
    } else { t.fail("removed a folder in use") }
    close(lock)
    let nested = path + "/nested"
    try git(path, ["init", "-q", nested])
    t.expect(!Git.planOperation(.removeWorktree(path: path), cwd: dir).canRun)
    if case .success = run(plan(.removeWorktree(path: path), dir)) { t.fail("removed a nested repository") }
    try FileManager.default.removeItem(atPath: nested)
    var steps = [Git.RemovalStep]()
    Git.removalCheckpoint = { steps.append($0) }
    defer { Git.removalCheckpoint = nil }
    let gone = try run(plan(.removeWorktree(path: path), dir)).get()
    t.eq(steps, Git.RemovalStep.allCases)
    t.expect(!FileManager.default.fileExists(atPath: path))
    t.expect(gone.message.contains("side is kept.") && gone.message.contains("walrus-wt-delete-1"), gone.message)
    t.eq(rev(dir, ["rev-parse", "side"]), start)
    t.eq(rev(dir, ["show", "walrus-wt-delete-1:wip.txt"]), "wip")
    t.expect(gone.undo == nil)
    if case .failure(.changed) = run(plan(.removeWorktree(path: path), dir)) {} else { t.fail("removed twice") }
  }

  // A merge commit, its undo, and what the undo refuses.
  try repo { dir in
    try git(dir, ["tag", "main", "topic"])
    try git(dir, ["tag", "topic", "main~1"])
    let main = rev(dir, ["rev-parse", "refs/heads/main"]), topic = rev(dir, ["rev-parse", "refs/heads/topic"])
    let done = try run(mergePlan("topic", into: "main", dir)).get()
    t.eq(done.message, "Merged topic into main. Not pushed.")
    t.eq(done.warning, nil)
    t.eq(rev(dir, ["rev-parse", "HEAD^1", "HEAD^2"]), main + "\n" + topic)
    t.eq(done.undo?.title, "Undo Merge")
    let undo = done.undo!
    write(dir, "a.txt", "edit\n")  // not touched by the merge: comes along
    write(dir, "two.txt", "edit\n")
    undoRefuses(undo, "two.txt")
    try git(dir, ["restore", "two.txt"])
    try git(dir, ["add", "a.txt"])
    undoRefuses(undo, "staged")
    try git(dir, ["restore", "--staged", "a.txt"])
    write(dir, ".git/MERGE_HEAD", topic)
    undoRefuses(undo, "unfinished")
    try FileManager.default.removeItem(atPath: dir + "/.git/MERGE_HEAD")
    try git(dir, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    undoRefuses(undo, "origin/main")
    try git(dir, ["update-ref", "-d", "refs/remotes/origin/main"])
    try git(dir, ["switch", "-q", "--detach"])
    undoRefuses(undo, "no longer checked out")
    try git(dir, ["switch", "-q", "main"])
    undoes(undo)
    t.eq(rev(dir, ["rev-parse", "refs/heads/main"]), main)
    t.eq(rev(dir, ["diff", "--name-only"]), "a.txt")
    t.expect(!FileManager.default.fileExists(atPath: dir + "/one.txt"))
    undoRefuses(undo, "moved since")
    undoRefuses(GitUndo(checkout: "/nonexistent-walrus", kind: undo.kind, title: ""), "no longer a folder")
  }

  // Another commit after the operation ends the undo. A remote source, and into a linked folder.
  try repo { dir in
    try git(dir, ["worktree", "add", "-q", dir + ".worktrees/topic", "topic"])
    let linked = dir + ".worktrees/topic"
    try git(dir, ["update-ref", "refs/remotes/origin/main", "main"])
    try git(dir, ["branch", "origin/main", "main~1"])  // a local branch that reads like the remote one
    write(linked, "one.txt", "dirty\n")
    let into = mergePlan("origin/main", into: "topic", linked, remote: true)
    refuses(into, "topic has uncommitted edits")
    try git(linked, ["restore", "one.txt"])
    let done = try run(into).get()
    t.eq(done.undo?.checkout, rev(linked, ["rev-parse", "--show-toplevel"]))
    t.eq(rev(linked, ["rev-parse", "HEAD^2"]), rev(dir, ["rev-parse", "main"]))
    t.eq(rev(linked, ["log", "-1", "--format=%s"]), "Merge remote-tracking branch 'origin/main' into topic")
    t.expect(FileManager.default.fileExists(atPath: linked + "/m.txt"))
    try git(linked, ["commit", "-q", "--allow-empty", "-m", "later"])
    undoRefuses(done.undo!, "moved since")
    refuses(into, nil)
    refuses(mergePlan("origin/main", into: "topic", linked, remote: true), "Already up to date")
    t.expect(Git.undoRef(linked) != Git.undoRef(dir))
  }

  // Fast-forward: the hooks run, settings that would make it something else don't, and
  // untracked or ignored files survive.
  try repo { dir in
    try git(dir, ["switch", "-qc", "behind", "topic~2"])
    for option in ["--squash", "--no-ff", "-s ours"] {
      try git(dir, ["config", "branch.behind.mergeOptions", option])
      hook(dir, "post-merge", "echo \"$1\" > .git/ran")
      let topic = rev(dir, ["rev-parse", "topic"])
      let done = try run(mergePlan("topic", into: "behind", dir, fast: true)).get()
      t.eq(rev(dir, ["rev-parse", "HEAD"]), topic)
      t.eq(done.warning, nil)
      t.eq(try String(contentsOfFile: dir + "/.git/ran", encoding: .utf8), "0\n")
      undoes(done.undo)
      t.eq(rev(dir, ["rev-parse", "HEAD"]), rev(dir, ["rev-parse", "topic~2"]))
      try FileManager.default.removeItem(atPath: dir + "/.git/ran")
    }
    write(dir, "one.txt", "untracked\n")
    refuses(mergePlan("topic", into: "behind", dir, fast: true), "one.txt")
    write(dir, ".git/info/exclude", "one.txt\n")
    refuses(mergePlan("topic", into: "behind", dir, fast: true), "one.txt")
    refuses(mergePlan("topic", into: "behind", dir), "one.txt")
    try FileManager.default.removeItem(atPath: dir + "/one.txt")
    try git(dir, ["switch", "-q", "main"])
    refuses(mergePlan("topic", into: "main", dir, fast: true), "commits of its own")
    // A hook that fails after the merge doesn't undo it; one before it changes nothing.
    hook(dir, "pre-merge-commit", "echo not today >&2; exit 1")
    refuses(mergePlan("topic", into: "main", dir), "not today")
  }

  // The repository moved on since the plan, or between planning again and running.
  try repo { dir in
    let merge = mergePlan("topic", into: "main", dir)
    var other = merge
    other.warnings = ["new"]
    if case .failure(.changed) = Git.runOperation(merge, repo: dir, root: "sibling", replan: { _ in other }) {} else {
      t.fail("ran a plan that no longer holds")
    }
    var blocked = merge
    blocked.blocker = .init("Not now.")
    refuses(blocked, "Not now.")
    blocked = merge
    blocked.conflicts = .init(paths: ["a.txt"])
    refuses(blocked, "a.txt")
    refuses(merge, nil) { _ = try? git(dir, ["commit", "-q", "--allow-empty", "-m", "agent"]) }
    refuses(mergePlan("topic", into: "main", dir), nil) { _ = try? git(dir, ["branch", "-f", "topic", "topic~1"]) }
    refuses(mergePlan("topic", into: "main", dir), nil) { _ = try? git(dir, ["switch", "-q", "topic"]) }
    try git(dir, ["switch", "-q", "main"])
    refuses(mergePlan("topic", into: "main", dir), "uncommitted edits") { write(dir, "a.txt", "agent\n") }
    try git(dir, ["restore", "a.txt"])
    refuses(mergePlan("topic", into: "main", dir), "unfinished") { _ = try? git(dir, ["bisect", "start"]) }
    try git(dir, ["bisect", "reset"])
    var bare = merge
    bare.tips = [:]
    refuses(bare, "Couldn't verify")
    // A conflict the plan didn't know about.
    try git(dir, ["switch", "-q", "topic"])
    write(dir, "a.txt", "topic\n")
    try commit(dir, "clash")
    try git(dir, ["switch", "-q", "main"])
    write(dir, "a.txt", "main\n")
    try commit(dir, "clash too")
    refuses(mergePlan("topic", into: "main", dir), "conflicts with 'main' in a.txt")
    try git(dir, ["switch", "-q", "topic"])
    refuses(rebasePlan("topic", dir), "conflict in a.txt")
  }

  // A rebase against settings that would change what it does.
  try repo { dir in
    try git(dir, ["switch", "-q", "topic"])
    try git(dir, ["branch", "stacked", "topic~1"])
    try git(dir, ["tag", "main", "topic"])
    for (key, value) in [
      ("rebase.updateRefs", "true"), ("rebase.autoStash", "true"), ("rebase.rebaseMerges", "true"), ("rebase.autoSquash", "true"),
      ("rebase.backend", "apply"), ("sequence.editor", "false"), ("core.editor", "false"),
    ] { try git(dir, ["config", key, value]) }
    let old = rev(dir, ["rev-parse", "HEAD"]), stacked = rev(dir, ["rev-parse", "stacked"]), main = rev(dir, ["rev-parse", "refs/heads/main"])
    let done = try run(rebasePlan("topic", dir)).get()
    t.eq(done.message, "Rebased topic onto main. Not pushed.")
    t.eq(done.warning, nil)
    t.eq(rev(dir, ["rev-parse", "HEAD~2"]), main)
    t.eq(rev(dir, ["log", "-2", "--format=%s"]), "two\none")
    t.eq(rev(dir, ["rev-parse", "stacked"]), stacked)
    t.eq(rev(dir, ["rev-parse", Git.undoRef(dir)]), old)
    t.eq(done.undo?.kind, .moveBranch("topic", old: old, new: rev(dir, ["rev-parse", "HEAD"])))
    refuses(rebasePlan("topic", dir), "Already up to date")
    undoes(done.undo)
    t.eq(rev(dir, ["rev-parse", "HEAD"]), old)
    t.expect(!FileManager.default.fileExists(atPath: dir + "/m.txt"))

    let again = try run(rebasePlan("topic", dir)).get()
    try git(dir, ["update-ref", "refs/remotes/origin/topic", "HEAD"])
    undoRefuses(again.undo!, "origin/topic")
    try git(dir, ["update-ref", "-d", "refs/remotes/origin/topic"])
    try git(dir, ["commit", "-q", "--allow-empty", "-m", "later"])
    undoRefuses(again.undo!, "moved since")
  }

  // An ignored file only a step in the middle would overwrite, and one the undo would.
  try repo { dir in
    try git(dir, ["switch", "-qc", "env", "topic"])
    write(dir, ".env", "committed\n")
    try git(dir, ["add", "-f", ".env"])
    try git(dir, ["commit", "-qm", "add env"])
    try git(dir, ["rm", "-q", ".env"])
    try git(dir, ["commit", "-qm", "drop env"])
    write(dir, ".env", "secret\n")
    refuses(rebasePlan("env", dir), ".env")
    t.eq(try String(contentsOfFile: dir + "/.env", encoding: .utf8), "secret\n")

    try git(dir, ["switch", "-q", "main"])
    try git(dir, ["switch", "-qc", "tracked"])
    try FileManager.default.removeItem(atPath: dir + "/.env")
    try git(dir, ["rm", "-q", "a.txt"])
    try git(dir, ["commit", "-qm", "drop a"])
    try git(dir, ["switch", "-qc", "keeper", "main"])
    write(dir, ".git/info/exclude", "a.txt\n")
    let done = try run(mergePlan("tracked", into: "keeper", dir, fast: true)).get()
    write(dir, "a.txt", "mine\n")
    undoRefuses(done.undo!, "a.txt")
  }

  // A rebase that stops leaves everything as it was.
  try repo { dir in
    try git(dir, ["switch", "-q", "topic"])
    write(dir, "notes.txt", "untracked\n")
    hook(dir, "pre-rebase", "echo please ask first >&2; exit 1")
    refuses(rebasePlan("topic", dir), "please ask first")
    try FileManager.default.removeItem(atPath: dir + "/.git/hooks/pre-rebase")

    // Signing works for the first commit only, so it stops halfway, with no conflict.
    write(dir, ".git/sign", """
      #!/bin/sh
      if [ -e "\(dir)/.git/signed" ]; then echo "no key" >&2; exit 1; fi
      touch "\(dir)/.git/signed"
      cat > /dev/null
      printf '\\n[GNUPG:] SIG_CREATED ' >&2
      printf -- '-----BEGIN PGP SIGNATURE-----\\n\\nx\\n-----END PGP SIGNATURE-----\\n'
      """)
    chmod(dir + "/.git/sign", 0o755)
    try git(dir, ["config", "gpg.program", dir + "/.git/sign"])
    // `git()` passes commit.gpgsign=false for its own commands only.
    try git(dir, ["config", "commit.gpgsign", "true"])
    refuses(rebasePlan("topic", dir), "was put back as it was")
    t.expect(FileManager.default.fileExists(atPath: dir + "/.git/signed"), "the first commit was copied")
    t.expect(!FileManager.default.fileExists(atPath: dir + "/.git/rebase-merge"))

    // When what an abort would destroy can't even be read, it stays as it is and says so.
    try git(dir, ["switch", "-q", "main"])
    try git(dir, ["worktree", "add", "-q", dir + ".worktrees/topic", "topic"])
    let linked = dir + ".worktrees/topic", old = rev(dir, ["rev-parse", "topic"])
    write(dir, ".git/sign", "#!/bin/sh\ntouch \"\(rev(linked, ["rev-parse", "--absolute-git-dir"]))/index.lock\"\nexit 1\n")
    chmod(dir + "/.git/sign", 0o755)
    if case .failure(.failed(let message)) = run(rebasePlan("topic", linked)) {
      t.expect(message.contains("couldn't be checked") && message.contains("left unfinished") && message.contains(String(old.prefix(7))), message)
    } else { t.fail("the rebase can't have worked") }
    t.eq(rev(dir, ["rev-parse", Git.undoRef(linked)]), old)
    try FileManager.default.removeItem(atPath: rev(linked, ["rev-parse", "--absolute-git-dir"]) + "/index.lock")
    refuses(rebasePlan("topic", linked), nil)  // detached halfway: not the reviewed branch
    try git(linked, ["rebase", "--abort"])
    t.eq(rev(linked, ["rev-parse", "topic"]), old)
    try git(dir, ["config", "commit.gpgsign", "false"])
    try git(dir, ["worktree", "remove", "--force", linked])
    try git(dir, ["switch", "-q", "topic"])

    // The folder is open twice, the branch has merges, or a rebase is already waiting.
    try git(dir, ["worktree", "add", "-qf", dir + ".worktrees/again", "topic"])
    refuses(rebasePlan("topic", dir), "also open in")
    try git(dir, ["worktree", "remove", "--force", dir + ".worktrees/again"])
    try git(dir, ["switch", "-qc", "merged"])
    try git(dir, ["merge", "-q", "--no-ff", "-m", "m", "main"])
    try git(dir, ["switch", "-q", "main"])
    try git(dir, ["commit", "-q", "--allow-empty", "-m", "newer"])
    try git(dir, ["switch", "-q", "merged"])
    refuses(rebasePlan("merged", dir), "merge commits")
  }
}
