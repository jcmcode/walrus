import Foundation
import WalrusCore

func handoffWorkspaceTests(_ t: T) throws {
  try sameFolderKeepsDirtyWork(t)
  try sharedWorktreeStaysOwned(t)
  try newWorktreeStartsAtSourceHead(t)
  try includeChangesCopiesWorktree(t)
  try untrackedDirectoryStaysBehind(t)
  try customRoot(t)
  try carryBelowSourceWithCheckoutHook(t)
  try carryRefusesMovingSource(t)
  try rollbackRefusesUserEdits(t)
  try detachedHead(t)
  try refusesWithoutACommit(t)
  try fileMustComeAlong(t)
  try checkoutOfAFile(t)
}

/// A new worktree that lacks the file a task is about isn't kept.
private func fileMustComeAlong(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, ".gitignore", "secret.txt\n", "init")
  write(repo, "new.txt", "new\n")
  write(repo, "secret.txt", "s\n")
  try git(repo, ["config", "status.showUntrackedFiles", "no"])
  let source = thread(Project(name: "Demo", path: repo), cwd: repo, branch: "main")
  func prepare(_ file: String, carry: Bool) throws -> HandoffWorkspace {
    try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling", includeChanges: carry, file: repo + "/" + file)
  }
  for (file, carry) in [("new.txt", false), ("secret.txt", true)] {
    do {
      _ = try prepare(file, carry: carry)
      t.fail("a worktree without \(file)")
    } catch let error as GitError { t.expect(error.message.contains(file), error.message) }
  }
  t.eq(Git.worktrees(repo).count, 1)
  let space = try prepare("new.txt", carry: true)
  t.eq(try text(space.cwd + "/new.txt"), "new\n")
  t.expect(Git.changedFiles(repo).contains { $0.path == "new.txt" })
}

private func checkoutOfAFile(_ t: T) throws {
  let repo = makeRepo(), other = makeRepo()
  defer {
    removeCheckout(repo)
    removeCheckout(other)
  }
  try commitFile(repo, "app/a.txt", "a\n", "init")
  let nested = repo + "/.trees/x", main = Git.canonicalPath(repo)
  try git(repo, ["worktree", "add", "-q", "-b", "x", nested])
  func root(_ path: String, _ project: String) -> String? { Git.checkoutRoot(of: path, in: project) }
  t.eq(root(repo + "/app/a.txt", repo), main)
  t.eq(root(nested + "/app/a.txt", repo), main + "/.trees/x")
  t.eq(root(nested + "/app/new/b.txt", repo + "/app"), main + "/.trees/x")
  t.eq(root(repo + "/app/a.txt", nested), main)
  t.eq(root(other + "/a.txt", repo), nil)
  t.eq(root(repo + "/app/a.txt", "/"), nil)
  // Another repository inside this one is only a folder of it.
  try git(repo, ["init", "-q", repo + "/vendor"])
  t.eq(root(repo + "/vendor/a.txt", repo), main)
}

// MARK: - Same folder

private func sameFolderKeepsDirtyWork(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "tracked.txt", "v1\n", "init")
  write(repo, "tracked.txt", "v3\n")
  try git(repo, ["add", "tracked.txt"])
  write(repo, "tracked.txt", "v4 dirty\n")
  write(repo, "notes.txt", "untracked\n")
  let before = try porcelain(repo)
  let head = try sha(repo)
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: repo, branch: "stale")

  let space = try HandoffWorkspace.prepare(source: source, newWorktree: false, root: "sibling")
  t.eq(space.cwd, repo)
  t.eq(space.branch, "main")
  t.eq(space.isWorktree, false)
  t.eq(space.worktreePath, nil)
  t.eq(try porcelain(repo), before)
  t.eq(try sha(repo), head)
  t.eq(try text(repo + "/tracked.txt"), "v4 dirty\n")
  t.eq(try text(repo + "/notes.txt"), "untracked\n")
  t.expect(!FileManager.default.fileExists(atPath: Git.mainWorktreePath(repo)! + ".worktrees"))

  try space.rollback()
  t.eq(try porcelain(repo), before)
  t.eq(try text(repo + "/notes.txt"), "untracked\n")

  // The main checkout is not a linked worktree, even if the thread says it is.
  let flagged = thread(project, cwd: repo, branch: "main", worktree: true)
  let claimed = try HandoffWorkspace.prepare(
    source: flagged, newWorktree: false, root: "sibling")
  t.eq(claimed.worktreePath, nil)
  t.eq(claimed.isWorktree, false)
}

/// A subdirectory cwd still names the linked root. A path that does not contain
/// the folder is not claimed.
private func sharedWorktreeStaysOwned(_ t: T) throws {
  let repo = makeRepo()
  let unrelated = repo + "-unrelated"
  defer {
    removeCheckout(repo)
    try? FileManager.default.removeItem(atPath: unrelated)
  }
  try commitFile(repo, "packages/app/lib.txt", "lib\n", "lib")
  let wt = try Git.addWorktree(repo: repo, branch: "feat/api", root: "sibling").get()
  write(wt + "/packages/app", "lib.txt", "dirty lib\n")
  write(wt + "/packages/app", "wip.txt", "wip\n")
  try FileManager.default.createDirectory(atPath: unrelated, withIntermediateDirectories: true)
  write(unrelated, "keep.txt", "keep\n")
  let before = try porcelain(wt)
  let project = Project(name: "Demo", path: repo)
  let source = thread(
    project, cwd: wt + "/packages/app", branch: "wrong", worktree: true, worktreePath: wt)

  let space = try HandoffWorkspace.prepare(source: source, newWorktree: false, root: "sibling")
  t.eq(space.cwd, source.cwd)
  t.eq(space.branch, "feat/api")
  t.eq(space.isWorktree, true)
  t.eq(Git.canonicalPath(space.worktreePath!), Git.canonicalPath(wt))
  t.eq(try porcelain(wt), before)
  t.eq(try text(wt + "/packages/app/lib.txt"), "dirty lib\n")

  let handoff = thread(
    project, cwd: space.cwd, branch: space.branch, worktree: space.isWorktree,
    worktreePath: space.worktreePath)
  t.expect(
    ThreadDeletion(deletingThread: source.id, from: [source, handoff], projects: [project]).worktrees()
      .isEmpty)
  t.expect(
    ThreadDeletion(deletingThread: handoff.id, from: [source, handoff], projects: [project]).worktrees()
      .isEmpty)
  let lastOwner = ThreadDeletion(deletingThread: handoff.id, from: [handoff], projects: [project])
  t.eq(
    lastOwner.worktrees().map { Git.canonicalPath($0.effectiveWorktreePath) },
    [Git.canonicalPath(wt)])

  let legacy = thread(project, cwd: wt + "/packages/app", branch: nil, worktree: true)
  let legacySpace = try HandoffWorkspace.prepare(
    source: legacy, newWorktree: false, root: "sibling")
  t.eq(legacySpace.cwd, legacy.cwd)
  t.eq(Git.canonicalPath(legacySpace.worktreePath!), Git.canonicalPath(wt))

  // An inheriting child carries its parent's managed checkout forward. The same path
  // opened by a user outside Walrus never acquires deletion rights.
  var inherited = thread(project, cwd: wt + "/packages/app", branch: "feat/api")
  inherited.parentThreadID = source.id
  let fromChild = try HandoffWorkspace.prepare(
    source: inherited, newWorktree: false, root: "sibling", managedCheckouts: [wt])
  t.eq(fromChild.isWorktree, true)
  t.eq(fromChild.worktreePath.map(Git.canonicalPath), Git.canonicalPath(wt))
  let external = try HandoffWorkspace.prepare(
    source: inherited, newWorktree: false, root: "sibling", managedCheckouts: [unrelated])
  t.eq(external.isWorktree, false)
  t.eq(external.worktreePath, nil)

  // A stale record does not give a receiving thread deletion rights in a different checkout.
  let misplaced = thread(
    project, cwd: wt + "/packages/app", branch: "feat/api", worktree: true, worktreePath: unrelated)
  let found = try HandoffWorkspace.prepare(
    source: misplaced, newWorktree: false, root: "sibling")
  t.eq(found.worktreePath, nil)
  t.eq(found.isWorktree, false)
  t.eq(try text(unrelated + "/keep.txt"), "keep\n")

  // cwd outside the recorded worktree, and not in a linked checkout: claim neither.
  let outside = thread(project, cwd: unrelated, branch: "feat/api", worktree: true, worktreePath: wt)
  let unowned = try HandoffWorkspace.prepare(
    source: outside, newWorktree: false, root: "sibling")
  t.eq(unowned.cwd, unrelated)
  t.eq(unowned.worktreePath, nil)
  t.eq(unowned.isWorktree, false)
  t.eq(try text(unrelated + "/keep.txt"), "keep\n")
  t.expect(FileManager.default.fileExists(atPath: wt))

  try space.rollback()
  t.expect(FileManager.default.fileExists(atPath: wt + "/packages/app/wip.txt"))
  t.eq(try porcelain(wt), before)

  // The folder can become a repository in its own right after the source thread was opened.
  // Its old enclosing worktree is a different checkout even though its path still contains cwd.
  t.expect(Shell.run(["git", "init", "-q"], cwd: source.cwd).ok)
  let nested = try HandoffWorkspace.prepare(source: source, newWorktree: false, root: "sibling")
  t.eq(nested.cwd, source.cwd)
  t.eq(nested.worktreePath, nil)
  t.eq(nested.isWorktree, false)
}

// MARK: - New worktree

private func newWorktreeStartsAtSourceHead(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "packages/app/lib.txt", "lib\n", "lib")
  try commitFile(repo, "root.txt", "main\n", "main")
  let mainHead = try sha(repo)
  let wt = try Git.addWorktree(repo: repo, branch: "feat/api", root: "sibling").get()
  try commitFile(wt, "feat.txt", "from source\n", "feat")
  let sourceHead = try sha(wt)
  t.expect(sourceHead != mainHead)
  write(wt, "feat.txt", "dirty source\n")
  write(wt, "wip.txt", "only in source\n")
  write(wt, ".gitignore", "ignored.log\n")
  write(wt, "ignored.log", "ignore\n")
  let sourceStatus = try porcelain(wt)
  let project = Project(name: "Demo", path: repo)
  let source = thread(
    project, cwd: wt + "/packages/app", branch: "feat/api", worktree: true, worktreePath: wt)

  let space = try HandoffWorkspace.prepare(
    source: source, newWorktree: true, root: "sibling")
  let again = try HandoffWorkspace.prepare(
    source: source, newWorktree: true, root: "sibling")
  expectHandoffBranch(t, space.branch)
  expectHandoffBranch(t, again.branch)
  t.expect(space.branch != again.branch)
  t.eq(space.isWorktree, true)
  t.eq(try sha(space.worktreePath!), sourceHead)
  t.eq(try sha(space.cwd), sourceHead)
  t.expect(Git.canonicalPath(space.cwd).hasSuffix("/packages/app"))
  t.expect(Git.canonicalPath(space.worktreePath!) != Git.canonicalPath(space.cwd))
  t.expect(space.worktreePath!.contains(".worktrees/\(space.branch!)"))
  t.expect(Git.canonicalPath(again.worktreePath!) != Git.canonicalPath(space.worktreePath!))
  t.expect(!Git.path(space.worktreePath!, isInside: wt), "new worktree is not nested in the source checkout")
  t.eq(try text(space.cwd + "/lib.txt"), "lib\n")
  t.eq(try text(space.worktreePath! + "/feat.txt"), "from source\n")
  t.expect(!FileManager.default.fileExists(atPath: space.worktreePath! + "/wip.txt"))
  t.expect(!FileManager.default.fileExists(atPath: space.worktreePath! + "/ignored.log"))
  t.eq(try porcelain(space.worktreePath!), "")
  t.eq(try porcelain(wt), sourceStatus)
  t.eq(try text(wt + "/feat.txt"), "dirty source\n")
  t.eq(try text(wt + "/wip.txt"), "only in source\n")
  t.eq(Git.currentBranch(wt), "feat/api")
  t.eq(Git.currentBranch(repo), "main")
  t.eq(try sha(repo), mainHead)
  t.expect(!FileManager.default.fileExists(atPath: repo + "/feat.txt"))

  let handoff = thread(
    project, cwd: space.cwd, branch: space.branch, worktree: true, worktreePath: space.worktreePath)
  let dropSource = ThreadDeletion(deletingThread: source.id, from: [source, handoff], projects: [project])
  t.expect(
    !dropSource.worktrees().contains {
      Git.canonicalPath($0.effectiveWorktreePath) == Git.canonicalPath(space.worktreePath!)
    },
    "the new worktree is not removed with the source")
  let dropHandoff = ThreadDeletion(deletingThread: handoff.id, from: [source, handoff], projects: [project])
  t.eq(
    dropHandoff.worktrees().map { Git.canonicalPath($0.effectiveWorktreePath) },
    [Git.canonicalPath(space.worktreePath!)])
}

/// Opting in copies tracked edits and untracked files, skips ignored files, and
/// leaves the source index and working tree as they were.
private func includeChangesCopiesWorktree(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "tracked.txt", "base\n", "init")
  try commitFile(repo, ".gitignore", "ignored.log\n", "ignore")
  try commitFile(repo, "local settings.txt", "base\n", "settings")
  try git(repo, ["update-index", "--assume-unchanged", "local settings.txt"])
  write(repo, "local settings.txt", "local override\n")
  write(repo, "tracked.txt", "edited\n")
  write(repo, "staged.txt", "staged\n")
  try git(repo, ["add", "staged.txt"])
  write(repo, "untracked.txt", "new\n")
  write(repo, "ignored.log", "secret\n")
  let status = try porcelain(repo)
  let index = try git(repo, ["write-tree"]).trimmingCharacters(in: .whitespacesAndNewlines)
  let head = try sha(repo)
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: repo, branch: "main")

  let space = try HandoffWorkspace.prepare(
    source: source, newWorktree: true, root: "sibling", includeChanges: true)
  t.eq(try text(space.worktreePath! + "/tracked.txt"), "edited\n")
  t.eq(try text(space.worktreePath! + "/staged.txt"), "staged\n")
  t.eq(try text(space.worktreePath! + "/local settings.txt"), "local override\n")
  t.eq(try git(repo, ["ls-files", "-v", "--", "local settings.txt"]), "h local settings.txt\n")
  t.eq(try text(space.worktreePath! + "/untracked.txt"), "new\n")
  t.expect(!FileManager.default.fileExists(atPath: space.worktreePath! + "/ignored.log"))
  t.eq(try porcelain(space.worktreePath!), "")
  t.eq(try porcelain(repo), status)
  t.eq(try git(repo, ["write-tree"]).trimmingCharacters(in: .whitespacesAndNewlines), index)
  t.eq(try sha(repo), head)
  t.eq(try text(repo + "/tracked.txt"), "edited\n")
  t.eq(try text(repo + "/staged.txt"), "staged\n")
  t.eq(try text(repo + "/untracked.txt"), "new\n")
  t.eq(try text(repo + "/ignored.log"), "secret\n")
}

private func untrackedDirectoryStaysBehind(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "root.txt", "v\n", "init")
  let scratch = repo + "/only-local"
  try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
  write(scratch, "note.txt", "local\n")
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: scratch, branch: "main")

  let space = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling")
  expectHandoffBranch(t, space.branch)
  t.eq(Git.canonicalPath(space.cwd), Git.canonicalPath(space.worktreePath!))
  t.expect(!FileManager.default.fileExists(atPath: space.worktreePath! + "/only-local"))
  t.eq(try text(scratch + "/note.txt"), "local\n")
  t.eq(Git.currentBranch(repo), "main")
}

private func customRoot(_ t: T) throws {
  let repo = makeRepo()
  let custom = repo + "-roots"
  defer {
    removeCheckout(repo)
    try? FileManager.default.removeItem(atPath: custom)
  }
  try commitFile(repo, "root.txt", "v\n", "init")
  write(repo, "extra.txt", "extra\n")
  let head = try sha(repo)
  let status = try porcelain(repo)
  guard let main = Git.mainWorktreePath(repo) else {
    t.fail("expected a main worktree")
    return
  }
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: repo, branch: "main")
  let space = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: custom)
  expectHandoffBranch(t, space.branch)
  let repoName = URL(fileURLWithPath: main).lastPathComponent
  t.expect(Git.canonicalPath(space.worktreePath!).hasSuffix("/\(repoName)/\(space.branch!)"))
  t.expect(!Git.path(space.worktreePath!, isInside: repo))
  t.eq(try sha(space.worktreePath!), head)
  t.eq(try porcelain(repo), status)
  t.eq(try text(repo + "/extra.txt"), "extra\n")
  t.expect(!FileManager.default.fileExists(atPath: space.worktreePath! + "/extra.txt"))
}

/// A custom worktree root can be an unignored directory inside the repository.
private func carryBelowSourceWithCheckoutHook(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  let root = repo + "/checkouts"
  try commitFile(repo, "model.txt", "base\n", "init")
  let source = thread(Project(name: "Demo", path: repo), cwd: repo, branch: "main")
  let hook = repo + "/.git/hooks/post-checkout"
  try git(repo, ["config", "core.hooksPath", repo + "/.git/hooks"])
  try "#!/bin/sh\ncat model.txt > observed.txt\nprintf 'hook edit\\n' >> model.txt\n"
    .write(toFile: hook, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)

  for change in ["first", "second"] {
    try (change + "\n").write(toFile: repo + "/model.txt", atomically: true, encoding: .utf8)
    let space = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: root, includeChanges: true)
    t.eq(try text(space.cwd + "/observed.txt"), change + "\n")
    t.eq(try text(space.cwd + "/model.txt"), change + "\nhook edit\n")
    t.eq(try git(space.cwd, ["ls-tree", "-r", "HEAD", "--", "checkouts"]), "")
    t.eq(try text(repo + "/model.txt"), change + "\n")
  }
}

/// A Git clean filter gives the source agent's concurrent ref change deterministic timing.
private func carryRefusesMovingSource(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "model.txt", "first\n", "first")
  try git(repo, ["branch", "other-head"])
  try commitFile(repo, "model.txt", "second\n", "second")
  try git(repo, ["config", "filter.move-source.clean", "git update-ref refs/heads/main refs/heads/other-head && cat"])
  write(repo + "/.git/info", "attributes", "model.txt filter=move-source\n")
  write(repo, "model.txt", "working edit\n")
  let source = thread(Project(name: "Demo", path: repo), cwd: repo, branch: "main")
  do {
    _ = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling", includeChanges: true)
    t.fail("expected the handoff to notice the source HEAD moved")
  } catch let error as GitError {
    t.expect(error.message.contains("source HEAD changed"), error.message)
  }
  t.eq(Git.worktrees(repo).count, 1)
  t.eq(try git(repo, ["branch", "--list", "handoff-*"]), "")
  t.eq(try text(repo + "/model.txt"), "working edit\n")
}

private func rollbackRefusesUserEdits(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "root.txt", "v\n", "init")
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: repo, branch: "main")
  let space = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling")
  write(space.worktreePath!, "user.txt", "do not delete\n")
  do {
    try space.rollback()
    t.fail("rollback removed a checkout that gained a file")
  } catch {
    t.expect(error is GitError)
  }
  t.eq(try text(space.worktreePath! + "/user.txt"), "do not delete\n")
  t.eq(try sha(repo, "refs/heads/\(space.branch!)"), try sha(repo))
  t.eq(try text(repo + "/root.txt"), "v\n")
  t.expect(!FileManager.default.fileExists(atPath: repo + "/user.txt"))
}

private func detachedHead(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  try commitFile(repo, "root.txt", "v\n", "init")
  let head = try sha(repo)
  try git(repo, ["checkout", "--detach", "-q"])
  let project = Project(name: "Demo", path: repo)
  let source = thread(project, cwd: repo, branch: "main")
  let space = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling")
  expectHandoffBranch(t, space.branch)
  t.eq(try sha(space.worktreePath!), head)
  t.eq(Git.currentBranch(repo), nil)
  t.eq(try sha(repo), head)
}

private func refusesWithoutACommit(_ t: T) throws {
  let repo = makeRepo()
  let elsewhere = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-handoff-\(UUID().uuidString)").path
  defer {
    removeCheckout(repo)
    try? FileManager.default.removeItem(atPath: elsewhere)
  }
  try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
  write(elsewhere, "note.txt", "plain\n")
  let loose = Project(name: "Loose", path: elsewhere)
  let looseSource = thread(loose, cwd: elsewhere, branch: nil)
  let shared = try HandoffWorkspace.prepare(
    source: looseSource, newWorktree: false, root: "sibling")
  t.eq(shared.cwd, elsewhere)
  t.eq(shared.branch, nil)
  t.eq(shared.isWorktree, false)
  do {
    _ = try HandoffWorkspace.prepare(source: looseSource, newWorktree: true, root: "sibling")
    t.fail("a non-repo should not grow a worktree")
  } catch {
    t.expect(error is GitError)
  }
  t.eq(try text(elsewhere + "/note.txt"), "plain\n")
  t.eq(try FileManager.default.contentsOfDirectory(atPath: elsewhere).sorted(), ["note.txt"])

  let missing = thread(loose, cwd: elsewhere + "/gone", branch: nil)
  do {
    _ = try HandoffWorkspace.prepare(source: missing, newWorktree: false, root: "sibling")
    t.fail("a missing source folder should fail in shared mode")
  } catch {
    t.expect(error is GitError)
  }
  t.eq(try FileManager.default.contentsOfDirectory(atPath: elsewhere).sorted(), ["note.txt"])

  let project = Project(name: "Empty", path: repo)
  let source = thread(project, cwd: repo, branch: "main")
  do {
    _ = try HandoffWorkspace.prepare(source: source, newWorktree: true, root: "sibling")
    t.fail("a repo with no commits should not grow a worktree")
  } catch {
    t.expect(error is GitError)
  }
  let main = Git.mainWorktreePath(repo) ?? repo
  t.expect(!FileManager.default.fileExists(atPath: main + ".worktrees"))
  t.eq(try FileManager.default.contentsOfDirectory(atPath: repo).sorted(), [".git"])
}

private func expectHandoffBranch(_ t: T, _ branch: String?) {
  let name = branch ?? ""
  let suffix = name.dropFirst("handoff-".count)
  t.expect(name.hasPrefix("handoff-"), name)
  t.eq(suffix.count, 12)
  t.expect(suffix.allSatisfy(\.isHexDigit), name)
}

// MARK: - Fixtures

private func thread(
  _ project: Project, cwd: String, branch: String?, worktree: Bool = false, worktreePath: String? = nil
) -> ThreadInfo {
  ThreadInfo(
    projectID: project.id, agent: "claude", title: "Source", cwd: cwd, branch: branch,
    isWorktree: worktree, worktreePath: worktreePath)
}

private func commitFile(_ repo: String, _ path: String, _ contents: String, _ message: String) throws {
  let file = repo + "/" + path
  try FileManager.default.createDirectory(
    atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  write((file as NSString).deletingLastPathComponent, (file as NSString).lastPathComponent, contents)
  try git(repo, ["add", "--", path])
  try git(repo, ["commit", "-q", "-m", message])
}

private func text(_ path: String) throws -> String {
  try String(contentsOfFile: path, encoding: .utf8)
}

private func sha(_ cwd: String, _ ref: String = "HEAD") throws -> String {
  try git(cwd, ["rev-parse", "--verify", ref]).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func porcelain(_ cwd: String) throws -> String {
  try git(cwd, ["status", "--porcelain=v1", "-uall"])
}
