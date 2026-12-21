import Foundation
import Observation
import WalrusCore

/// One pending "switch this thread to another agent" confirmation. The preview is built off
/// the main thread from the same rows the session will hand over, so the user sees what the
/// new agent will be told before anything changes.
@Observable @MainActor
final class AgentSwitchRequest: Identifiable {
  let id = UUID()
  let threadID: UUID
  let from: String
  var to: String
  var preview: AgentHandoff.Context?
  var previewLoaded = false
  var error: String?
  @ObservationIgnored var previewTask: Task<Void, Never>?

  init(threadID: UUID, from: String, to: String) {
    self.threadID = threadID
    self.from = from
    self.to = to
  }
}

extension AppModel {
  /// A visible thread whose session can change agents now, with somewhere to switch to.
  func canSwitchAgent(_ thread: ThreadInfo) -> Bool {
    guard !thread.isHidden, !thread.isSubagent, thread.terminalHandoff != true, !thread.archived,
      availableAgents.contains(where: { $0.id != thread.agent })
    else { return false }
    // An unopened thread has no session yet; opening it for the switch is fine.
    return existingSession(thread.id)?.canSwitchAgent ?? (sessionHost?.supports(.agentSwitch) ?? true)
  }

  /// Why the switch is unavailable right now, for a disabled control's tooltip.
  func agentSwitchBlocker(_ thread: ThreadInfo) -> String? {
    if canSwitchAgent(thread) { return nil }
    if thread.terminalHandoff == true { return "Switch back to Chat to change agents." }
    if thread.isSubagent { return "A subagent keeps the agent it was started with." }
    if !availableAgents.contains(where: { $0.id != thread.agent }) { return "No other agent is turned on and installed." }
    if let s = existingSession(thread.id), s.status == .working || s.status == .needsInput || s.hasPendingPrompts {
      return "Wait for the current turn and queued messages to finish."
    }
    return "This Walrus session host can’t switch agents. Restart Walrus after updating."
  }

  func requestAgentSwitch(_ thread: ThreadInfo, to agent: String) {
    guard agentSwitchRequest == nil, agent != thread.agent, canSwitchAgent(thread) else { return }
    let request = AgentSwitchRequest(threadID: thread.id, from: thread.agent, to: agent)
    agentSwitchRequest = request
    refreshAgentSwitchPreview(request)
  }

  /// Opens the sheet with the first other agent selected (palette and menu entry points).
  func openAgentSwitch(_ thread: ThreadInfo) {
    let fallback = availableAgents.first { $0.id != thread.agent && $0.id == lastAgent }
      ?? availableAgents.first { $0.id != thread.agent }
    guard let fallback else { return }
    requestAgentSwitch(thread, to: fallback.id)
  }

  func refreshAgentSwitchPreview(_ request: AgentSwitchRequest) {
    request.previewTask?.cancel()
    guard let thread = threadInfo(for: request.threadID) else { return }
    request.previewLoaded = false
    let live = (existingSession(thread.id)?.items).flatMap { $0.isEmpty ? nil : $0 }
    let store = self.store
    // The session hands over the rows before its newest switch marker; a pending switch's
    // preview runs up to that one too, as the next prompt would.
    let marker = thread.pendingAgentHandoff
    let fromName = agentName(request.from)
    let toName = agentName(request.to)
    request.previewTask = Task {
      let context = await Task.detached(priority: .userInitiated) { () -> AgentHandoff.Context? in
        let all = (try? live ?? store.loadTranscriptIfPresent(thread.id)) ?? []
        let rows = marker.flatMap { id in all.firstIndex { $0.id == id } }.map { Array(all[..<$0]) } ?? all
        let first = marker.flatMap { id in all.first { $0.id == id }?.agentSwitch?.fromName }
        return AgentHandoff.context(items: rows, thread: thread, from: first ?? fromName, to: toName)
      }.value
      guard !Task.isCancelled, agentSwitchRequest === request else { return }
      request.preview = context
      request.previewLoaded = true
    }
  }

  func dismissAgentSwitch() {
    agentSwitchRequest?.previewTask?.cancel()
    agentSwitchRequest = nil
  }

  func confirmAgentSwitch(_ request: AgentSwitchRequest) {
    guard agentSwitchRequest === request else { return }
    guard let thread = threadInfo(for: request.threadID) else {
      request.error = "The thread is no longer available."
      return
    }
    guard let spec = availableAgents.first(where: { $0.id == request.to }), spec.enabled else {
      request.error = "\(agentName(request.to)) is turned off or isn’t installed."
      return
    }
    let session = existingSession(thread.id) ?? session(for: thread)
    guard session.canSwitchAgent, session.switchAgent(to: spec) else {
      request.error = agentSwitchBlocker(thread) ?? "The thread can’t switch agents right now."
      return
    }
    lastAgent = spec.id
    dismissAgentSwitch()
  }
}
