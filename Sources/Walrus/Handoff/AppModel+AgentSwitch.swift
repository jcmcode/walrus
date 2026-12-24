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
  /// Changing a thread's agent belongs to unified chats (one chat, any agent underneath);
  /// agent sessions keep the agent they started with.
  func offersAgentSwitching(_ thread: ThreadInfo) -> Bool { isUnified(thread) }

  /// The agents `thread` could continue on, its own included: those on the machine it runs on.
  func switchChoices(_ thread: ThreadInfo) -> [AgentSpec] { availableAgents(for: thread) }

  /// A visible thread whose session can change agents now, with somewhere to switch to.
  func canSwitchAgent(_ thread: ThreadInfo) -> Bool {
    guard offersAgentSwitching(thread), !thread.isHidden, !thread.isSubagent, thread.terminalHandoff != true, !thread.archived,
      switchChoices(thread).contains(where: { $0.id != thread.agent })
    else { return false }
    // An unopened thread has no session yet; opening it for the switch is fine.
    return existingSession(thread.id)?.canSwitchAgent ?? (sessionHost?.supports(.agentSwitch) ?? true)
  }

  /// Why the switch is unavailable right now, for a disabled control's tooltip.
  func agentSwitchBlocker(_ thread: ThreadInfo) -> String? {
    if canSwitchAgent(thread) { return nil }
    if thread.isSubagent { return "A subagent keeps the agent it was started with." }
    if existingSession(thread.id)?.isSwitchingAgent == true { return "Switching agents…" }
    if !offersAgentSwitching(thread) { return "Make this a unified chat (Thread › Unified Chat) to switch agents." }
    if thread.archived { return "Restore this thread to switch agents." }
    if thread.isHidden { return "This helper session keeps its agent." }
    if thread.terminalHandoff == true { return "Switch back to Chat to change agents." }
    if !switchChoices(thread).contains(where: { $0.id != thread.agent }) { return "No other agent is turned on and installed." }
    if let s = existingSession(thread.id), s.status == .working || s.status == .needsInput || s.hasPendingPrompts {
      return "Stop or finish the current turn and queued messages to switch agents."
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
    let others = switchChoices(thread).filter { $0.id != thread.agent }
    let fallback = others.first { $0.id == lastAgent } ?? others.first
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
    // As the session writes it: the folder on the device, not its anchor here.
    var described = thread
    described.cwd = folder(of: thread)
    request.previewTask = Task {
      let context = await Task.detached(priority: .userInitiated) { [described] () -> AgentHandoff.Context? in
        let all = (try? live ?? store.loadTranscriptIfPresent(thread.id)) ?? []
        let rows = marker.flatMap { id in all.firstIndex { $0.id == id } }.map { Array(all[..<$0]) } ?? all
        let first = marker.flatMap { id in all.first { $0.id == id }?.agentSwitch?.fromName }
        return AgentHandoff.context(items: rows, thread: described, from: first ?? fromName, to: toName)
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
    if let error = switchAgent(thread, to: request.to, model: nil) {
      request.error = error
      return
    }
    dismissAgentSwitch()
  }

  /// Continue `thread` on `agent` now, then pick `model` (nil: the agent's default). The
  /// transcript's switch row says what the new agent gets; the unified chat's model menu
  /// calls this directly, without the sheet. Returns why it didn't switch, or nil.
  @discardableResult
  func switchAgent(_ thread: ThreadInfo, to agent: String, model: String?) -> String? {
    guard let spec = switchChoices(thread).first(where: { $0.id == agent }), spec.enabled else {
      return "\(agentName(agent)) is turned off or isn’t installed."
    }
    guard canSwitchAgent(thread) else { return agentSwitchBlocker(thread) ?? "The thread can’t switch agents right now." }
    let session = existingSession(thread.id) ?? session(for: thread)
    // One call: a session host sends the model only after it has made the switch.
    guard session.canSwitchAgent, session.switchAgent(to: spec, thenModel: model) else {
      return agentSwitchBlocker(thread) ?? "The thread can’t switch agents right now."
    }
    lastAgent = spec.id
    return nil
  }
}
