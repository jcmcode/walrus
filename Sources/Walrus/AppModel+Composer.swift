import AppKit
import WalrusCore

/// Prompts of threads with no live session, read off the main thread so ⌘↑ does no disk I/O.
@MainActor
final class PromptRecall {
  struct Prompt: Sendable {
    var date: Date
    var text: String
  }

  /// Newest prompts last, per thread.
  var prompts: [UUID: [Prompt]] = [:]
  var warmed: [UUID: Date] = [:]
  /// The only record of what ⌘↑ is showing and which draft it set aside, per thread (or project, for
  /// its new chat), whichever composers show it. A send ends it, or anything that leaves the saved
  /// draft as all there is. Memory only: after a quit, the saved draft is what is left.
  private(set) var histories: [UUID: PromptHistory] = [:]

  /// The text to show for ⌘↑ / ⌘↓ in a box showing `shown`, if any.
  func step(_ id: UUID, older: Bool, shown: String, source: () -> [String]) -> String? {
    var history = histories[id] ?? PromptHistory()
    let next = history.step(older: older, current: shown, source: source)
    keep(history, for: id)
    return next
  }

  /// What to save as the draft now that a box went from `shown` to `text`.
  func edited(_ id: UUID, from shown: String, to text: String) -> String {
    guard var history = histories[id] else { return text }
    let draft = history.edit(from: shown, to: text)
    keep(history, for: id)
    return draft
  }

  func rewritten(_ id: UUID, to draft: String) {
    guard var history = histories[id] else { return }
    history.rewritten(to: draft)
    keep(history, for: id)
  }

  /// `shown` is on its way: the recall, if any, and the draft to put in its place.
  func sent(_ id: UUID, showing shown: String) -> (history: PromptHistory, draft: String)? {
    guard let history = histories.removeValue(forKey: id), let draft = history.draft(afterSending: shown) else { return nil }
    return (history, draft)
  }

  /// A send that `sent` let go of came back.
  func unsent(_ id: UUID, _ history: PromptHistory, text: String) {
    var history = history
    history.unsent(text)
    keep(history, for: id)
  }

  func forget(_ id: UUID) { histories[id] = nil }

  private func keep(_ history: PromptHistory, for id: UUID) {
    histories[id] = history.cursor == nil ? nil : history
  }

  /// Threads read per project, most recently updated first.
  nonisolated static let maxThreads = 12
  /// Prompts kept per thread.
  nonisolated static let maxPerThread = 30
  /// A focus change within this window reuses what was read.
  static let refreshInterval: TimeInterval = 60

  nonisolated init() {}

  nonisolated static func userPrompts(in items: [ChatItem]) -> [Prompt] {
    // ⌘↑ does this on the main thread for every live chat in the project.
    var prompts: [Prompt] = []
    for item in items.reversed() where item.kind == .user && !item.text.isEmpty {
      prompts.append(Prompt(date: item.date, text: item.text))
      if prompts.count == maxPerThread { break }
    }
    return prompts.reversed()
  }
}

extension AppModel {
  /// The message box in front: a chat's, or a new chat's.
  private enum AttachTarget { case thread(UUID), newChat(Project) }

  /// From model state only, which is what a menu item is updated by.
  private var attachTarget: AttachTarget? {
    if let id = TranscriptCommands.shared.activeThread(self) {
      return threadInfo(for: id).flatMap { takesMessage($0) ? .thread(id) : nil }
    }
    guard !codeHidesPanes else { return nil }  // behind the editor or the terminal
    let empty = config.unifiedByDefault && showingWorkspace && workspace.root == nil
    guard let project = project(newChatProject) ?? (empty ? newThreadTarget : nil),
      !newChatStarting.contains(project.id)
    else { return nil }
    return .newChat(project)
  }

  var canAttachFiles: Bool { attachTarget != nil }

  /// Thread › Attach Files… and ⌘K.
  func attachFiles() {
    var target = attachTarget, window = mainWindow
    if NSApp.keyWindow?.sheetParent != nil {
      // A subagent's sheet takes the files; under any other, nothing does.
      window = NSApp.keyWindow
      target = TranscriptCommands.shared.active(self).flatMap { threadInfo(for: $0.thread) }
        .flatMap { takesMessage($0) ? .thread($0.id) : nil }
    } else if mainWindow?.attachedSheet != nil {
      target = nil
    } else {
      showMainWindow()
    }
    guard let target else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    AttachButton.pick(in: window) { [weak self] files in self?.attach(files, to: target) }
  }

  /// The chat may be gone, or its first message on its way, by the time files are picked and copied.
  private func attach(_ files: [Attachment], to target: AttachTarget) {
    switch target {
    case .thread(let id):
      if let thread = threadInfo(for: id), takesMessage(thread) { return attach(files, to: id) }
    case .newChat(let project):
      if projects.contains(where: { $0.id == project.id }), !newChatStarting.contains(project.id) {
        newChatAttachments[project.id] = AttachmentStaging.merge(newChatAttachments[project.id] ?? [], files)
        newChatTrayRevision += 1
        return
      }
    }
    if !Snapshots.isIsolatedRun { NSSound.beep() }
    Task.detached(priority: .utility) { for file in files { AttachmentStaging.discard(file) } }
  }

  /// Even the same files make a new tray: a check or missing-file notice belonged to the old one.
  func setComposerAttachments(_ tray: [Attachment]?, for id: UUID) {
    guard draftAttachments[id] != tray else { return }
    if let session = existingSession(id) {
      session.cancelComposerFileCheck()
      session.missingComposerFiles = 0
    }
    draftAttachments[id] = tray
  }

  func composerRevision(_ thread: UUID) -> Int {
    (draftRestores[thread] ?? 0) &+ composerPeers.revision(thread)
  }

  /// A file check may finish with a different thread, or no editor, on screen: name the session.
  /// `shown` is the box's own text, when `text` has more added to it.
  func submitComposerDraft(_ text: String, in session: ThreadSession, showing shown: String? = nil) {
    let id = session.thread.id
    guard existingSession(id) === session, session.acceptsSends, !session.returningEdit else { return }
    // The composer is disabled for a missing checkout; this stops a key path that slips past.
    guard !worktreeUnavailable(id), !isSwitchingCheckout(session.thread.cwd) else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    let tray = draftAttachments[id] ?? []
    guard !tray.isEmpty else { return sendComposerDraft(text, attachments: [], in: session, showing: shown ?? text) }
    guard session.composerFileCheck == nil else { return }
    let revision = composerRevision(id), draft = drafts[id], stops = session.stopCount
    session.composerFileCheck = Task { @MainActor [weak self, weak session, probeComposerFiles] in
      let found = await probeComposerFiles(tray)
      // A retry can already own the session's check when a cancelled probe returns.
      guard !Task.isCancelled, let self, let session else { return }
      session.composerFileCheck = nil
      guard existingSession(id) === session, session.acceptsSends, !session.returningEdit,
        !worktreeUnavailable(id), !isSwitchingCheckout(session.thread.cwd),
        session.stopCount == stops, composerRevision(id) == revision, ComposerText.matches(drafts[id], draft),
        draftAttachments[id] == tray
      else { return }
      let missing = found?.filter { !$0 }.count ?? tray.count
      if missing > 0 {
        session.missingComposerFiles = missing
        if !Snapshots.isIsolatedRun { NSSound.beep() }
        return
      }
      sendComposerDraft(text, attachments: tray, in: session, showing: shown ?? text)
    }
  }

  private func sendComposerDraft(
    _ text: String, attachments: [Attachment], in session: ThreadSession, showing shown: String
  ) {
    let id = session.thread.id
    // Include the draft set aside in the outbox write, but keep recall intact if it fails.
    let kept = promptRecall.histories[id]?.draft(afterSending: shown)
    guard let send = prepareSubmission(session, text: text, attachments: attachments, keeping: kept) else {
      session.submissionNotice = Self.submissionSaveFailure
      return
    }
    promptRecall.forget(id)
    drafts[id] = kept
    setComposerAttachments(nil, for: id)
    draftRestores[id, default: 0] += 1
    composerPeers.sent(id)
    session.submissionNotice = nil
    send()
  }

  /// Threads whose prompts another thread's composer may recall: the project's ordinary ones.
  /// Helpers' and subagents' "user" messages were written by Walrus or another agent.
  private func recallSources(in project: UUID) -> [ThreadInfo] {
    threads.filter { $0.projectID == project && !$0.isHidden && !$0.isSubagent }
  }

  /// The prompts ⌘↑ steps through, newest first: the session's own, then recent ones from the
  /// project's other threads. Memory only: live sessions and what `warmPromptRecall` has read.
  func recallablePrompts(for session: ThreadSession) -> [String] {
    let own = session.items.filter { $0.kind == .user }.map(\.text)
    return recallablePrompts(in: session.thread.projectID, own: own, besides: session.thread.id)
  }

  /// A new chat (no `own`) recalls the prompts of all the project's threads.
  func recallablePrompts(in project: UUID, own: [String] = [], besides: UUID? = nil) -> [String] {
    var others: [PromptRecall.Prompt] = []
    for thread in recallSources(in: project) where thread.id != besides {
      if let live = existingSession(thread.id), !live.items.isEmpty {
        others += PromptRecall.userPrompts(in: live.items)
      } else if let cached = promptRecall.prompts[thread.id] {
        others += cached
      }
    }
    others.sort { $0.date > $1.date }
    return PromptHistory.entries(own: own, others: others.prefix(PromptHistory.limit).map(\.text))
  }

  /// Reads the project's unloaded threads for a later ⌘↑. Cheap to repeat on composer focus.
  func warmPromptRecall(in project: UUID) {
    let recall = promptRecall
    if let last = recall.warmed[project], Date().timeIntervalSince(last) < PromptRecall.refreshInterval {
      return
    }
    recall.warmed[project] = Date()
    let ids = recallSources(in: project)
      .filter { existingSession($0.id)?.items.isEmpty ?? true }
      .sorted { $0.updated > $1.updated }
      .prefix(PromptRecall.maxThreads)
      .map(\.id)
    guard !ids.isEmpty else { return }
    let store = self.store
    Task {
      let read = await Task.detached(priority: .utility) { () -> [UUID: [PromptRecall.Prompt]] in
        var out: [UUID: [PromptRecall.Prompt]] = [:]
        for id in ids { out[id] = PromptRecall.userPrompts(in: store.loadTranscript(id)) }
        return out
      }.value
      for (id, prompts) in read { recall.prompts[id] = prompts.isEmpty ? nil : prompts }
    }
  }
}
