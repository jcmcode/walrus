import Foundation
import WalrusCore

private func plan(_ operation: GitOperation, checkout: String = "/w", branch: String? = nil) -> GitOperationPlan {
  var plan = GitOperationPlan(
    operation: operation, checkout: checkout, branch: branch, title: "", headline: "", actionTitle: "", command: "")
  plan.mainBranch = "main"
  plan.tips = [
    "refs/heads/main": "m1", "refs/remotes/origin/main": "m2", "refs/heads/fix-login": "f1", "refs/heads/other": "o1",
    "refs/remotes/me/feature/main": "x1",
  ]
  return plan
}

/// Where the Branch view of a chat starts after a merge or rebase, and after its undo.
func gitReviewStartTests(_ t: T) throws {
  let main = GitBranchName("main")
  func start(_ operation: GitOperation) -> String? { ReviewStartEdit.start(after: plan(operation)) }
  t.eq(start(.rebase("fix-login", onto: main)), "m1")
  t.eq(start(.rebase("fix-login", onto: GitBranchName("other"))), "o1")  // onto any branch
  t.eq(start(.merge(main, into: "fix-login", fastForward: true)), "m1")
  t.eq(start(.merge(GitBranchName("origin/main", remote: true), into: "fix-login", fastForward: false)), "m2")
  t.eq(start(.merge(GitBranchName("me/feature/main", remote: true), into: "fix-login", fastForward: false)), nil)
  t.eq(start(.merge(GitBranchName("other"), into: "fix-login", fastForward: false)), nil)  // merged work is reviewed
  t.eq(start(.merge(GitBranchName("fix-login"), into: "main", fastForward: false)), nil)
  t.eq(start(.switchBranch(main)), nil)
  t.eq(start(.rebase("fix-login", onto: GitBranchName("unknown"))), nil)  // no tip, no guess

  let project = UUID()
  func chat(_ cwd: String, worktree: Bool = true, base: String?, baseline: String? = nil) -> ThreadInfo {
    ThreadInfo(
      projectID: project, agent: "claude", title: "", cwd: cwd, isWorktree: worktree, worktreeBaseSHA: base,
      worktreeBaselineSHA: baseline)
  }
  var own = chat("/w", base: "a")
  let subagent = chat("/w", base: "a", baseline: "c")
  let others = [
    chat("/w", base: nil), chat("/w/nested", base: "a"), chat("/elsewhere", base: "a"),
    chat("/w", worktree: false, base: "a"), chat("/w", base: "m1"),
  ]
  let edits = ReviewStartEdit.edits(
    after: plan(.rebase("fix-login", onto: main)), threads: [own, subagent] + others, resolve: { $0 })
  t.eq(edits.map(\.thread), [own.id, subagent.id])
  t.eq(edits.last?.after.base, "m1")
  t.eq(edits.last?.after.baseline, "m1")  // a subagent's inspection starts there too
  t.eq(edits.first?.after.baseline, nil)  // nothing recorded, nothing invented

  guard let edit = edits.first else { return }
  let original = own
  edit.apply(to: &own)
  t.eq(own.worktreeBaseSHA, "m1")
  edit.revert(&own)
  t.eq(own, original)
  own.worktreeBaseSHA = "later"
  edit.revert(&own)
  t.eq(own.worktreeBaseSHA, "later")  // moved since: left alone
  var stranger = others[2]
  edit.apply(to: &stranger)
  t.eq(stranger, others[2])
}

/// What the palette and branch menu offer, and what an agent is asked when branches conflict.
func gitOperationTextTests(_ t: T) throws {
  t.eq(GitBranchAction.actions(branch: "main", main: "main"), [])
  t.eq(GitBranchAction.actions(branch: nil, main: "main"), [])
  t.eq(GitBranchAction.actions(branch: "fix-login", main: nil), [])
  let actions = GitBranchAction.actions(branch: "fix-login", main: "trunk")
  t.eq(actions.map(\.title), [
    "Merge fix-login into trunk…", "Update fix-login from trunk…", "Rebase fix-login onto trunk…",
  ])
  t.eq(actions.first?.operation, .merge(GitBranchName("fix-login"), into: "trunk", fastForward: false))

  func ask(_ operation: GitOperation, _ paths: [String] = ["a.swift", "b.swift"], commit: String? = nil) -> ConflictRequest? {
    var p = plan(operation)
    p.conflicts = .init(paths: paths, commit: commit)
    return ConflictRequest(p)
  }
  let expected = "Merge `main` into `fix-login` in this checkout. These files conflict: `a.swift`, `b.swift`. "
    + "Keep the intent of both sides, run the relevant tests and commit the merge. Don't push. "
    + "Tell me how you resolved each file."
  let main = GitBranchName("main"), login = GitBranchName("fix-login")
  let landing = ask(.merge(login, into: "main", fastForward: false))
  t.eq(landing?.text, expected)  // landing on main is resolved on the branch
  t.eq(landing?.branch, "fix-login")
  t.eq(ask(.merge(main, into: "fix-login", fastForward: false)), landing)  // the same request as updating
  t.eq(ask(.merge(GitBranchName("origin/x", remote: true), into: "main", fastForward: false)), nil)
  t.eq(ConflictRequest(plan(.merge(login, into: "main", fastForward: false))), nil)  // no conflicts
  t.eq(ask(.switchBranch(main)), nil)

  let rebase = ask(.rebase("fix-login", onto: main), ["a.swift"], commit: "Add `login`\nnow")
  t.eq(rebase?.branch, "fix-login")
  t.expect(rebase?.text.hasPrefix(
    "Rebase `fix-login` onto `main` in this checkout. It stops at the commit `Add 'login' now`, where these files conflict: `a.swift`."
  ) == true, rebase?.text ?? "nil")
  let many = ask(.rebase("fix-login", onto: main), (0..<40).map { "f\($0)" })
  t.expect(many?.text.contains("`f29` and 10 more") == true)
}

/// A worktree started from a contributor's commit is theirs, whatever its name and folder.
func gitForkedWorkTests(_ t: T) throws {
  let dir = makeRepo()
  defer { removeCheckout(dir) }
  func commit(_ name: String) -> String {
    try? name.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
    sh(dir, ["add", "-A"])
    sh(dir, ["commit", "-q", "-m", name])
    return Git.resolveCommit(dir) ?? ""
  }
  let shared = commit("one")
  let trunk = Git.currentBranch(dir) ?? "main"
  sh(dir, ["checkout", "-q", "-b", "fork"])
  let first = commit("two")
  _ = commit("three")
  sh(dir, ["checkout", "-q", "-b", "from-fork"])
  let child = commit("four")
  sh(dir, ["checkout", "-q", trunk])
  let ours = commit("five")
  func theirs(_ commit: String) -> Bool { Git.sharesUnlandedWork(dir, commit: commit, with: "fork") }
  t.expect(theirs(first), "part of the fork's branch")
  t.expect(theirs(child), "built on it")
  t.expect(!theirs(ours) && !theirs(shared), "main's own commits")
  t.expect(!Git.sharesUnlandedWork(dir, commit: first, with: "missing"), "no such branch")
  sh(dir, ["merge", "-q", "--no-edit", "fork"])
  t.expect(!theirs(first), "landed")
}

/// Typing a command into a new terminal without running it.
func tmuxTypeTests(_ t: T) throws {
  for bad in ["", "a\nb", "a\r", "a\u{1b}[A", "a\u{7f}", "a\u{2028}b", "a\u{202e}b", "a\tb"] {
    t.expect(!Tmux.canType(bad), bad.debugDescription)
  }
  t.expect(Tmux.canType("git merge --no-ff 'é/ü' ;"))

  guard let tmux = Shell.which("tmux") else { return }
  let socket = "walrus-type-\(UUID().uuidString.prefix(8))"
  let made = NSTemporaryDirectory() + "walrus-typed-\(UUID().uuidString)"
  Shell.run([tmux, "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "new", "-x", "300", "-y", "20", "/bin/sh"])
  let socketPath = Shell.run([tmux, "-L", socket, "display", "-p", "#{socket_path}"]).stdout
    .trimmingCharacters(in: .whitespacesAndNewlines)
  defer {
    Shell.run([tmux, "-L", socket, "kill-server"])
    if !socketPath.isEmpty { try? FileManager.default.removeItem(atPath: socketPath) }
    try? FileManager.default.removeItem(atPath: made)
  }
  // `Enter` and `-l` are key names and flags to tmux, and a last `;` ends its command.
  let text = "touch \(made) Enter -l 'x y';"
  t.expect(Tmux.type(text, into: "new", socket: socket), "typed")
  var screen = ""
  for _ in 0..<40 {
    screen = Tmux.capture("new", socket: socket) ?? ""
    if screen.contains(text) { break }
    Thread.sleep(forTimeInterval: 0.05)
  }
  t.expect(screen.contains(text), "shown as given: \(screen)")
  t.expect(!FileManager.default.fileExists(atPath: made), "not run")

  t.expect(!Tmux.type("ls", into: "missing", socket: socket, timeout: 0.3), "no such terminal")
  Shell.run([tmux, "-L", socket, "new-session", "-d", "-s", "busy", "sleep 30"])
  t.expect(!Tmux.type("ls", into: "busy", socket: socket, timeout: 0.6), "no shell to type at")
}
