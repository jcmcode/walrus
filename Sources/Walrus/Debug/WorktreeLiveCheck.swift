import Foundation
import WalrusCore

/// Opt-in (`WALRUS_WORKTREE_LIVE=1` with `WALRUS_SNAPSHOT_ONLY=TerminalMode`): removes and
/// recreates a real worktree through `AppModel` in a throwaway repo, because those paths are
/// app-side and the test executable can't reach them. Prints `ok worktree live` or fails.
@MainActor
enum WorktreeLiveCheck {
  static func run() {
    let fm = FileManager.default
    let base = fm.temporaryDirectory
      .appendingPathComponent("walrus-worktree-live-\(UUID().uuidString)").resolvingSymlinksInPath().path
    let repo = base + "/repo"
    try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
    func fail(_ what: String) -> Never {
      print("FAIL worktree live: \(what)")
      try? fm.removeItem(atPath: base)
      exit(EXIT_FAILURE)
    }
    func git(_ cwd: String, _ args: [String]) {
      let r = Shell.run(
        ["git", "-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture", "-c", "commit.gpgsign=false"]
          + args, cwd: cwd)
      if !r.ok { fail("git \(args.joined(separator: " ")): \(r.stderr)") }
    }
    func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    func wait(_ what: String, _ done: () -> Bool) {
      if !Snapshots.wait(upTo: 30, step: 0.02, until: done) { fail(what) }
    }
    git(repo, ["init", "-q", "-b", "main"])
    try? "base\n".write(toFile: repo + "/base.txt", atomically: true, encoding: .utf8)
    git(repo, ["add", "."])
    git(repo, ["commit", "-qm", "init"])
    // Where Walrus makes this project's worktrees, so archiving counts it as its own.
    guard case .success(let wt) = Git.addWorktree(repo: repo, branch: "feat/live", root: "sibling") else {
      fail("couldn't make the worktree")
    }
    // One the user made somewhere else.
    let external = base + "/external"
    git(repo, ["worktree", "add", "-q", "-b", "feat/external", external])
    try? "edited\n".write(toFile: wt + "/base.txt", atomically: true, encoding: .utf8)
    try? "new\n".write(toFile: wt + "/untracked.txt", atomically: true, encoding: .utf8)

    let model = Snapshots.scratchModel(in: URL(fileURLWithPath: base + "/state"))
    model.config.worktreeRoot = "sibling"  // in memory only: isolated runs never save config
    model.config.archiveRemovesWorktree = true
    let project = Project(name: "live", path: repo)
    let thread = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Live", cwd: wt, branch: "feat/live", isWorktree: true)
    // A subagent working in its parent's folder: it loses the folder too, and may ask for it back.
    let child = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Child", cwd: wt, branch: "feat/live",
      parentThreadID: thread.id, subagentDepth: 1)
    model.projects = [project]
    model.threads = [thread, child]

    if model.worktreeRelease(for: child) != nil { fail("a subagent in its parent's folder offered to remove it") }
    guard let release = model.worktreeRelease(for: thread), release.users.map(\.id) == [thread.id, child.id] else {
      fail("the release didn't list both threads")
    }
    model.removeWorktree(for: thread)
    wait("removal never finished") { model.missingWorktrees == [thread.id, child.id] && model.worktreeWork.isEmpty }
    if fm.fileExists(atPath: wt) { fail("the folder is still there") }
    if model.threads.count != 2 { fail("a thread went with its worktree") }
    if model.unavailableAgentMessage(for: thread) == nil { fail("a thread without a folder still offers to connect") }
    if model.worktreeRelease(for: thread) != nil { fail("a removed worktree offers removal again") }

    model.recreateWorktree(for: child)
    wait("recreation never finished") { model.missingWorktrees.isEmpty && model.worktreeWork.isEmpty }
    if read(wt + "/base.txt") != "edited\n" || read(wt + "/untracked.txt") != "new\n" {
      fail("uncommitted work didn't come back")
    }
    let leftovers = Shell.run(["git", "for-each-ref", "refs/walrus/", "refs/heads/walrus-wt-delete-*"], cwd: repo).stdout
    if !leftovers.isEmpty { fail("recovery refs were left behind: \(leftovers)") }

    // Archiving removes the worktree Walrus made, says so on its button, and leaves the
    // user's own alone.
    let own = ThreadInfo(
      projectID: project.id, agent: "claude", title: "External", cwd: external, branch: "feat/external", isWorktree: true)
    model.threads.append(own)
    if model.archiveTitle(for: thread) != "Archive and Remove Worktree" { fail("the archive button doesn't say it removes the worktree") }
    if model.archiveTitle(for: own) != "Archive" { fail("the archive button claims a worktree Walrus didn't make") }
    model.archiveThread(own)
    model.archiveThread(thread)
    wait("archive removal never finished") { model.missingWorktrees.contains(thread.id) && model.worktreeWork.isEmpty }
    if fm.fileExists(atPath: wt) { fail("the archived thread's folder is still there") }
    if !fm.fileExists(atPath: external) { fail("archiving removed a worktree Walrus didn't make") }
    if model.threads.count != 3 { fail("archiving lost a thread") }
    try? fm.removeItem(atPath: base)
    print("ok worktree live")
  }
}
