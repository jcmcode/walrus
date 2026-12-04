import Foundation

/// A disposable ACP session writes one brief. It has no history, bridge, or store callbacks.
@MainActor
package enum HandoffSummary {
  package struct Failure: LocalizedError {
    let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
  }

  package static func run(
    session: ThreadSession, prompt: String, sourceDirectory: String, timeout: Duration = .seconds(180)
  ) async throws -> String {
    try Task.checkCancellation()
    session.isHandoffSummarizer = true
    session.preferReadOnlyMode = true
    session.autoApproveWalrusTools = false
    session.extraReadRoots = [sourceDirectory]
    session.onNeedsInput = { [weak session] _ in session?.answerPlannerPermission() }

    let (results, continuation) = AsyncThrowingStream<String, Error>.makeStream()
    session.onError = { _, message in continuation.finish(throwing: Failure(message)) }
    session.onTurnEnd = { [weak session] _, reason in
      let brief = session?.latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard reason == "end_turn" else {
        continuation.finish(throwing: Failure("The summarizer stopped before finishing (\(reason ?? "unknown reason"))."))
        return
      }
      guard !brief.isEmpty else {
        continuation.finish(throwing: Failure("The summarizer returned an empty brief."))
        return
      }
      continuation.yield(brief)
      continuation.finish()
    }
    let timer = Task {
      try await Task.sleep(for: timeout)
      continuation.finish(throwing: Failure("The summarizer timed out. Try again or choose another agent."))
    }
    defer {
      timer.cancel()
      continuation.finish()
      session.onTurnEnd = nil
      session.onError = nil
      session.onNeedsInput = nil
      // Quit may follow a completion immediately. Reap the helper while the GUI
      // can still escalate a SIGTERM ignored by the adapter.
      session.terminateNow(grace: 0.1)
    }
    session.send(prompt)
    for try await brief in results {
      try Task.checkCancellation()
      return brief
    }
    throw CancellationError()
  }
}
