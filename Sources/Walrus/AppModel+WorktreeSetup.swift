import AppKit
import Foundation
import WalrusBrowser
import WalrusCore

// New-worktree setup, and the "send this to the agent" actions of the terminal and browser
// panes. All of them put something in front of a thread without sending anything for the user.

extension AppModel {
  // MARK: New-worktree setup

  func setWorktreeSetup(_ setup: WorktreeSetup?, for project: Project) {
    guard let i = projects.firstIndex(where: { $0.id == project.id }) else { return }
    let cleaned = setup?.normalized
    projects[i].worktreeSetup = cleaned?.isEmpty == false ? cleaned : nil
    persist()
    // The session host creates subagent worktrees, so it needs the new setup too.
    syncSubagentBridge()
  }

  /// `SubagentHost`: what a subagent's new worktree in this project gets.
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? {
    guard !Snapshots.isIsolatedRun, let project = projects.first(where: { $0.id == id }),
      let setup = project.worktreeSetup, !setup.isEmpty
    else { return nil }
    return (setup, project.path)
  }

  /// Call once a thread exists for a checkout. If Walrus has just created that worktree (and
  /// not merely reused one), copy the project's files into it and start its setup command in
  /// the thread's terminal. Nothing waits for it: the agent connects and takes its first
  /// prompt meanwhile, and the user can watch the command by opening the terminal.
  func runWorktreeSetup(for thread: ThreadInfo) {
    guard thread.isWorktree else { return }
    let path = thread.effectiveWorktreePath
    // Claimed even when there is nothing to run, so the checkout stops counting as new.
    guard FreshWorktrees.claim(path), let plan = worktreeSetup(forProject: thread.projectID) else { return }
    let session = terminalSessionName(thread)
    let title = "Worktree setup · \(projects.first { $0.id == thread.projectID }?.name ?? thread.title)"
    let id = thread.id
    Task.detached(priority: .userInitiated) { [weak self] in
      let done = plan.setup.run(from: plan.source, to: path, session: session)
      var failures = done.report.problems
      switch done.command {
      case .none, .typed: break
      case .failed(let why): failures.append(why)
      case .started(let statusFile):
        // Report the copy first: the command may run for minutes.
        if !failures.isEmpty { await self?.worktreeSetupFailed(title, failures, thread: id) }
        failures = []
        if let status = WorktreeSetup.waitForExit(statusFile: statusFile, session: session), status != 0 {
          failures = ["The setup command exited with status \(status). Its output is in the thread's terminal (⌘J)."]
        }
      }
      if !failures.isEmpty { await self?.worktreeSetupFailed(title, failures, thread: id) }
    }
  }

  private func worktreeSetupFailed(_ title: String, _ lines: [String], thread: UUID) {
    // The thread may be gone by the time a long command fails.
    guard threadInfo(for: thread) != nil else { return }
    let body = lines.prefix(4).joined(separator: "\n") + (lines.count > 4 ? "\n… and \(lines.count - 4) more" : "")
    postNotification(AppNotification(kind: .error, title: title, body: body, threadID: thread))
  }

  // MARK: Sending pane contents to the composer

  /// Insert a block under whatever the user has already typed. Never sends.
  func insertSnippet(_ text: String, thread: UUID) {
    let draft = drafts[thread] ?? ""
    insertIntoComposer((draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n\n") + text, thread: thread)
    focusComposer(thread)
  }

  /// Put the recent output of the thread's active terminal tab into its composer.
  func sendTerminalOutput(of thread: ThreadInfo) {
    let store = TerminalTabStore.shared
    let tabs = store.tabs(for: thread, model: self)
    let active = store.activeID(for: thread, model: self)
    guard let tab = tabs.first(where: { $0.id == active }) ?? tabs.first else { return }
    let (session, name, id) = (tab.sessionName, tab.title, thread.id)
    Task {
      let text = await Task.detached(priority: .userInitiated) {
        Tmux.capture(session, lines: ComposerSnippet.terminalLines).flatMap { ComposerSnippet.terminal($0, name: name) }
      }.value
      // Nothing to send: the terminal was never opened, or it is empty.
      guard let text else { return NSSound.beep() }
      insertSnippet(text, thread: id)
    }
  }

  /// Put the page's console errors, with its address, into its thread's composer.
  func sendConsoleErrors(of page: BrowserPage) {
    let errors = page.console.filter { $0.level == "error" }.map(\.text)
    guard let text = ComposerSnippet.consoleErrors(errors, url: page.url?.absoluteString) else { return }
    insertSnippet(text, thread: page.thread.id)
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
