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
        existingSession(thread)?.returnsSaved(saved) { [draftStore] in draftStore.confirmReturns(saved) }
      }
    }
    guard !prompts.isEmpty else { return }
    let merged = ReturnedPrompt.mergedDraft(drafts[thread], returning: prompts)
    var next = drafts
    next[thread] = merged.isEmpty ? nil : merged
    // The tray goes into the same write: a receipt saved without the files would have the
    // host forget an attachment-only prompt that no relaunch could bring back.
    let files = prompts.flatMap(\.attachments)
    let tray = files.isEmpty ? draftAttachments[thread] : AttachmentStaging.merge(files, draftAttachments[thread] ?? [])
    draftStore.takeReturns(prompts.compactMap(\.id), thread: thread, into: next, tray: tray)
    drafts = next
    if !files.isEmpty { draftAttachments[thread] = tray }
    draftRestores[thread, default: 0] += 1
  }
}
