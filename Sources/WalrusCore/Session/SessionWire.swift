import Foundation

/// Test access to the internal wire types, to check that messages decode on both sides of the
/// socket whichever is the older build.
package enum SessionWire {
  /// The fields protocol v1 knows. Newer messages must still decode into them, and they must still
  /// decode here.
  private struct LegacyPresentation: Codable {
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
  }

  private struct LegacyChange: Codable {
    var state: LegacyPresentation
    var count: Int
    var edits: [Int: LegacyItem]
    var full: Bool
  }

  private struct LegacyItem: Codable {
    var id: String
    var kind: ChatItem.Kind
    var text: String
    var tool: ToolInfo?
    var plan: [PlanEntry]?
    var date: Date
    var attachments: [Attachment]?
  }

  private enum LegacyAction: Codable {
    case connect, send(String, [Attachment]), cancel, respond(String, String)
    case mode(String), model(String), setting(String, String), shutdown
    case editThread(ThreadInfo, ThreadInfo)
  }

  private struct LegacyDelivery: Codable {
    var sequence: Int
    var changes: [LegacyChange]
    var notices: [SessionNotice]
    var installRequested: Bool?
    var hostBuild: String?
  }

  package struct Decoded: Equatable {
    package var queued: [String]
    package var queuedIDs: [String]?
    package var retryItemID: String?
    package var turnStarted: Date?
    package var worked: [TimeInterval?]
    package var features: [String]?
    package var returned: [[String]]
    package var returnedIDs: [String?] = []
    package var submissionRefusal: String?
  }

  /// Carries the optional fields an older window must be able to ignore.
  @MainActor package static func delivery(_ session: ThreadSession, returned: [ReturnedPrompt],
    changedRows: IndexSet? = nil, submissionRefusal: String? = nil) throws -> Data {
    let back = returned.isEmpty ? nil : [PromptReturn(thread: session.thread, prompts: returned)]
    return try JSONEncoder().encode(SessionDelivery(sequence: 1, changes: [SessionChange(session, changedRows: changedRows)],
      notices: [], installRequested: nil, hostBuild: "1", features: SessionHostFeature.all, returned: back,
      submissionRefusal: submissionRefusal))
  }

  /// The same delivery as an older host would have written it.
  package static func legacyDelivery(_ current: Data) throws -> Data {
    try JSONEncoder().encode(try JSONDecoder().decode(LegacyDelivery.self, from: current))
  }

  /// The host's end of a window that lists `subagentPatches`: numbered deliveries of what
  /// `session` reports as edited.
  @MainActor package final class PatchingHost {
    private let session: ThreadSession
    private var edits: RowEdits?
    private var sent = SentSubagents()
    private var sequence = 0
    package init(_ session: ThreadSession) {
      self.session = session
      session.onRowEdits = { [weak self] in
        if let new = $0 { self?.edits?.formUnion(new) } else { self?.edits = nil }
      }
    }

    package func delivery(full: Bool = false) throws -> Data {
      sequence += 1
      if full { edits = nil }
      var change = SessionChange(session, changedRows: edits?.all)
      sent.pack(&change, edits, sequence: sequence)
      edits = RowEdits()
      return try JSONEncoder().encode(SessionDelivery(sequence: sequence, changes: [change], notices: []))
    }
  }

  package static func patchedRows(_ data: Data) throws -> Int {
    try JSONDecoder().decode(SessionDelivery.self, from: data).changes.reduce(0) { $0 + ($1.patches?.count ?? 0) }
  }

  /// Replay a recorded presentation, possibly from an older build, against a mirror. False when the
  /// mirror needs every row again.
  @discardableResult
  @MainActor package static func replay(_ data: Data, to mirror: ThreadSession) throws -> Bool {
    let delivery = try JSONDecoder().decode(SessionDelivery.self, from: data)
    guard let mirror = mirror as? HostedThreadSession,
      let change = delivery.changes.first(where: { $0.state.thread.id == mirror.thread.id })
    else { throw RPCError.invalid("Missing mirror or session change") }
    return mirror.apply(change, sequence: delivery.sequence)
  }

  package static func decode(_ data: Data) throws -> Decoded {
    let d = try JSONDecoder().decode(SessionDelivery.self, from: data)
    guard let change = d.changes.first else { throw RPCError.invalid("empty") }
    let s = change.state
    return Decoded(queued: s.queued, queuedIDs: s.queuedIDs, retryItemID: s.retryItemID,
      turnStarted: s.turnStarted, worked: (0..<change.count).map { change.edits[$0]?.worked },
      features: d.features, returned: (d.returned ?? []).map { $0.prompts.map(\.text) },
      returnedIDs: (d.returned ?? []).flatMap { $0.prompts.map(\.id) }, submissionRefusal: d.submissionRefusal)
  }

  /// What an older window sees of the queue in `data`, which it must be able to read.
  package static func legacyQueue(_ data: Data) throws -> [String] {
    try JSONDecoder().decode(LegacyDelivery.self, from: data).changes.first?.state.queued ?? []
  }

  /// Every action an older window can send, encoded by its own enum.
  package static func legacyActions(thread: ThreadInfo) throws -> [Data] {
    let all: [LegacyAction] = [.connect, .send("hi", [Attachment(kind: .file, path: "/tmp/a.txt")]), .cancel,
      .respond("1", "allow"), .mode("auto"), .model("big"), .setting("effort", "high"), .shutdown,
      .editThread(thread, thread)]
    return try all.map { try JSONEncoder().encode($0) }
  }

  package static func retryAction(_ errorID: String? = "e1") throws -> Data {
    try JSONEncoder().encode(SessionAction.retry(errorID))
  }

  /// Retry as a window showing `errorID` would, so a test can play a click that arrives after the
  /// failed prompt changed.
  @MainActor package static func retry(_ client: SessionHostClient, thread: ThreadInfo, errorID: String?) {
    client.perform(.retry(errorID), thread: thread, failed: { _ in })
  }

  /// The error id the host reads from a retry action; nil when it carries none.
  package static func retryErrorID(_ action: Data) throws -> String? {
    guard case .retry(let id) = try JSONDecoder().decode(SessionAction.self, from: action) else {
      throw RPCError.invalid("not a retry")
    }
    return id
  }
  package static func unqueueAction() throws -> Data { try JSONEncoder().encode(SessionAction.unqueue("q1", true)) }
  package static func steerAction() throws -> Data { try JSONEncoder().encode(SessionAction.steer("q1")) }
  package static func switchAgentAction() throws -> Data { try JSONEncoder().encode(SessionAction.switchAgent("codex")) }

  package static func decodes(_ action: Data) -> Bool {
    (try? JSONDecoder().decode(SessionAction.self, from: action)) != nil
  }

  /// Whether an older host decodes it. It can't decode the new ones, hence the feature list.
  package static func legacyDecodes(_ action: Data) -> Bool {
    (try? JSONDecoder().decode(LegacyAction.self, from: action)) != nil
  }
}
