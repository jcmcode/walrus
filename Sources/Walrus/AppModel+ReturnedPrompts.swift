import Foundation
import WalrusCore

extension AppModel {
  /// A session handed prompts back (Stop or a crash with follow-ups waiting, or "edit" on a
  /// queued row). They join the thread's draft ahead of whatever is typed there, with their
  /// attachments back in the tray (saved with the draft, so they outlive a relaunch). The draft lives here, so this works for a thread that
  /// isn't on screen; a mounted composer reloads its text when `draftRestores` moves.
  ///
  /// The session host keeps a return, and sends it again to the next window, until it is
  /// told the text was saved. So a prompt whose id was already taken is skipped, and only
  /// ids that are on disk with their draft in full are acknowledged
  /// (`DraftStore.savedReturns`). The merged draft and the ids are written together before
  /// the draft is published here: its own debounced save can then never carry the text
  /// without the ids, which a crash would turn into a second copy.
  func restoreDraft(_ thread: UUID, _ returned: [ReturnedPrompt]) {
    let prompts = returned.filter { p in p.id.map { !draftStore.hasTakenReturn($0) } ?? true }
    defer {
      let saved = draftStore.savedReturns(among: returned.compactMap(\.id))
      if !saved.isEmpty {
        // Forgotten only once the transcript without their bubbles is written (an
        // in-process session hands it over just before this runs). A failed write keeps
        // them: the next load of that transcript drops the bubbles against them.
        existingSession(thread)?.returnsSaved(saved) { [store, draftStore] in
          DispatchQueue.global(qos: .utility).async {
            store.flush()
            if store.transcriptSaved(thread) != false { draftStore.confirmReturns(saved) }
          }
        }
      }
      // Taken now but not on disk with their draft: the bubbles' copy must stay.
      let unsaved = prompts.filter { p in p.id.map { !saved.contains($0) } ?? false }
      if !unsaved.isEmpty { existingSession(thread)?.returnsNotSaved(unsaved) }
    }
    guard !prompts.isEmpty else { return }
    existingSession(thread)?.cancelComposerFileCheck()
    let merged = ReturnedPrompt.mergedDraft(drafts[thread], returning: prompts)
    var next = drafts
    next[thread] = merged.isEmpty ? nil : merged
    // The tray goes into the same write: a receipt saved without the files would have the
    // host forget an attachment-only prompt that no relaunch could bring back.
    let files = prompts.flatMap(\.attachments)
    let tray = files.isEmpty ? draftAttachments[thread] : AttachmentStaging.merge(files, draftAttachments[thread] ?? [])
    draftStore.takeReturns(prompts.compactMap(\.id), thread: thread, into: next, tray: tray)
    drafts = next
    if !files.isEmpty { setComposerAttachments(tray, for: thread) }
    draftRestores[thread, default: 0] += 1
  }

  /// A cached transcript for an in-process session, without bubbles whose prompts a
  /// draft already holds: a crash after the draft was written but before the transcript
  /// left both copies. The cleaned transcript is saved, and then the ids are let go.
  func reconcileReturned(_ thread: UUID, _ items: [ChatItem]) -> [ChatItem] {
    let receipts = draftStore.returnReceipts
    guard let kept = ReturnedPrompt.withoutReturned(items, receipts: receipts) else { return items }
    let found = Set(items.map(\.id)).subtracting(kept.map(\.id)).intersection(receipts)
    store.saveTranscript(thread, kept)
    DispatchQueue.global(qos: .utility).async { [store, draftStore] in
      store.flush()
      // Not written: the receipts are what drops the bubbles again on the next load.
      if store.transcriptSaved(thread) == true { draftStore.confirmReturns(Array(found)) }
    }
    return kept
  }

  /// The composer is about to send `text` and clear itself. A session whose host names
  /// submissions gets the prompt in the outbox first, written together with the composer
  /// already cleared, and the id to send it under. Nil: send it as before (an in-process
  /// session, an older host, or a write that failed).
  func recordSubmission(_ session: ThreadSession, text: String, attachments: [Attachment]) -> String? {
    guard session.namesSubmissions else { return nil }
    let thread = session.thread.id
    var cleared = drafts
    cleared[thread] = nil
    let id = UUID().uuidString
    let entry = DraftStore.Submission(id: id, thread: thread, text: text, attachments: attachments)
    return draftStore.addSubmission(entry, clearing: cleared) ? id : nil
  }

  /// At launch: prompts the last window sent to its session host without seeing them
  /// queued (it died with the send in flight). One whose bubble is in the thread's
  /// transcript reached the host and needs nothing more. Any other goes back to the
  /// composer under its id, so if the host did queue it and hands it back later, that
  /// copy is skipped (`DraftStore.hasTakenReturn`). A thread missing from the index keeps
  /// its entry: the index may just be unreadable (`loadAttachments` prunes deleted ones).
  func resolveSubmissions() {
    let pending = draftStore.submissions
    guard !pending.isEmpty else { return }
    var arrived: [String] = []
    var back: [(thread: UUID, prompts: [ReturnedPrompt])] = []
    for s in pending where threadInfo(for: s.thread) != nil {
      let rows = existingSession(s.thread)?.items ?? store.loadTranscript(s.thread)
      if rows.contains(where: { $0.id == s.id }) {
        arrived.append(s.id)
        continue
      }
      let prompt = ReturnedPrompt(id: s.id, text: s.text, attachments: s.attachments)
      if let i = back.firstIndex(where: { $0.thread == s.thread }) { back[i].prompts.append(prompt) }
      else { back.append((s.thread, [prompt])) }
    }
    draftStore.confirmSubmissions(arrived)
    for (thread, prompts) in back { restoreDraft(thread, prompts) }
  }
}
