import Foundation
import Observation

/// Presentation state travels across the update boundary. Agent objects, request IDs,
/// permission decisions and the actual prompt queue always stay in the session host.
struct SessionPresentation: Codable, Equatable {
  var thread: ThreadInfo
  var status: ThreadStatus
  var permission: PermissionPrompt?
  var error: String?
  var modes, models, commands: [SessionChoice]
  var currentMode, currentModel: String?
  var settings: [SessionSetting]
  var contextUsed, contextSize: Int?
  var connected, installing, modeRestoreFailed: Bool
  var version: String?
  var queued: [String]
  var pid: Int32?

  @MainActor init(_ s: ThreadSession) {
    thread = s.thread
    status = s.status
    permission = s.permission
    error = s.lastError
    modes = s.modes
    models = s.models
    commands = s.commands
    currentMode = s.currentMode
    currentModel = s.currentModel
    settings = s.settings
    contextUsed = s.contextUsed
    contextSize = s.contextSize
    connected = s.isConnected
    installing = s.installingAdapter
    modeRestoreFailed = s.modeRestoreFailed
    version = s.agentVersion
    queued = s.queued
    pid = s.agentPID
  }
}

struct SessionChange: Codable {
  var state: SessionPresentation
  /// Only rows changed since the previous delivery cross the socket while streaming.
  var count: Int
  var edits: [Int: ChatItem]
  var full: Bool

  @MainActor init(_ s: ThreadSession, changedRows: IndexSet?) {
    state = SessionPresentation(s)
    let items = s.items
    count = items.count
    full = changedRows == nil
    edits = [:]
    for i in changedRows ?? IndexSet(integersIn: items.indices) {
      edits[i] = items[i]
    }
  }
}

enum SessionAction: Codable {
  case connect, send(String, [Attachment]), cancel, respond(String, String)
  case mode(String), model(String), setting(String, String), shutdown
  case editThread(ThreadInfo, ThreadInfo)
}

enum SessionNotice: Codable {
  case ended(ThreadInfo, String?, String?), error(ThreadInfo, String), permission(ThreadInfo)

  var threadID: UUID {
    switch self {
    case .ended(let info, _, _), .error(let info, _), .permission(let info): return info.id
    }
  }
}

struct SessionDelivery: Codable {
  var sequence: Int
  var changes: [SessionChange]
  var notices: [SessionNotice]
  var installRequested: Bool?
  /// Only sent on attach. Protocol v1 hosts predating build identity omit it.
  var hostBuild: String?
}

extension JSON {
  /// Encode typed local IPC payloads once, preserving integer precision and arbitrary JSON fields.
  static func packet<T: Encodable>(_ value: T) throws -> JSON {
    .string(try JSONEncoder().encode(value).base64EncodedString())
  }

  func unpack<T: Decodable>(_ type: T.Type) throws -> T {
    guard let string, let data = Data(base64Encoded: string) else {
      throw RPCError(code: RPCError.invalidParams, message: "Invalid session host packet")
    }
    return try JSONDecoder().decode(type, from: data)
  }
}

/// The existing views bind to this ThreadSession just as they do to an in-process session.
@MainActor
final class HostedThreadSession: ThreadSession {
  private var client: SessionHostClient
  @Observable final class RemoteState {
    var queued: [String] = []
    var pid: Int32?
  }
  private let remote = RemoteState()
  override var queued: [String] { remote.queued }
  override var agentPID: Int32? { remote.pid }

  init(thread: ThreadInfo, spec: AgentSpec, cached: [ChatItem], client: SessionHostClient) {
    self.client = client
    super.init(thread: thread, spec: spec, cachedItems: cached)
  }

  /// Views retain this mirror across a host swap. Restore previously live adapters and
  /// leave preloaded transcripts and terminal handoffs dormant until opened again.
  func reconnect(to host: SessionHostClient) {
    client = host
    guard isConnected || isBusy || !queued.isEmpty else { return }
    // These belong to the retired process even if the first action on the new host fails.
    isConnected = false
    installingAdapter = false
    remote.pid = nil
    remote.queued = []
    permission = nil
    perform(spec.enabled && !handedOff && !thread.archived ? .connect : .shutdown)
  }

  private func perform(_ action: SessionAction) {
    do { try client.perform(action, thread: thread) }
    catch {
      status = .error
      lastError = error.localizedDescription
      onError?(thread, error.localizedDescription)
    }
  }

  override func connect() { if !handedOff && !isConnected { perform(.connect) } }
  override func send(_ text: String, attachments: [Attachment]) { perform(.send(text, attachments)) }
  override func cancel() { perform(.cancel) }
  override func respond(promptID: String, optionID: String) { perform(.respond(promptID, optionID)) }
  override func setMode(_ id: String) { perform(.mode(id)) }
  override func setModel(_ id: String) { perform(.model(id)) }
  override func setSetting(_ id: String, value: String) { perform(.setting(id, value)) }
  override func shutdown() { perform(.shutdown) }
  override func updateThread(_ change: (inout ThreadInfo) -> Void) {
    var edited = thread
    change(&edited)
    if edited != thread { perform(.editThread(thread, edited)) }
  }

  func apply(_ change: SessionChange) {
    let s = change.state
    applyHostedRows(change)
    if thread != s.thread { thread = s.thread; onThreadChange?(thread) }
    if status != s.status { status = s.status }
    if permission != s.permission { permission = s.permission }
    if lastError != s.error { lastError = s.error }
    if modes != s.modes { modes = s.modes }
    if models != s.models { models = s.models }
    if commands != s.commands { commands = s.commands }
    if settings != s.settings { settings = s.settings }
    if currentMode != s.currentMode { currentMode = s.currentMode }
    if currentModel != s.currentModel { currentModel = s.currentModel }
    if contextUsed != s.contextUsed { contextUsed = s.contextUsed }
    if contextSize != s.contextSize { contextSize = s.contextSize }
    if isConnected != s.connected { isConnected = s.connected }
    if installingAdapter != s.installing { installingAdapter = s.installing }
    if modeRestoreFailed != s.modeRestoreFailed { modeRestoreFailed = s.modeRestoreFailed }
    if agentVersion != s.version { agentVersion = s.version }
    if remote.queued != s.queued { remote.queued = s.queued }
    if remote.pid != s.pid { remote.pid = s.pid }
  }
}
