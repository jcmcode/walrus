import AppKit
import UniformTypeIdentifiers
import WalrusCore

/// Copy / export a thread as Markdown (`TranscriptMarkdown`).
extension AppModel {
  /// The thread's conversation as Markdown, or nil when it has none yet.
  ///
  /// A thread that isn't open has no session, and one is not started for this: its
  /// transcript is read from the `threads/<id>.json` cache. Reading and rendering a long
  /// conversation both happen off the main thread.
  func transcriptMarkdown(for thread: ThreadInfo) async -> String? {
    let live = existingSession(thread.id)?.items ?? []
    let store = self.store
    let agent = agentName(thread.agent)
    return await Task.detached(priority: .userInitiated) {
      let items = live.isEmpty ? store.loadTranscript(thread.id) : live
      guard !items.isEmpty else { return nil }
      return TranscriptMarkdown.render(items: items, title: thread.title, agent: agent, date: thread.created)
    }.value
  }

  func copyTranscript(_ thread: ThreadInfo) {
    Task {
      guard let markdown = await transcriptMarkdown(for: thread) else { return emptyTranscript(thread) }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(markdown, forType: .string)
    }
  }

  func exportTranscript(_ thread: ThreadInfo) {
    Task {
      guard let markdown = await transcriptMarkdown(for: thread) else { return emptyTranscript(thread) }
      // An isolated run has nobody to answer a save panel.
      guard !Snapshots.isIsolatedRun else { return }
      let panel = NSSavePanel()
      panel.title = "Export Transcript"
      panel.nameFieldStringValue = TranscriptMarkdown.fileName(title: thread.title)
      if let type = UTType(filenameExtension: "md") { panel.allowedContentTypes = [type] }
      panel.canCreateDirectories = true
      guard panel.runModal() == .OK, let url = panel.url else { return }
      do {
        try markdown.write(to: url, atomically: true, encoding: .utf8)
      } catch {
        let alert = NSAlert()
        alert.messageText = "Couldn't export the transcript"
        alert.informativeText = error.localizedDescription
        alert.runModal()
      }
    }
  }

  private func emptyTranscript(_ thread: ThreadInfo) {
    guard !Snapshots.isIsolatedRun else { return }
    let alert = NSAlert()
    alert.messageText = "Nothing to export"
    alert.informativeText = "“\(thread.title)” has no messages yet."
    alert.runModal()
  }
}
