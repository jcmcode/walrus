import Foundation
import WalrusCore

func statusLifecycle2Tests(_ t: T) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let store = makeStore(in: root)
  let workDir = root.appendingPathComponent("status")
  let user = ThreadInfo(projectID: UUID(), agent: "example", cwd: root.appendingPathComponent("project").path)
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()

  // Reproduce the damaged on-disk flag that used to authorize deletion on quit.
  var entry = try JSONSerialization.jsonObject(with: encoder.encode(user)) as! [String: Any]
  entry["isStatusAgent"] = ["damaged": true]
  let damaged = try decoder.decode(ThreadInfo.self, from: JSONSerialization.data(withJSONObject: entry))
  t.eq(damaged.isStatusAgent, true)
  t.expect(!damaged.isStatusHelper(in: workDir, trackedID: UUID()))
  var helper = ThreadInfo(projectID: user.projectID, agent: "example", cwd: workDir.path)
  t.expect(!helper.isStatusHelper(in: workDir))
  helper.isStatusAgent = true
  t.expect(helper.isStatusHelper(in: workDir))
  helper.cwd += "-other"
  t.expect(!helper.isStatusHelper(in: workDir))
  t.expect(helper.isStatusHelper(in: workDir, trackedID: helper.id))

  t.eq(try store.loadTranscriptIfPresent(user.id), nil)
  store.saveTranscript(user.id, [])
  store.flush()
  t.eq(try store.loadTranscriptIfPresent(user.id), [])
  store.saveTranscript(user.id, [ChatItem(kind: .assistant, text: "Ready")])
  store.flush()
  t.eq(try store.loadTranscriptIfPresent(user.id)?.first?.text, "Ready")
  let file = store.threadsDir.appendingPathComponent("\(user.id.uuidString).json")
  try Data("{".utf8).write(to: file)
  do {
    _ = try store.loadTranscriptIfPresent(user.id)
    t.fail("Expected an unreadable cache to throw")
  } catch is DecodingError {}
  t.eq(store.loadTranscript(user.id), [])

  encoder.dateEncodingStrategy = .iso8601
  decoder.dateDecodingStrategy = .iso8601
  let second = 1_700_000_000.0
  let legacy = Date(timeIntervalSince1970: second)
  let covered = Date(timeIntervalSince1970: second + 0.1)
  let reply = Date(timeIntervalSince1970: second + 0.8)
  var state = ProjectStatus(coveredActivity: covered)
  let legacyData = try encoder.encode(state)
  t.eq(try JSON.parse(legacyData)["coveredActivityPrecise"], nil)
  t.eq(try decoder.decode(ProjectStatus.self, from: legacyData).activityWatermark, legacy)
  var damagedState = try JSONSerialization.jsonObject(with: legacyData) as! [String: Any]
  damagedState["coveredActivityPrecise"] = "unreadable"
  let fallback = try decoder.decode(ProjectStatus.self, from: JSONSerialization.data(withJSONObject: damagedState))
  t.eq(fallback.activityWatermark, legacy)
  state.activityWatermark = covered
  let saved = try decoder.decode(ProjectStatus.self, from: encoder.encode(state))
  t.eq(saved.coveredActivity, legacy)
  t.eq(saved.activityWatermark, covered)
  let schedule = StatusSettings(intervalMinutes: 1)
  t.expect(!StatusSchedule.isDue(schedule, lastRun: nil, latestActivity: covered, coveredActivity: saved.activityWatermark, now: reply))
  t.expect(StatusSchedule.isDue(schedule, lastRun: nil, latestActivity: reply, coveredActivity: saved.activityWatermark, now: reply))
  state.activityWatermark = nil
  t.eq(state.coveredActivity, nil)
  t.eq(state.coveredActivityPrecise, nil)

  try MainActor.assumeIsolated {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-status-\(UUID().uuidString.prefix(8))")
    let coordinator = SubagentCoordinator(
      bridge: SubagentBridgeServer(
        socketPath: tempDir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8)),
      catalogURL: nil, stagingBaseDir: tempDir.appendingPathComponent("sessions"))
    let spec = AgentSpec(id: user.agent, name: "Example", command: [])
    let current = try encoder.encode(coordinator.offer(for: spec))
    // An older host omits the key entirely: that reads as "modes unknown" (empty).
    var legacy = try JSONSerialization.jsonObject(with: current) as! [String: Any]
    legacy.removeValue(forKey: "modes")
    t.eq(try decoder.decode(AgentOffer.self, from: JSONSerialization.data(withJSONObject: legacy)).modes, [])
    var malformed = try JSONSerialization.jsonObject(with: current) as! [String: Any]
    malformed["modes"] = false
    t.eq(try decoder.decode(AgentOffer.self, from: JSONSerialization.data(withJSONObject: malformed)).modes, [])
    let session = ThreadSession(thread: user, spec: spec)
    session.modes = [SessionChoice(id: "custom", name: "Read Only")]
    coordinator.noteOptions(from: session)
    let offer = try decoder.decode(AgentOffer.self, from: encoder.encode(coordinator.offer(for: spec)))
    t.eq(offer.modes, session.modes)
    t.eq(ThreadSession.preferredReadOnlyModeID(in: offer.modes), "custom")
  }
}
