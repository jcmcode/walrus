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
  /// Of composers that went off screen with a draft set aside, per thread (or project, for a new
  /// chat). Memory only: after a quit, the text that was in the box is the draft.
  var histories: [UUID: PromptHistory] = [:]

  /// Threads read per project, most recently updated first.
  nonisolated static let maxThreads = 12
  /// Prompts kept per thread.
  nonisolated static let maxPerThread = 30
  /// A focus change within this window reuses what was read.
  static let refreshInterval: TimeInterval = 60

  nonisolated init() {}

  nonisolated static func userPrompts(in items: [ChatItem]) -> [Prompt] {
    items.filter { $0.kind == .user && !$0.text.isEmpty }.suffix(maxPerThread).map { Prompt(date: $0.date, text: $0.text) }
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
    let empty = config.unifiedByDefault && showingWorkspace && workspace.root == nil
    guard let project = project(newChatProject) ?? (empty ? newThreadTarget : nil),
      !newChatStarting.contains(project.id)
    else { return nil }
    return .newChat(project)
  }

  var canAttachFiles: Bool { attachTarget != nil }

  /// Thread › Attach Files… and ⌘K.
  func attachFiles() {
    var target = attachTarget
    if NSApp.keyWindow?.sheetParent != nil {
      // A subagent's sheet takes the files; under any other, nothing does.
      target = TranscriptCommands.shared.active(self).map { .thread($0.thread) }
    } else if mainWindow?.attachedSheet != nil {
      target = nil
    } else {
      showMainWindow()
    }
    guard let target else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    AttachButton.pick { [weak self] files in
      switch target {
      case .thread(let id): self?.attach(files, to: id)
      case .newChat(let project): self?.newChatPicks = NewChatPicks(project: project.id, files: files)
      }
    }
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
  /// `kept` is the draft a recalled prompt had set aside (`PromptHistory.aside`). It is the draft
  /// again once `text` is sent.
  func submitComposerDraft(_ text: String, in session: ThreadSession, keeping kept: String? = nil) {
    let id = session.thread.id
    guard existingSession(id) === session, session.acceptsSends, !session.returningEdit else { return }
    // The composer is disabled for a missing checkout; this stops a key path that slips past.
    guard !worktreeUnavailable(id), !isSwitchingCheckout(session.thread.cwd) else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    let tray = draftAttachments[id] ?? []
    guard !tray.isEmpty else { return sendComposerDraft(text, attachments: [], in: session, keeping: kept) }
    guard session.composerFileCheck == nil else { return }
    let revision = composerRevision(id), draft = drafts[id], stops = session.stopCount
    session.composerFileCheck = Task { @MainActor [weak self, weak session, probeComposerFiles] in
      let found = await probeComposerFiles(tray)
      // A retry can already own the session's check when a cancelled probe returns.
      guard !Task.isCancelled, let self, let session else { return }
      session.composerFileCheck = nil
      guard existingSession(id) === session, session.acceptsSends, !session.returningEdit,
        !worktreeUnavailable(id), !isSwitchingCheckout(session.thread.cwd),
        session.stopCount == stops, composerRevision(id) == revision, drafts[id] == draft,
        draftAttachments[id] == tray
      else { return }
      let missing = found?.filter { !$0 }.count ?? tray.count
      if missing > 0 {
        session.missingComposerFiles = missing
        if !Snapshots.isIsolatedRun { NSSound.beep() }
        return
      }
      sendComposerDraft(text, attachments: tray, in: session, keeping: kept)
    }
  }

  private func sendComposerDraft(
    _ text: String, attachments: [Attachment], in session: ThreadSession, keeping kept: String?
  ) {
    let id = session.thread.id
    // The host's outbox gets the prompt and the cleared draft in one write.
    let submission = recordSubmission(session, text: text, attachments: attachments, keeping: kept)
    drafts[id] = kept
    setComposerAttachments(nil, for: id)
    draftRestores[id, default: 0] += 1
    session.submissionNotice = nil
    if let submission {
      session.send(text, attachments: attachments, submission: submission)
    } else {
      session.send(text, attachments: attachments)
    }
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
