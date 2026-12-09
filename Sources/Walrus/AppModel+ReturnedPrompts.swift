import Foundation
import WalrusCore

extension AppModel {
  /// A session handed prompts back (Stop or a crash with follow-ups waiting, or "edit" on a
  /// queued row). They join the thread's draft ahead of whatever is typed there, with their
  /// attachments back in the tray. The draft lives here, so this works for a thread that
  /// isn't on screen; a mounted composer reloads its text when `draftRestores` moves.
  ///
  /// The session host sends a return again until it hears it was saved, and it is told so
  /// as soon as this returns. So a prompt whose id was already taken is skipped, and the
  /// merged draft is on disk with those ids before this returns (`DraftStore.takeReturns`).
  func restoreDraft(_ thread: UUID, _ returned: [ReturnedPrompt]) {
    let prompts = returned.filter { p in p.id.map { !draftStore.hasTakenReturn($0) } ?? true }
    guard !prompts.isEmpty else { return }
    defer { draftStore.takeReturns(prompts.compactMap(\.id), into: drafts) }
    let merged = ReturnedPrompt.mergedDraft(drafts[thread], returning: prompts)
    drafts[thread] = merged.isEmpty ? nil : merged
    let files = prompts.flatMap(\.attachments)
    if !files.isEmpty {
      draftAttachments[thread] = AttachmentStaging.merge(files, draftAttachments[thread] ?? [])
    }
    draftRestores[thread, default: 0] += 1
  }
}
