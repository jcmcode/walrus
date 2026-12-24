import AppKit
import Foundation
import WalrusBrowser
import WalrusCore

// New-worktree setup, and the "send this to the agent" actions of the terminal and browser
// panes. All of them put something in front of a thread without sending anything for the user.

extension AppModel {
  // MARK: New-worktree setup

  /// Save what the sheet edits (files and command). The withheld list isn't the sheet's to change.
  func setWorktreeSetup(_ setup: WorktreeSetup?, for project: Project) {
    guard let i = projects.firstIndex(where: { $0.id == project.id }) else { return }
    var cleaned = (setup ?? WorktreeSetup()).normalized
    cleaned.withheld = projects[i].worktreeSetup?.withheld
    storeWorktreeSetup(cleaned, at: i)
  }

  private func storeWorktreeSetup(_ setup: WorktreeSetup, at i: Int) {
    let cleaned = setup.normalized
    projects[i].worktreeSetup = cleaned.isBlank ? nil : cleaned
    persist()
    // The session host creates subagent worktrees, so it needs the new setup too.
    syncSubagentBridge()
  }

  /// `SubagentHost`: what a subagent's new worktree in this project gets.
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? {
    guard !Snapshots.isIsolatedRun, let project = projects.first(where: { $0.id == id }), !project.isRemote,
      let setup = project.worktreeSetup, !setup.isEmpty
    else { return nil }
    return (setup, project.path)
  }

  /// Call once a thread exists for a checkout. If Walrus has just created that worktree (and
  /// not merely reused one), copy the project's files into it and start its setup command in
  /// the thread's terminal panel (⌘J). Nothing waits for it: the agent connects and takes its
  /// first prompt meanwhile, and the user can watch the command by opening the panel.
  func runWorktreeSetup(for thread: ThreadInfo, claimedFolder: FreshWorktrees.Folder?) {
    projectSkills.refresh()
    let path = thread.effectiveWorktreePath
    // A thread that joins a checkout setup was withheld from works on the same code, and
    // so do the worktrees its subagents cut from it.
    if !isWorktreeSetupWithheld(thread), threads.contains(where: {
      $0.id != thread.id && $0.projectID == thread.projectID && $0.isWorktree
        && $0.effectiveWorktreePath == path && isWorktreeSetupWithheld($0)
    }) {
      withholdWorktreeSetup(from: thread, skipped: false, why: .derived)
    }
    guard let folder = claimedFolder, let plan = worktreeSetup(forProject: thread.projectID) else { return }
    guard !isWorktreeSetupWithheld(thread) else {
      postWorktreeSetupSkipped(thread, why: .derived)
      return
    }
    let title = worktreeSetupTitle(thread)
    let id = thread.id
    // Tracked per thread: deleting the thread stops it (`deleteThreads`).
    WorktreeSetupRuns.start(
      thread: id, setup: plan.setup, from: plan.source, to: path, folder: folder, session: terminalSessionName(thread),
      skillDirectory: projectSkills.store?.directory
    ) { [weak self] update in
      await self?.worktreeSetupReported(title, update, thread: id)
    }
  }

  /// A thread starting in a checkout an earlier launch left (an interrupted Ramble launch)
  /// whose setup can't be claimed: say so, rather than leave it to look set up.
  func noteWorktreeSetupNotRun(for thread: ThreadInfo) {
    guard let plan = worktreeSetup(forProject: thread.projectID), !isWorktreeSetupWithheld(thread) else { return }
    var steps: [String] = []
    if !plan.setup.normalized.copy.isEmpty {
      steps.append("copy \(plan.setup.normalized.copy.joined(separator: ", ")) from the project folder")
    }
    if let command = plan.setup.normalized.command { steps.append("run `\(command)` in the thread's terminal (⌘J)") }
    postNotification(AppNotification(
      kind: .error, title: worktreeSetupTitle(thread),
      body: "Not run: Walrus couldn't verify that it created this worktree for this task. "
        + "To set it up, \(steps.joined(separator: ", then ")).",
      threadID: thread.id))
  }

  /// `SubagentHost` and `SessionHostClient`: surface a subagent's worktree setup failure
  /// (or fork-PR skip) in the in-app notification feed under its owning thread.
  func reportWorktreeSetup(_ notice: WorktreeSetupNotice) {
    let child = notice.thread
    guard threadInfo(for: child.id) != nil,
      let ownerID = IslandActivity.owner(of: child, in: threads),
      let owner = threadInfo(for: ownerID)
    else { return }
    let label = child.title.isEmpty ? agentName(child.agent) : child.title
    let title = "\(worktreeSetupTitle(owner)) · \(label)"
    let source = child.id == ownerID ? nil : child.id
    if notice.isForkSkip {
      postNotification(AppNotification(
        kind: .github, title: title,
        body: "Skipped for subagent “\(label)”: this thread continues work on a pull request from a fork. "
          + "The setup would copy your local files next to the contributor's code and run it. "
          + "If you trust the changes, copy the files and run the command yourself.",
        threadID: ownerID, agent: child.agent, sessionID: source))
    } else if let lines = notice.lines, !lines.isEmpty {
      let body = lines.prefix(4).joined(separator: "\n") + (lines.count > 4 ? "\n… and \(lines.count - 4) more" : "")
      postNotification(AppNotification(
        kind: notice.isFailure ? .error : .finished, title: title, body: body,
        threadID: ownerID, agent: child.agent, sessionID: source))
    }
  }

  private func worktreeSetupTitle(_ thread: ThreadInfo) -> String {
    "Worktree setup · \(projects.first { $0.id == thread.projectID }?.name ?? thread.title)"
  }

  private func worktreeSetupReported(_ title: String, _ update: WorktreeSetupRuns.Update, thread: UUID) {
    // The thread may be gone by the time a long command fails.
    guard threadInfo(for: thread) != nil else { return }
    let lines = update.lines
    let body = lines.prefix(4).joined(separator: "\n") + (lines.count > 4 ? "\n… and \(lines.count - 4) more" : "")
    postNotification(AppNotification(kind: update.isFailure ? .error : .finished, title: title, body: body, threadID: thread))
  }

  // MARK: Withholding setup from fork code

  /// Why a thread's worktree got no setup.
  enum WorktreeSetupWithheld {
    /// A pull request from a fork.
    case fork
    /// A pull request Walrus can't tell the origin of (cached before it recorded that).
    case unknownOrigin
    /// Cut from, or sharing the checkout of, a thread that had setup withheld.
    case derived
  }

  /// A worktree for a pull request from a fork holds code its contributor wrote. Setup there
  /// would copy the user's local files (`.env`) next to that code and then run it (`make deps`
  /// runs the fork's Makefile) in the user's shell, outside any agent's permission prompts.
  /// Call this before the thread is created: it takes the checkout's claim so nothing runs,
  /// and is true when a setup was actually held back. Then pass that to `withholdWorktreeSetup(from:)`.
  func claimWithheldWorktree(_ token: FreshWorktrees.Token?, at path: String, in project: Project) -> Bool {
    FreshWorktrees.claim(token, at: path) && worktreeSetup(forProject: project.id) != nil
  }

  /// True when `thread`, or a thread it descends from, had setup withheld.
  func isWorktreeSetupWithheld(_ thread: ThreadInfo) -> Bool {
    guard let setup = projects.first(where: { $0.id == thread.projectID })?.worktreeSetup else { return false }
    return setup.isWithheld(for: thread) { id in threads.first { $0.id == id } }
  }

  /// A fork can be open under a second project or from a subdirectory, and its
  /// recorded branch can now be checked out somewhere else. Keep both checks.
  func shouldWithholdSetup(from cwd: String, currentBranch: String?, targetBranch: String? = nil) -> Bool {
    let root = Git.checkoutRoot(containing: cwd) ?? Git.canonicalPath(cwd)
    return threads.contains { thread in
      guard isWorktreeSetupWithheld(thread) else { return false }
      if let branch = thread.branch, branch == currentBranch || branch == targetBranch { return true }
      return Git.inCheckout(thread.cwd, root: root)
        || (thread.isWorktree && Git.canonicalPath(thread.effectiveWorktreePath) == root)
    }
  }

  /// Record that `thread` runs someone else's code, so no worktree derived from it (a
  /// subagent's, a handoff's) is set up either, here or in the session host; and tell the
  /// user if a setup was skipped just now.
  func withholdWorktreeSetup(from thread: ThreadInfo, skipped: Bool, why: WorktreeSetupWithheld) {
    if let i = projects.firstIndex(where: { $0.id == thread.projectID }) {
      var setup = projects[i].worktreeSetup ?? WorktreeSetup()
      setup.withhold(thread.id) { id in self.threads.contains { $0.id == id } }
      storeWorktreeSetup(setup, at: i)
    }
    if skipped { postWorktreeSetupSkipped(thread, why: why) }
  }

  private func postWorktreeSetupSkipped(_ thread: ThreadInfo, why: WorktreeSetupWithheld) {
    let reason: String
    switch why {
    case .fork: reason = "this pull request comes from a fork"
    case .unknownOrigin: reason = "Walrus couldn't confirm that this pull request comes from this repository, so it is treated as a fork's"
    case .derived: reason = "this thread continues work on a pull request from a fork"
    }
    postNotification(AppNotification(
      kind: .github, title: worktreeSetupTitle(thread),
      body: "Skipped: \(reason). The setup would copy your local files next to the "
        + "contributor's code and run it. If you trust the changes, copy the files and run the command yourself.",
      threadID: thread.id))
  }

  // MARK: Sending pane contents to the composer

  /// Put a block into the thread's composer, after whatever the user has typed. Never sends.
  /// `insertIntoComposer` separates it from the existing text and reaches a thread whose
  /// composer isn't on screen.
  func insertSnippet(_ text: String, thread: UUID) {
    insertIntoComposer(text, thread: thread)
    focusComposer(thread)
  }

  /// The chat "Insert Terminal Output" writes to from the palette: the selected thread, or the
  /// chat the selected terminal belongs to (a terminal opened beside it with ⌘T).
  /// A chat on a device has no terminals here.
  var terminalOutputTarget: ThreadInfo? { chromeThread.flatMap { isRemote($0) ? nil : $0 } }

  /// Which of `thread`'s terminals "Insert Terminal Output" reads. A chat has two kinds: the
  /// terminals opened beside it (⌘T, companion panes) and its tabs in the terminal panel (⌘J).
  /// The one the user is in wins, then the panel while it shows this chat's, then a terminal on
  /// screen beside the chat, and last the panel's tab even when closed (a new worktree's setup
  /// command runs there).
  func terminalOutputSource(for thread: ThreadInfo) -> (session: String, title: String) {
    func companion(_ id: UUID) -> (session: String, title: String) {
      let title = ScratchStore.shared.title(id)
      return (ScratchWindows.sessionName(id), title.isEmpty ? "Terminal" : title)
    }
    // Only terminals on screen, by the rules of `WorkspaceLayout.watchedPane`: not behind
    // another zoomed pane, nor under the markdown panel. That holds for the one in focus
    // too: the keyboard can stay on a pane the user can no longer see.
    let layout = spaces.layout(for: thread.projectID)
    let covered = spaces.active == thread.projectID ? markdownCoveredPanes : []
    let inCode = spaces.active == thread.projectID && codeViewPane != nil
    let shown = visibleTerminals(of: thread).filter { pane in
      (inCode || layout.zoomed.map { $0 == pane } ?? true) && !covered.contains(pane)
    }
    let place = TerminalPlace(thread)
    let tab = TerminalTabStore.shared.activeTab(for: place)
    let inPanel = showTerminal && terminalPlace == place
    // The chat's own terminal stays the active pane while the user types in the panel.
    if inPanel, TerminalCache.shared.lastFocused == tab.sessionName { return (tab.sessionName, tab.displayTitle) }
    if spaces.active == thread.projectID, let active = workspace.active, shown.contains(active) {
      return companion(active)
    }
    if !inPanel, let beside = shown.last { return companion(beside) }
    return (tab.sessionName, tab.displayTitle)
  }

  /// Put the recent output of one of the thread's terminals (`terminalOutputSource`) into its
  /// composer.
  func sendTerminalOutput(of thread: ThreadInfo) {
    if refusesRemote(isRemote(thread)) { return }
    let source = terminalOutputSource(for: thread)
    insertTerminalOutput(session: source.session, title: source.title, into: thread.id)
  }

  /// Put the recent output of the terminal pane `pane` into the composer of the chat it
  /// belongs to (the button in a chat terminal's bar).
  func sendTerminalOutput(ofPane pane: UUID) {
    guard let owner = ScratchStore.shared.entry(pane)?.ownerThread, threadInfo(for: owner) != nil else {
      return NSSound.beep()
    }
    let title = ScratchStore.shared.title(pane)
    insertTerminalOutput(
      session: ScratchWindows.sessionName(pane), title: title.isEmpty ? "Terminal" : title, into: owner)
  }

  /// The chat is brought into view, so the draft is seen. `question` goes under the output.
  func insertTerminalOutput(session: String, title: String, into thread: UUID, question: String? = nil) {
    Task {
      let text = await Task.detached(priority: .userInitiated) {
        Tmux.capture(session, lines: ComposerSnippet.terminalLines).flatMap { ComposerSnippet.terminal($0, name: title) }
      }.value
      // Nothing to send: the terminal was never opened, or it is empty.
      guard let text else { return NSSound.beep() }
      if codeHidesPanes || !workspace.threadIDs.contains(thread) { selection = thread }
      insertSnippet(text + (question ?? ""), thread: thread)
    }
  }

  /// Put the page's console errors and failed requests (or whatever `filter` shows), with its
  /// address, into its thread's composer.
  func sendConsole(of page: BrowserPage, filter: BrowserLogFilter = .errors) {
    page.flushLog()
    guard let text = ComposerSnippet.browserLog(page.logBook.lines(filter), filter: filter, url: page.url?.absoluteString)
    else { return }
    insertSnippet(text, thread: page.thread.id)
  }

  /// Put a reference to the element the user clicked, and a picture of it, into the page's
  /// thread's composer.
  func insertElement(of page: BrowserPage, at point: CGPoint) {
    let thread = page.thread.id
    Task {
      guard let picked = await page.pick(at: point) else { return page.pickFailed() }
      if let file = picked.screenshot {
        attach(await Task.detached(priority: .userInitiated) { AttachmentStaging.attachments(for: [file]) }.value, to: thread)
      }
      insertSnippet(ComposerSnippet.element(picked.element), thread: thread)
    }
  }

  /// Attach a picture of the page as it looks now to its thread's composer.
  func attachScreenshot(of page: BrowserPage) {
    let thread = page.thread.id
    Task {
      guard let file = try? await page.userScreenshot() else { return NSSound.beep() }
      // Staging copies the image out of the browser's temporary folder, so it outlives the page.
      let staged = await Task.detached(priority: .userInitiated) { AttachmentStaging.attachments(for: [file]) }.value
      guard !staged.isEmpty else { return NSSound.beep() }
      attach(staged, to: thread)
    }
  }
}
