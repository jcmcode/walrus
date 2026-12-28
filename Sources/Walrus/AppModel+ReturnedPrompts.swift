import Foundation
import WalrusCore

extension AppModel {
  /// A session handed prompts back (Stop or a crash with follow-ups waiting, or "edit" on a queued
  /// row). They join the draft ahead of what is typed there, with their attachments. A mounted
  /// composer reloads when `draftRestores` moves.
  ///
  /// The session host resends a return to the next window until told the text was saved, so an id
  /// already taken is skipped, and only ids on disk with their full draft are acknowledged. The
  /// merged draft and the ids are written together before the draft is published here: its
  /// debounced save can then never carry the text without the ids, which a crash would turn into a
  /// second copy.
  func restoreDraft(_ thread: UUID, _ returned: [ReturnedPrompt]) {
    let prompts = returned.filter { p in p.id.map { !draftStore.hasTakenReturn($0) } ?? true }
    defer {
      let saved = draftStore.savedReturns(among: returned.compactMap(\.id))
      if !saved.isEmpty {
        // Forgotten only once the transcript without their bubbles is written. After a failed write
        // they stay, and the next load drops the bubbles against them.
        existingSession(thread)?.returnsSaved(saved) { [store, draftStore] in
          DispatchQueue.global(qos: .utility).async {
            store.flush()
            if store.transcriptSaved(thread) != false { draftStore.confirmReturns(saved) }
          }
        }
      }
      // Taken but not on disk with their draft: the bubbles' copy must stay.
      let unsaved = prompts.filter { p in p.id.map { !saved.contains($0) } ?? false }
      if !unsaved.isEmpty { existingSession(thread)?.returnsNotSaved(unsaved) }
    }
    guard !prompts.isEmpty else { return }
    existingSession(thread)?.cancelComposerFileCheck()
    let merged = ReturnedPrompt.mergedDraft(drafts[thread], returning: prompts)
    var next = drafts
    next[thread] = merged.isEmpty ? nil : merged
    // In the same write: otherwise the host could forget an attachment-only prompt for good.
    let files = prompts.flatMap(\.attachments)
    let tray = files.isEmpty ? draftAttachments[thread] : AttachmentStaging.merge(files, draftAttachments[thread] ?? [])
    draftStore.takeReturns(prompts.compactMap(\.id), thread: thread, into: next, tray: tray)
    drafts = next
    promptRecall.rewritten(thread, to: merged)
    if !files.isEmpty { setComposerAttachments(tray, for: thread) }
    draftRestores[thread, default: 0] += 1
  }

  /// A cached transcript without bubbles whose prompts a draft already holds (a crash between the
  /// two writes leaves both). The cleaned transcript is saved before the ids are let go.
  func reconcileReturned(_ thread: UUID, _ items: [ChatItem]) -> [ChatItem] {
    let receipts = draftStore.returnReceipts
    guard let kept = ReturnedPrompt.withoutReturned(items, receipts: receipts) else { return items }
    let found = Set(items.map(\.id)).subtracting(kept.map(\.id)).intersection(receipts)
    store.saveTranscript(thread, kept)
    DispatchQueue.global(qos: .utility).async { [store, draftStore] in
      store.flush()
      // If not written, the receipts drop the bubbles again on the next load.
      if store.transcriptSaved(thread) == true { draftStore.confirmReturns(Array(found)) }
    }
    return kept
  }

  /// The composer is about to send `text` and clear itself. The prompt goes in the outbox in one
  /// write with the cleared composer; returns the id to send it under. Nil: send without one (an
  /// in-process session, an older host, or a failed write).
  func recordSubmission(_ session: ThreadSession, text: String, attachments: [Attachment], keeping kept: String? = nil) -> String? {
    guard session.namesSubmissions else { return nil }
    let thread = session.thread.id
    var cleared = drafts
    cleared[thread] = kept
    let id = UUID().uuidString
    let entry = DraftStore.Submission(id: id, thread: thread, text: text, attachments: attachments)
    return draftStore.addSubmission(entry, clearing: cleared) ? id : nil
  }

  /// At launch: prompts the last window sent to its host without seeing them queued. One whose
  /// bubble is in the transcript reached the host. Any other goes back to the composer under its
  /// id, so if the host did queue it and hands it back later, that copy is skipped
  /// (`DraftStore.hasTakenReturn`). A thread missing from the index keeps its entry: the index may
  /// just be unreadable (`loadAttachments` prunes deleted ones).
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
