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
    var _model: AppModel?
    func fail(_ what: String) -> Never {
      print("FAIL worktree live: \(what)")
      for n in _model?.notifications.items ?? [] { print("  notice: \(n.title): \(n.body)") }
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
    _model = model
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

    // A path reached through a symlink is still in the project's worktree folder, either way
    // round (`/tmp` is `/private/tmp`, and a repo can be opened through a link).
    guard wt.hasPrefix(base + "/") else { fail("the worktree isn't under the scratch folder: \(wt)") }
    let link = base + "/link"
    do { try fm.createSymbolicLink(atPath: link, withDestinationPath: base) } catch { fail("couldn't make a symlink: \(error)") }
    let linkedProject = Project(name: "linked", path: link + "/repo")
    let viaLinkedProject = ThreadInfo(
      projectID: linkedProject.id, agent: "claude", title: "Linked project", cwd: wt, branch: "feat/live", isWorktree: true)
    let viaLinkedPath = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Linked path", cwd: link + wt.dropFirst(base.count),
      branch: "feat/live", isWorktree: true)
    model.projects = [project, linkedProject]
    if !model.isManagedWorktree(viaLinkedProject) { fail("a project opened through a symlink doesn't own its worktrees") }
    if !model.isManagedWorktree(viaLinkedPath) { fail("a worktree reached through a symlink isn't Walrus's") }
    let folderThread = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Folder", cwd: Git.worktreeFolder(repo: repo, root: "sibling"),
      isWorktree: true)
    if model.isManagedWorktree(folderThread) { fail("the worktree folder itself counts as a worktree Walrus made") }
    // A project opened inside the worktree: removing it would leave the project on a missing folder.
    model.projects = [project, Project(name: "inner", path: wt)]
    model.threads = [thread]
    if model.offersWorktreeRemoval(thread) { fail("Remove Worktree… is offered with a project inside it") }
    if model.archiveTitle(for: thread) != "Archive" { fail("the archive button claims a worktree a project lives in") }
    model.projects = [project]
    model.threads = [thread, child]

    if model.worktreeRelease(for: child) != nil { fail("a subagent in its parent's folder offered to remove it") }
    guard let release = model.worktreeRelease(for: thread), release.users.map(\.id) == [thread.id, child.id] else {
      fail("the release didn't list both threads")
    }
    // Something still running in the checkout: the removal is refused, and nothing it only
    // stopped is forgotten (the panel's tabs stay registered).
    let store = TerminalTabStore.shared
    store.prepare(TerminalPlace(thread), model: model)
    store.addTab(for: TerminalPlace(thread))
    let tabs = TerminalTabStore.shared.sessionNames(for: .thread(thread.id))
    if tabs.count != 2 { fail("the panel didn't register its tabs") }
    func sleeper() -> Process {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/sleep")
      p.arguments = ["60"]
      p.currentDirectoryURL = URL(fileURLWithPath: wt)
      do { try p.run() } catch { fail("couldn't start a process in the worktree: \(error)") }
      return p
    }
    // The folder's own, from before a chat worked there.
    let folderPlace = TerminalPlace(owner: .folder(wt), cwd: wt)
    store.prepare(folderPlace, model: model)
    store.addTab(for: folderPlace)
    let busy = sleeper()
    model.removeWorktree(for: thread)
    if !model.worktreeWork.contains(thread.id) { fail("the refused removal never started") }
    wait("the refused removal never finished") { model.worktreeWork.isEmpty }
    busy.terminate()
    busy.waitUntilExit()
    if !fm.fileExists(atPath: wt) || !model.missingWorktrees.isEmpty { fail("a worktree with a process in it was removed") }
    if TerminalTabStore.shared.sessionNames(for: folderPlace.owner).count != 2 { fail("a refused removal forgot the folder's tabs") }
    if TerminalTabStore.shared.sessionNames(for: .thread(thread.id)) != tabs { fail("a refused removal forgot the panel's tabs") }

    let old = store.begin(.thread(child.id))
    // A shell of the folder's own, from when no chat was in front there. It holds the checkout,
    // and nothing in this window knows of it, as after a relaunch.
    let folder = Tmux.folderSessionName(wt)
    if Tmux.available {
      Shell.run(["tmux", "-L", Tmux.socket, "new-session", "-d", "-s", folder], cwd: wt)
      if !Tmux.hasSession(folder) { fail("couldn't start a folder terminal") }
    }
    model.removeWorktree(for: thread)
    wait("removal never finished") { model.missingWorktrees == [thread.id, child.id] && model.worktreeWork.isEmpty }
    if fm.fileExists(atPath: wt) { fail("the folder is still there") }
    if !TerminalTabStore.shared.sessionNames(for: folderPlace.owner).isEmpty { fail("a removed worktree's folder tabs are still stored") }
    if Tmux.hasSession(folder) { fail("a removed worktree's folder terminal still runs") }
    if model.threads.count != 2 { fail("a thread went with its worktree") }
    if model.unavailableAgentMessage(for: thread) == nil { fail("a thread without a folder still offers to connect") }
    if model.worktreeRelease(for: thread) != nil { fail("a removed worktree offers removal again") }
    if !TerminalTabStore.shared.sessionNames(for: .thread(thread.id)).isEmpty { fail("a removed worktree's panel tabs are still registered") }

    if store.restores.pending[.thread(child.id)] != nil { fail("removal kept a panel lookup alive") }
    model.recreateWorktree(for: child)
    wait("recreation never finished") { model.missingWorktrees.isEmpty && model.worktreeWork.isEmpty }
    store.finish(old, drawer: old.restore(data: nil, sessions: []))
    if store.ready(.thread(child.id)) { fail("a late panel lookup survived recreation") }
    if read(wt + "/base.txt") != "edited\n" || read(wt + "/untracked.txt") != "new\n" {
      fail("uncommitted work didn't come back")
    }
    let leftovers = Shell.run(["git", "for-each-ref", "refs/walrus/", "refs/heads/walrus-wt-delete-*"], cwd: repo).stdout
    if !leftovers.isEmpty { fail("recovery refs were left behind: \(leftovers)") }

    // Restored while archiving waits for the checkout to empty: the user wants it back, so
    // the worktree stays.
    let lingering = sleeper()
    model.archiveThread(thread)
    if !model.worktreeWork.contains(thread.id) { fail("archiving didn't start removing the worktree") }
    model.unarchiveThread(thread)
    lingering.terminate()
    lingering.waitUntilExit()
    wait("the abandoned archive removal never finished") { model.worktreeWork.isEmpty }
    if !fm.fileExists(atPath: wt) || !model.missingWorktrees.isEmpty { fail("a restored thread's worktree was removed") }
    if let i = model.threads.firstIndex(where: { $0.id == child.id }) { model.threads[i].archived = false }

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

    // Archiving a chat takes its subagents' worktrees, and the branches that hold nothing of
    // their own: one merged into the chat's branch goes (also when its worktree went earlier),
    // one with unmerged work stays.
    guard case .success(let chatTree) = Git.addWorktree(repo: repo, branch: "feat/chat", root: "sibling") else {
      fail("couldn't make the chat's worktree")
    }
    let chat = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Chat", cwd: chatTree, branch: "feat/chat", isWorktree: true)
    func spawn(_ name: String, root: String = "sibling") -> ThreadInfo {
      guard case .success(let made) = Git.createSubagentWorktree(
        parentCWD: chatTree, branch: "subagent/\(name)", root: root)
      else { fail("couldn't make \(name)'s worktree") }
      try? name.write(toFile: made.worktreePath + "/\(name).txt", atomically: true, encoding: .utf8)
      git(made.worktreePath, ["add", "."])
      git(made.worktreePath, ["commit", "-qm", name])
      return ThreadInfo(
        projectID: project.id, agent: "codex", title: name, cwd: made.cwd, branch: made.branch, isWorktree: true,
        worktreePath: made.worktreePath, worktreeBaseSHA: made.baseSHA, worktreeBaselineSHA: made.baselineSHA,
        parentThreadID: chat.id, subagentDepth: 1)
    }
    // `merged` was made under another worktree location, before the setting changed.
    let merged = spawn("merged", root: base + "/old-location"), earlier = spawn("earlier"), unmerged = spawn("unmerged")
    git(chatTree, ["merge", "-q", "--no-edit", "subagent/merged", "subagent/earlier"])
    guard case .success = Git.removeWorktreeKeepingThreads(path: earlier.effectiveWorktreePath) else {
      fail("couldn't remove a subagent's worktree")
    }
    model.threads += [chat, merged, earlier, unmerged]
    model.missingWorktrees.insert(earlier.id)
    model.archiveThread(chat)
    let family = [chat, merged, earlier, unmerged]
    wait("archiving the chat never finished") {
      model.worktreeWork.isEmpty && family.allSatisfy { model.missingWorktrees.contains($0.id) }
    }
    if let left = family.first(where: { fm.fileExists(atPath: $0.effectiveWorktreePath) }) {
      fail("\(left.title)'s worktree is still there")
    }
    let branches = Git.branches(repo).filter { $0.hasPrefix("subagent/") || $0 == "feat/chat" }.sorted()
    if branches != ["feat/chat", "subagent/unmerged"] { fail("wrong branches left: \(branches)") }
    let notices = model.notifications.items.filter { $0.title == "Unmerged subagent work in “Chat”" }
    if notices.count != 1 || notices.first?.threadID != chat.id
      || notices.first?.body.contains("subagent/unmerged") != true || notices.first?.body.contains("subagent/merged") != false
    { fail("archiving didn't say once which subagent work isn't merged") }
    // Restored, a cleaned-up subagent gets its worktree and branch back.
    model.unarchiveThread(chat)
    model.recreateWorktree(for: merged)
    wait("the subagent's worktree never came back") { model.worktreeWork.isEmpty && !model.missingWorktrees.contains(merged.id) }
    if read(merged.effectiveWorktreePath + "/merged.txt") != "merged" { fail("the subagent's work didn't come back") }
    try? fm.removeItem(atPath: base)
    print("ok worktree live")
  }
}
