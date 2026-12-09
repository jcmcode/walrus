import Foundation
import WalrusCore

extension AppModel {
  /// A session handed prompts back (Stop or a crash with follow-ups waiting, or "edit" on a
  /// queued row). They join the thread's draft ahead of whatever is typed there, with their
  /// attachments back in the tray. The draft lives here, so this works for a thread that
  /// isn't on screen; a mounted composer reloads its text when `draftRestores` moves.
  func restoreDraft(_ thread: UUID, _ prompts: [ReturnedPrompt]) {
    guard !prompts.isEmpty else { return }
    let merged = ReturnedPrompt.mergedDraft(drafts[thread], returning: prompts)
    drafts[thread] = merged.isEmpty ? nil : merged
    let files = prompts.flatMap(\.attachments)
    if !files.isEmpty {
      draftAttachments[thread] = AttachmentStaging.merge(files, draftAttachments[thread] ?? [])
    }
    draftRestores[thread, default: 0] += 1
  }
}
