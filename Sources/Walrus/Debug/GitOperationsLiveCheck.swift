import Foundation
import WalrusCore

/// Opt-in (`WALRUS_GIT_OPS_LIVE=1` with `WALRUS_SNAPSHOT_ONLY=TerminalMode`): merges, rebases,
/// undoes and refuses through a real `AppModel` in a throwaway repo. Prints `ok git operations
/// live` or fails.
@MainActor
enum GitOperationsLiveCheck {
  /// The one isolated run allowed to change a repository: its own.
  private(set) static var isRunning = false

  static func run() {
    isRunning = true
    defer { isRunning = false }
    let fm = FileManager.default
    let base = fm.temporaryDirectory
      .appendingPathComponent("walrus-git-ops-\(UUID().uuidString)").resolvingSymlinksInPath().path
    let repo = base + "/repo"
    var _model: AppModel?
    func fail(_ what: String) -> Never {
      print("FAIL git operations live: \(what)")
      for n in _model?.notifications.items ?? [] { print("  notice: \(n.title): \(n.body)") }
      try? fm.removeItem(atPath: base)
      exit(EXIT_FAILURE)
    }
    func expect(_ ok: Bool, _ what: String) { if !ok { fail(what) } }
    @discardableResult func git(_ cwd: String, _ args: String...) -> String {
      let r = Shell.run(["git"] + args, cwd: cwd)
      if !r.ok { fail("git \(args.joined(separator: " ")): \(r.stderr)") }
      return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func commit(_ cwd: String, _ file: String, _ text: String) {
      do { try text.write(toFile: cwd + "/" + file, atomically: true, encoding: .utf8) } catch { fail("\(error)") }
      git(cwd, "add", "-A")
      git(cwd, "commit", "-qm", "Change \(file)")
    }
    func head(_ cwd: String) -> String { git(cwd, "rev-parse", "HEAD") }
    /// Runs the main loop until `work`, on the main actor, has finished.
    func wait<Value>(_ what: String, _ work: @escaping @MainActor () async -> Value) -> Value {
      var value: Value?
      Task { value = await work() }
      _ = Snapshots.wait(upTo: 60, step: 0.02) { value != nil }
      guard let value else { fail("\(what) never finished") }
      return value
    }

    do { try fm.createDirectory(atPath: repo, withIntermediateDirectories: true) } catch { fail("\(error)") }
    git(repo, "init", "-q", "-b", "main")
    for (key, value) in [
      ("user.name", "Fixture"), ("user.email", "fixture@example.invalid"), ("commit.gpgsign", "false"),
      ("core.hooksPath", "/dev/null"),
    ] { git(repo, "config", key, value) }
    commit(repo, "base.txt", "base\n")
    let start = head(repo)
    guard case .success(let tree) = Git.addWorktree(repo: repo, branch: "fix-login", root: "sibling") else {
      fail("couldn't make the worktree")
    }
    commit(tree, "login.txt", "login\n")
    commit(repo, "news.txt", "news\n")
    let main = head(repo), work = head(tree)

    let model = Snapshots.scratchModel(in: URL(fileURLWithPath: base + "/state"))
    _model = model
    model.config.worktreeRoot = "sibling"  // in memory only: isolated runs never save config
    let project = Project(name: "live", path: repo)
    var chat = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Login", cwd: tree, branch: "fix-login", isWorktree: true)
    chat.worktreeBaseSHA = start
    let mainChat = ThreadInfo(projectID: project.id, agent: "claude", title: "Main", cwd: repo)
    model.projects = [project]
    model.threads = [chat, mainChat]
    func reviewStart() -> String? { model.threadInfo(for: chat.id)?.worktreeBaseSHA }

    func plan(_ operation: GitOperation, in cwd: String) -> GitOperationPlan {
      wait("planning") { await Task.detached { Git.planOperation(operation, cwd: cwd, repo: repo) }.value }
    }
    func perform(_ what: String, _ operation: GitOperation, in cwd: String) {
      let shown = plan(operation, in: cwd)
      expect(shown.canRun, "\(what) can't run: \(shown.blocker?.message ?? "conflicts")")
      if let reason = model.gitOperationBlocker(shown) { fail("\(what) is blocked: \(reason)") }
      let request = GitOperationRequest(project: project.id, cwd: cwd, operation: operation)
      let revision = model.gitRevision
      switch wait(what, { await model.runGitOperation(shown, request: request) }) {
      case .done: break
      case .changed: fail("\(what): the plan changed though nothing moved")
      case .failed(let reason): fail("\(what): \(reason)")
      }
      expect(model.switchingCheckout == nil, "\(what) left the folder locked")
      expect(model.gitRevision != revision && model.gitOperationOutcome != nil, "\(what) didn't report its outcome")
    }
    func undo(_ what: String) {
      if let reason = wait("undoing \(what)", { await model.undoGitOperation() }) { fail("undoing \(what): \(reason)") }
      expect(model.gitOperationOutcome == nil && model.switchingCheckout == nil, "undoing \(what) left something behind")
    }
    let mainBranch = GitBranchName("main"), login = GitBranchName("fix-login")

    // Bringing main in: the review goes on showing only the chat's work.
    perform("updating", .merge(mainBranch, into: "fix-login", fastForward: true), in: tree)
    expect(reviewStart() == main, "the review doesn't start at main's tip after an update")
    expect(git(tree, "diff", "--name-only", main) == "login.txt", "an update shows main's files as the chat's")
    undo("the update")
    expect(head(tree) == work && reviewStart() == start, "undo didn't put the branch and its review back")

    perform("rebasing", .rebase("fix-login", onto: mainBranch), in: tree)
    expect(git(tree, "rev-parse", "HEAD^") == main && reviewStart() == main, "the rebase isn't on main")
    undo("the rebase")
    expect(head(tree) == work && reviewStart() == start, "undo didn't put the rebased branch back")

    // Looked at from the chat's folder, run in the one that has main.
    perform("merging", .merge(login, into: "main", fastForward: false), in: tree)
    expect(git(repo, "rev-parse", "HEAD^1", "HEAD^2") == main + "\n" + work, "not a merge commit of the two tips")
    expect(head(tree) == work && reviewStart() == start, "merging into main touched the chat's branch")
    undo("the merge")
    expect(head(repo) == main, "undo didn't put main back")

    // What was confirmed is not what is there any more.
    let merge = GitOperation.merge(login, into: "main", fastForward: false)
    let stale = plan(merge, in: tree)
    commit(repo, "late.txt", "late\n")
    let late = head(repo)
    let request = GitOperationRequest(project: project.id, cwd: tree, operation: merge)
    guard case .changed(let fresh) = wait("a stale merge", { await model.runGitOperation(stale, request: request) })
    else { fail("a stale plan ran") }
    expect(fresh != stale && head(repo) == late, "a stale plan changed something")

    // Someone working in the folder.
    model.threads[1].terminalHandoff = true
    expect(model.gitOperationBlocker(fresh) != nil, "Terminal UI in main's folder doesn't block a merge")
    guard case .failed = wait("a blocked merge", { await model.runGitOperation(fresh, request: request) }) else {
      fail("a merge ran under Terminal UI")
    }
    let folder = plan(.newWorktree(branch: "side", start: late), in: repo)
    expect(model.gitOperationBlocker(folder) == nil, "a busy folder blocks a new worktree")
    model.threads[1].terminalHandoff = nil
    expect(head(repo) == late, "a blocked merge changed main")

    // Branch changes: refused in a chat's worktree, fine in the project's folder.
    let detour = GitOperation.newBranch(name: "detour", start: late)
    expect(model.gitOperationBlocker(plan(detour, in: tree)) != nil, "a chat's worktree can leave its branch")
    perform("a new branch", detour, in: repo)
    expect(Git.currentBranch(repo) == "detour", "the folder isn't on the new branch")
    undo("the new branch")
    expect(Git.currentBranch(repo) == "main", "Switch Back didn't go back")

    let selected = model.selection
    perform("a new worktree", .newWorktree(branch: "side", start: late), in: repo)
    guard let side = model.threads.first(where: { $0.branch == "side" }) else { fail("the new worktree has no chat") }
    expect(side.isWorktree && side.worktreeBaseSHA == late && fm.fileExists(atPath: side.cwd), "the new chat isn't set up")
    expect(model.selection == selected && model.existingSession(side.id) == nil, "a new worktree opened or started its chat")

    // A chat's own folder goes through the removal that knows about chats.
    model.reviewGitOperation(.removeWorktree(path: tree), project: project.id, cwd: repo)
    expect(model.worktreeRemovalRequest == chat.id && model.gitOperationRequest == nil, "a chat's worktree skips its own removal")
    model.worktreeRemovalRequest = nil

    // Conflicts are handed to the chat on the branch, and only typed.
    commit(tree, "base.txt", "login's base\n")
    commit(repo, "base.txt", "main's base\n")
    let conflicted = plan(merge, in: repo)
    expect(conflicted.conflicts?.paths == ["base.txt"], "the conflict wasn't predicted")
    model.reviewGitOperation(merge, project: project.id, cwd: repo)
    expect(model.conflictResolvers(conflicted).map(\.id) == [chat.id], "the wrong chats are offered to resolve it")
    model.askAgentToResolve(conflicted, thread: chat.id)
    _ = Snapshots.wait(upTo: 10, step: 0.02) { model.drafts[chat.id] != nil }
    expect(model.drafts[chat.id]?.hasPrefix("Merge `main` into `fix-login`") == true, "the request isn't in the composer")
    expect(model.existingSession(chat.id)?.items.isEmpty != false, "the request was sent")

    _ = Snapshots.wait(upTo: 1, step: 0.05) { false }  // let the last refreshes finish before the folder goes
    try? fm.removeItem(atPath: base)
    print("ok git operations live")
  }
}
