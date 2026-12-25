import AppKit
import UniformTypeIdentifiers
import WalrusCore

extension AppModel {
  /// Nil without a session or before the host's first delivery: read the cached transcript then.
  func liveItems(_ thread: UUID) -> [ChatItem]? {
    existingSession(thread).flatMap { $0.items.isEmpty ? nil : $0.items }
  }

  /// Nil when it has none yet. Never starts a session.
  func transcriptMarkdown(for thread: ThreadInfo) async -> String? {
    let live = liveItems(thread.id)
    let store = self.store
    let agent = agentName(thread.agent)
    return await Task.detached(priority: .userInitiated) {
      let items = live ?? store.loadTranscript(thread.id)
      guard !items.isEmpty else { return nil }
      return TranscriptMarkdown.render(items: items, title: thread.title, agent: agent, date: thread.created)
    }.value
  }

  func copyTranscript(_ thread: ThreadInfo) {
    Task {
      guard let markdown = await transcriptMarkdown(for: thread) else { return emptyTranscript(thread) }
      NSPasteboard.copyText(markdown)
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
        NSAlert("Couldn't export the transcript", error.localizedDescription).runModal()
      }
    }
  }

  private func emptyTranscript(_ thread: ThreadInfo) {
    guard !Snapshots.isIsolatedRun else { return }
    NSAlert("Nothing to export", "“\(thread.title)” has no messages yet.").runModal()
  }
}
