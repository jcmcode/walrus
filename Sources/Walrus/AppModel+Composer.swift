import AppKit
import WalrusCore

/// User prompts of threads that have no live session, read from their cached
/// transcripts off the main thread so the composer's history (⌘↑) can offer them
/// without any disk I/O on a keypress.
@MainActor
final class PromptRecall {
  struct Prompt: Sendable {
    var date: Date
    var text: String
  }

  /// Newest prompts last, per thread.
  var prompts: [UUID: [Prompt]] = [:]
  /// When each project's threads were last read.
  var warmed: [UUID: Date] = [:]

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
  /// Even removing a file and putting it back is a new tray. The previous check and
  /// any missing-file notice belonged to the one the user submitted.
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

  /// Return commits to this session and the draft the editor showed. A file check may
  /// finish with a different thread on screen, or with no editor mounted at all.
  func submitComposerDraft(_ text: String, in session: ThreadSession) {
    let id = session.thread.id
    guard existingSession(id) === session, session.acceptsSends, !session.returningEdit else { return }
    // Nothing goes into a checkout that is missing or on its way out: the composer is
    // disabled then, and a key path that slips past it stops here.
    guard !worktreeUnavailable(id), !isSwitchingCheckout(session.thread.cwd) else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    let tray = draftAttachments[id] ?? []
    guard !tray.isEmpty else { return sendComposerDraft(text, attachments: [], in: session) }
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
      sendComposerDraft(text, attachments: tray, in: session)
    }
  }

  private func sendComposerDraft(_ text: String, attachments: [Attachment], in session: ThreadSession) {
    let id = session.thread.id
    // The host's outbox gets the prompt and the cleared draft in one write.
    let submission = recordSubmission(session, text: text, attachments: attachments)
    drafts[id] = nil
    setComposerAttachments(nil, for: id)
    draftRestores[id, default: 0] += 1
    session.submissionNotice = nil
    if let submission {
      session.send(text, attachments: attachments, submission: submission)
    } else {
      session.send(text, attachments: attachments)
    }
  }

  /// Threads whose prompts another thread's composer may recall: the same project's
  /// ordinary threads. Helpers (Ramble planners, Status) and subagents are left out,
  /// because their "user" messages were written by Walrus or by another agent.
  private func recallSources(for thread: ThreadInfo) -> [ThreadInfo] {
    threads.filter {
      $0.projectID == thread.projectID && $0.id != thread.id && !$0.isHidden && !$0.isSubagent
    }
  }

  /// The prompts ⌘↑ steps through in `session`'s composer, newest first: its own, then
  /// recent ones from the project's other threads. Memory only: live sessions' items,
  /// and whatever `warmPromptRecall` has read.
  func recallablePrompts(for session: ThreadSession) -> [String] {
    let own = session.items.filter { $0.kind == .user }.map(\.text)
    var others: [PromptRecall.Prompt] = []
    for thread in recallSources(for: session.thread) {
      if let live = existingSession(thread.id), !live.items.isEmpty {
        others += PromptRecall.userPrompts(in: live.items)
      } else if let cached = promptRecall.prompts[thread.id] {
        others += cached
      }
    }
    others.sort { $0.date > $1.date }
    return PromptHistory.entries(own: own, others: others.prefix(PromptHistory.limit).map(\.text))
  }

  /// Read the recent prompts of the project's threads that aren't loaded, so a later ⌘↑
  /// can offer them. Called when a composer takes focus; cheap to call often.
  func warmPromptRecall(for thread: ThreadInfo) {
    let recall = promptRecall
    if let last = recall.warmed[thread.projectID], Date().timeIntervalSince(last) < PromptRecall.refreshInterval {
      return
    }
    recall.warmed[thread.projectID] = Date()
    let ids = recallSources(for: thread)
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
