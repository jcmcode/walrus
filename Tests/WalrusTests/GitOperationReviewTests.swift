import Foundation
import WalrusCore

// Cases a review of the Git operations reproduced, planned and run for real.

private func save(_ dir: String, _ files: [String: String], _ message: String) throws {
  for (name, text) in files { write(dir, name, text) }
  try git(dir, ["add", "-A"])
  try git(dir, ["commit", "-q", "--allow-empty", "-m", message])
}

private func script(_ dir: String, _ path: String, _ body: String) {
  write(dir, path, "#!/bin/sh\n" + body + "\n")
  chmod(dir + "/" + path, 0o755)
}

private func text(_ dir: String, _ name: String) -> String? { try? String(contentsOfFile: dir + "/" + name, encoding: .utf8) }

private func names(_ dir: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() }

private func attempt(_ operation: GitOperation, _ dir: String) -> Result<GitOperationResult, GitOperationFailure> {
  Git.runOperation(Git.planOperation(operation, cwd: dir, repo: dir), repo: dir, root: "sibling")
}

func gitOperationReviewTests(_ t: T) throws {
  // A project opened in a subfolder isn't left without it by a switch.
  do {
    let dir = makeRepo()
    defer { removeCheckout(dir) }
    try save(dir, ["base": "0\n"], "base")
    try git(dir, ["branch", "without"])
    try FileManager.default.createDirectory(atPath: dir + "/pkg", withIntermediateDirectories: true)
    try save(dir, ["pkg/a": "0\n"], "package")
    t.expect(rev(dir, ["ls-files"]).contains("pkg/a"))
    let plan = Git.planOperation(.switchBranch(.init("without")), cwd: dir)
    if case .success = Git.runOperation(plan, repo: dir + "/pkg", root: "sibling") { t.fail("removed the project's folder") }
    t.eq(rev(dir, ["branch", "--show-current"]), "main")
    if case .failure(let e) = Git.runOperation(plan, repo: dir, root: "sibling") { t.fail("\(e)") }
    // Nor by looking at a commit from before it, or branching off there; nor another project's.
    try git(dir, ["switch", "-q", "main"])
    let before = rev(dir, ["rev-parse", "without"])
    for operation in [GitOperation.checkoutCommit(before), .newBranch(name: "early", start: before)] {
      let plan = Git.planOperation(operation, cwd: dir)
      if case .success = Git.runOperation(plan, repo: dir + "/pkg", root: "sibling") { t.fail("\(operation) removed the project's folder") }
      if case .success = Git.runOperation(plan, repo: dir, root: "sibling", projects: [dir + "/pkg"]) {
        t.fail("\(operation) removed another project's folder")
      }
      t.expect(FileManager.default.fileExists(atPath: dir + "/pkg/a"))
      t.eq(rev(dir, ["branch", "--show-current"]), "main")
    }
  }

  func repo(_ body: (String) throws -> Void) throws {
    let dir = makeRepo()
    defer { removeCheckout(dir) }
    try save(dir, ["a.txt": "a\n", "b.txt": "b\n"], "base")
    try body(dir)
  }
  /// `topic` with two commits, checked out, and one newer commit on `main`.
  func fork(_ dir: String, main: [String: String] = ["m.txt": "m\n"]) throws {
    try git(dir, ["switch", "-qc", "topic"])
    try save(dir, ["one.txt": "1\n"], "one")
    try save(dir, ["two.txt": "2\n"], "two")
    try git(dir, ["switch", "-q", "main"])
    try save(dir, main, "main1")
    try git(dir, ["switch", "-q", "topic"])
  }
  func message(_ result: Result<GitOperationResult, GitOperationFailure>, line: UInt = #line) -> String {
    switch result {
    case .success(let done): t.fail("ran: \(done.message)", line: line)
    case .failure(.changed): t.fail("changed", line: line)
    case .failure(.failed(let message)): return message
    }
    return ""
  }
  func done(_ result: Result<GitOperationResult, GitOperationFailure>, line: UInt = #line) -> GitOperationResult? {
    if case .success(let done) = result {
      t.eq(done.warning, nil, line: line)
      return done
    }
    t.fail("\(result)", line: line)
    return nil
  }
  func undone(_ result: GitOperationResult?, line: UInt = #line) {
    guard let undo = result?.undo else { return t.fail("no undo", line: line) }
    if case .failure(let error) = Git.undoOperation(undo) { t.fail(error.message, line: line) }
  }
  let rebase = GitOperation.rebase("topic", onto: .init("main"))
  func merge(_ source: String, into target: String = "main", fast: Bool = false) -> GitOperation {
    .merge(.init(source), into: target, fastForward: fast)
  }

  // An edit made while a rebase runs outlives its failure, also a staged or a hidden one.
  for (edit, blames) in [
    ("echo agent > a.txt", "a.txt was edited"),
    ("echo agent > a.txt; unset GIT_INDEX_FILE; rm -f .git/index.lock; git add a.txt", "something was staged"),
    ("rm -f .git/index.lock; git update-index --assume-unchanged a.txt; echo agent > a.txt", "a.txt was edited"),
  ] {
    try repo { dir in
      try fork(dir)
      let old = rev(dir, ["rev-parse", "topic"])
      script(dir, ".git/sign", edit + "\nexit 1")
      try git(dir, ["config", "gpg.program", dir + "/.git/sign"])
      try git(dir, ["config", "commit.gpgsign", "true"])
      let said = message(attempt(rebase, dir))
      t.expect(said.contains(blames) && said.contains("left unfinished"), said)
      t.eq(text(dir, "a.txt"), "agent\n")
      t.eq(rev(dir, ["rev-parse", "topic"]), old)
      t.eq(Git.unfinishedOperation(dir)?.name, "rebase")
    }
  }
  // A conflict nobody foresaw (a merge driver that fails only this time) is backed out, unless
  // something else was staged while it stood.
  for staged in [false, true] {
    try repo { dir in
      write(dir, ".gitattributes", "b.txt merge=flaky\n")
      write(dir, "b.txt", "base\n")
      write(dir, "a.txt", "a\n")
      try git(dir, ["add", "."])
      try git(dir, ["commit", "-qm", "base"])
      try git(dir, ["switch", "-qc", "topic"])
      write(dir, "b.txt", "topic\n")
      try git(dir, ["commit", "-qam", "topic"])
      try git(dir, ["switch", "-q", "main"])
      write(dir, "b.txt", "main\n")
      try git(dir, ["commit", "-qam", "main"])
      try git(dir, ["switch", "-q", "topic"])
      let old = rev(dir, ["rev-parse", "topic"])
      // Holds Git's output open, so Walrus looks only after the edit is staged.
      let edit = """
        if [ ! -e .git/once ]; then touch .git/once
        (unset GIT_INDEX_FILE GIT_DIR; while [ ! -e .git/REBASE_HEAD ] || [ -e .git/index.lock ]; do sleep 0.05; done
        sleep 0.2; echo agent > a.txt; git add a.txt) & fi
        """
      script(dir, ".git/driver", "[ -d .git/rebase-merge ] || exit 0\n" + (staged ? edit + "\n" : "") + "exit 1")
      try git(dir, ["config", "merge.flaky.driver", dir + "/.git/driver"])
      let said = message(attempt(rebase, dir))
      if staged {
        t.expect(said.contains("a.txt was staged") && said.contains("left unfinished"), said)
        t.eq(text(dir, "a.txt"), "agent\n")
      } else {
        t.expect(said.contains("put back"), said)
        t.eq(Git.unfinishedOperation(dir), nil)
        t.eq(rev(dir, ["status", "--porcelain"]), "")
      }
      t.eq(rev(dir, ["rev-parse", "topic"]), old)
    }
  }
  // Edits hidden from `git status` stop it, and a merge, before anything runs.
  for mark in ["--assume-unchanged", "--skip-worktree"] {
    try repo { dir in
      try fork(dir)
      try git(dir, ["update-index", mark, "a.txt"])
      t.eq(Git.planOperation(rebase, cwd: dir).blocker, nil)
      write(dir, "a.txt", "mine\n")
      for operation in [rebase, merge("main", into: "topic")] {
        let plan = Git.planOperation(operation, cwd: dir)
        t.expect(plan.blocker?.message.contains("ignore changes to a.txt") == true, plan.blocker?.message ?? "none")
        t.expect(message(Git.runOperation(plan, repo: dir, root: "sibling") {
          var same = $0
          same.blocker = plan.blocker
          return same
        }).contains("a.txt"))
      }
      guard case .failure(let refused) = Git.mergeIntoBase(mainRepo: dir, branch: "main", base: "topic") else { return t.fail("merged") }
      t.expect(refused.nothingChanged && refused.message.contains("a.txt"), refused.message)
      t.eq(text(dir, "a.txt"), "mine\n")
      t.eq(rev(dir, ["status", "--porcelain"]), "")
      try FileManager.default.removeItem(atPath: dir + "/a.txt")
      if mark == "--skip-worktree" { t.eq(Git.planOperation(rebase, cwd: dir).blocker, nil) }  // as in a sparse checkout
    }
  }

  // An ignored file under another spelling is the same file on this disk.
  try repo { dir in
    guard FileManager.default.fileExists(atPath: dir + "/A.TXT") else { return }  // a disk that minds case
    try fork(dir, main: ["secrets.json": "{}\n"])
    write(dir, ".git/info/exclude", "Secrets.json\nÄrger.txt\n")
    write(dir, "Secrets.json", "mine\n")
    for operation in [rebase, merge("main", into: "topic")] {
      let plan = Git.planOperation(operation, cwd: dir)
      t.expect(plan.blocker?.message.contains("Secrets.json") == true, plan.blocker?.message ?? "none")
    }
    try FileManager.default.removeItem(atPath: dir + "/Secrets.json")
    try git(dir, ["switch", "-qc", "drops", "main"])
    try git(dir, ["rm", "-q", "secrets.json"])
    try git(dir, ["commit", "-qm", "drop"])
    try git(dir, ["switch", "-q", "main"])
    let result = done(attempt(merge("drops", fast: true), dir))
    write(dir, "Secrets.json", "mine\n")
    t.expect(result?.undo.flatMap(Git.undoBlocker)?.contains("Secrets.json") == true)
    t.eq(text(dir, "Secrets.json"), "mine\n")
    // Git folds ASCII only; the disk folds more.
    try git(dir, ["switch", "-qc", "umlaut"])
    try save(dir, ["ärger.txt": "x\n"], "umlaut")
    try git(dir, ["switch", "-q", "main"])
    write(dir, "Ärger.txt", "mine\n")
    t.expect(Git.planOperation(merge("umlaut"), cwd: dir).blocker != nil)
    t.eq(text(dir, "Ärger.txt"), "mine\n")
  }

  // Submodules: their pointer moves, their files are left to the user.
  try repo { dir in
    let library = makeRepo()
    defer { removeCheckout(library) }
    try save(library, ["lib.txt": "1\n"], "lib1")
    try git(dir, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", library, "sub"])
    try save(dir, [:], "add sub")
    let sub = dir + "/sub", first = rev(sub, ["rev-parse", "HEAD"])
    try git(sub, ["config", "user.name", "T"])
    try git(sub, ["config", "user.email", "t@example.com"])
    try git(sub, ["config", "commit.gpgsign", "false"])
    try git(dir, ["switch", "-qc", "bump"])
    try save(sub, ["lib.txt": "2\n"], "lib2")
    try save(dir, [:], "bump sub")
    try git(dir, ["switch", "-q", "main"])
    try git(sub, ["checkout", "-q", first])
    let start = rev(dir, ["rev-parse", "HEAD"])
    for operation in [merge("bump"), merge("bump", fast: true)] {
      let result = done(attempt(operation, dir))
      t.eq(rev(dir, ["ls-files", "-s", "sub"]).contains(first), false)
      t.eq(rev(sub, ["rev-parse", "HEAD"]), first)
      undone(result)
      t.eq(rev(dir, ["rev-parse", "HEAD"]), start)
      t.eq(rev(dir, ["status", "--porcelain"]), "")
    }
    try save(dir, ["m.txt": "m\n"], "main1")
    try git(dir, ["branch", "topic", "main"])
    try git(dir, ["switch", "-q", "topic"])
    try save(dir, ["t.txt": "t\n"], "t")
    try git(dir, ["switch", "-q", "bump"])
    try git(sub, ["checkout", "-q", "-"])
    try git(dir, ["submodule", "-q", "update"])
    try git(dir, ["switch", "-q", "topic"])
    try git(sub, ["checkout", "-q", first])
    undone(done(attempt(.rebase("topic", onto: .init("bump")), dir)))
    undone(done(attempt(.switchBranch(.init("bump")), dir)))
    // Checked out somewhere else entirely, it is the user's.
    let moved = done(attempt(.switchBranch(.init("bump")), dir))
    try save(sub, ["lib.txt": "3\n"], "mine")
    t.expect(moved?.undo.flatMap(Git.undoBlocker)?.contains("sub") == true)

    // The submodule's own folder works like any repository.
    try git(sub, ["switch", "-qc", "work"])
    try git(sub, ["branch", "side", "HEAD~1"])
    t.expect(done(attempt(.switchBranch(.init("side")), sub)) != nil)
    t.eq(rev(sub, ["branch", "--show-current"]), "side")
  }

  // A hook that edits a tracked file stops the merge before anything is written.
  try repo { dir in
    try fork(dir)
    try git(dir, ["switch", "-q", "main"])
    let before = rev(dir, ["rev-parse", "HEAD"])
    script(dir, ".git/hooks/pre-merge-commit", "echo hook > a.txt")
    t.expect(message(attempt(merge("topic"), dir)).contains("while the pre-merge-commit hook ran"))
    t.eq(rev(dir, ["status", "--porcelain"]), "M a.txt")
    t.eq(rev(dir, ["rev-parse", "HEAD"]), before)
    t.eq(text(dir, "a.txt"), "hook\n")
    t.expect(!names(dir).contains("one.txt"))
  }

  // A rename that only changes case, there and back, also when the checkout fails halfway.
  try repo { dir in
    try git(dir, ["switch", "-qc", "topic"])
    try git(dir, ["mv", "a.txt", "A.txt"])
    try save(dir, ["z.txt": "z\n"], "respell")
    try git(dir, ["switch", "-q", "main"])
    try save(dir, ["m.txt": "m\n"], "main1")
    let result = done(attempt(merge("topic"), dir))
    t.expect(names(dir).contains("A.txt") && !names(dir).contains("a.txt"), "\(names(dir))")
    t.eq(rev(dir, ["status", "--porcelain"]), "")
    undone(result)
    t.eq(rev(dir, ["status", "--porcelain"]), "")
    t.eq(rev(dir, ["ls-files"]), "a.txt\nb.txt\nm.txt")

    try git(dir, ["config", "filter.broken.smudge", "false"])
    try git(dir, ["config", "filter.broken.required", "true"])
    write(dir, ".git/info/attributes", "z.txt filter=broken\n")
    t.expect(message(attempt(merge("topic"), dir)).contains("put back"))
    t.eq(rev(dir, ["status", "--porcelain"]), "")
    t.expect(names(dir).contains("a.txt") && !names(dir).contains("A.txt"), "\(names(dir))")
    t.eq(text(dir, "a.txt"), "a\n")

    // The same filter fails a new worktree: a branch made for it goes, an older one stays.
    try git(dir, ["tag", "respelled", "topic"])
    _ = message(attempt(.newWorktree(branch: "fresh", start: rev(dir, ["rev-parse", "topic"])), dir))
    _ = message(attempt(.newWorktree(branch: "topic", start: nil), dir))
    t.eq(rev(dir, ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads"]), "main\ntopic")
  }

  // The attributes of the folder it runs in decide, not those of the one being looked at.
  try repo { dir in
    try save(dir, ["list.txt": "base\n"], "list")
    try git(dir, ["switch", "-qc", "topic"])
    try save(dir, ["list.txt": "base\ntopic\n"], "topic")
    try git(dir, ["switch", "-qc", "viewed", "main"])
    try git(dir, ["switch", "-q", "main"])
    try save(dir, ["list.txt": "base\nmain\n", ".gitattributes": "list.txt merge=union\n"], "main")
    let viewed = dir + ".worktrees/viewed"
    try git(dir, ["worktree", "add", "-q", viewed, "viewed"])
    let plan = Git.planOperation(merge("topic"), cwd: viewed, repo: dir)
    t.eq(plan.conflicts, nil)
    t.expect(done(Git.runOperation(plan, repo: dir, root: "sibling")) != nil)
  }

  // A bare repository has no main folder, so every folder can go.
  try repo { dir in
    let bare = dir + ".worktrees/bare.git", first = dir + ".worktrees/first"
    try git(dir, ["clone", "-q", "--bare", dir, bare])
    try git(bare, ["worktree", "add", "-q", first, "main"])
    t.expect(done(attempt(.removeWorktree(path: first), first)) != nil)
    t.expect(!FileManager.default.fileExists(atPath: first))
  }
  // A checkout whose git dir is somewhere else.
  try repo { dir in
    let apart = dir + ".worktrees/apart"
    try git(dir, ["clone", "-q", "--separate-git-dir", dir + ".worktrees/store", dir, apart])
    try git(apart, ["branch", "side"])
    t.eq(try Git.checkouts(apart).current.path, rev(apart, ["rev-parse", "--show-toplevel"]))
    undone(done(attempt(.switchBranch(.init("side")), apart)))
    t.expect(Git.planOperation(.removeWorktree(path: apart), cwd: apart).blocker?.message.contains("main folder") == true)
  }

  // What the sheet shows is what happens: empty commits are copied, and the folder is the project's.
  try repo { dir in
    try git(dir, ["switch", "-qc", "topic"])
    try save(dir, [:], "empty here")
    try save(dir, ["one.txt": "1\n"], "one")
    try git(dir, ["switch", "-q", "main"])
    try save(dir, [:], "empty there")
    try git(dir, ["switch", "-q", "topic"])
    let plan = Git.planOperation(rebase, cwd: dir)
    t.eq(plan.after?.nodes.filter { plan.marks[$0.commit.hash] == .copy }.count, 2)
    t.eq(plan.marks.values.filter { $0 == .skipped }.count, 0)
    _ = done(Git.runOperation(plan, repo: dir, root: "sibling"))
    t.eq(rev(dir, ["log", "-3", "--format=%s"]), "one\nempty here\nempty there")

    let project = dir + "/packages"
    try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    let id = rev(dir, ["rev-parse", "main"])
    try git(dir, ["branch", String(id.prefix(7)), "topic"])  // a branch named like the short ID
    let new = Git.planOperation(.newWorktree(branch: "n", start: id), cwd: dir, repo: project)
    t.eq(new.command, "git worktree add -b n \(project).worktrees/n \(id)")
    let look = Git.planOperation(.checkoutCommit(id), cwd: dir)
    t.expect(Shell.run(["sh", "-c", look.command], cwd: dir).ok)
    t.eq(rev(dir, ["rev-parse", "HEAD"]), id)
  }

  // A post-merge hook that commits: the merge is there, so it isn't called a failure.
  try repo { dir in
    try git(dir, ["branch", "behind"])
    try save(dir, ["m.txt": "m\n"], "main1")
    try git(dir, ["switch", "-q", "behind"])
    script(dir, ".git/hooks/post-merge", "git commit -q --allow-empty -m hook")
    for fast in [true, false] {
      try git(dir, ["reset", "-q", "--hard", "main~1"])
      guard case .success(let landed) = attempt(merge("main", into: "behind", fast: fast), dir) else {
        t.fail("reported as failed")
        continue
      }
      t.expect(landed.warning != nil && landed.undo == nil, landed.warning ?? "no warning")
    }
  }
}

/// Random histories, with empty commits, changes both sides made and changes taken back:
/// the picture of a rebase and the rebase must agree. `WALRUS_GIT_FUZZ=<rounds>` runs more.
func gitOperationFuzzTests(_ t: T) throws {
  let rounds = ProcessInfo.processInfo.environment["WALRUS_GIT_FUZZ"].flatMap(Int.init) ?? 3
  var ran = 0, conflicted = 0
  for seed in 0..<rounds {
    var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1
    func pick(_ n: Int) -> Int {
      state ^= state << 13
      state ^= state >> 7
      state ^= state << 17
      return Int(state % UInt64(n))
    }
    let dir = makeRepo()
    defer { removeCheckout(dir) }
    try save(dir, ["f0": "0\n", "f1": "0\n", "f2": "0\n"], "base")
    try git(dir, ["branch", "topic"])
    for (branch, count) in [("main", 1 + pick(4)), ("topic", 1 + pick(5))] {
      try git(dir, ["switch", "-q", branch])
      for i in 0..<count {
        // Few names and values, so both sides often make the same change, or undo one.
        try save(dir, pick(4) == 0 ? [:] : ["f\(pick(5))": "\(pick(2))\n"], "\(branch) \(i)")
      }
    }
    let plan = Git.planOperation(.rebase("topic", onto: .init("main")), cwd: dir)
    guard plan.blocker == nil else { t.fail("seed \(seed): \(plan.blocker!.message)"); continue }
    if plan.conflicts != nil {
      conflicted += 1
      // Git must agree that it conflicts.
      t.expect(!Shell.run(["git", "-C", dir, "rebase", "--merge", "main"]).ok, "seed \(seed): no conflict")
      continue
    }
    ran += 1
    var expected: [String] = [], commit = plan.after?.nodes.first { $0.commit.refs.contains { $0.name == "topic" } }?.commit
    while let c = commit, c.hash.hasPrefix("preview:") {
      expected.append(c.subject)
      commit = plan.after?.nodes.first { $0.commit.hash == c.parents.first }?.commit
    }
    switch Git.runOperation(plan, repo: dir, root: "sibling") {
    case .failure(let failure): t.fail("seed \(seed): \(failure)")
    case .success(let result):
      t.expect(result.warning == nil, "seed \(seed): \(result.warning ?? "")")
      // A long line is cut short in the picture, and the headline has the whole count.
      let real = rev(dir, ["log", "--format=%s", "main..topic"]).split(separator: "\n").map(String.init)
      t.eq(Array(real.prefix(expected.count)), expected)
      t.expect(
        real.isEmpty ? expected.isEmpty : plan.headline.contains("'s \(real.count) commit"), "seed \(seed): \(real.count), \(plan.headline)")
    }
  }
  if rounds > 3 { print("  fuzz: \(ran) rebased, \(conflicted) conflicted") }
}
