import Foundation
import WalrusCore

/// Cursor's settings live in its model ids until a client asks for them apart; picks saved in
/// the old form keep their model.
func cursorModelSettingsTests(_ t: T) throws {
  let cursor = AgentSpec(id: "mine", name: "Cursor", command: ["/opt/bin/cursor-agent", "acp"])
  let other = AgentSpec(id: "codex", name: "Codex", command: ["codex-acp"])
  t.eq(ACPAgent.clientCapabilities(for: cursor, allowWrites: true)["_meta"]?["parameterizedModelPicker"]?.bool, true)
  t.expect(ACPAgent.clientCapabilities(for: other, allowWrites: true)["_meta"] == nil)
  t.eq(ACPAgent.clientCapabilities(for: other, allowWrites: false)["fs"]?["writeTextFile"]?.bool, false)

  let models = ["default", "grok-4.7", "opus"].map { SessionChoice(id: $0, name: $0) }
  t.eq(ThreadSession.matchModel("grok-4.7[effort=high,fast=true]", in: models), "grok-4.7")
  t.eq(ThreadSession.matchModel("default[]", in: models), "default")
  t.eq(ThreadSession.matchModel("gone[fast=true]", in: models), nil)
  // Another model, not a parameter.
  t.eq(ThreadSession.matchModel("opus[1m]", in: models), nil)
  let offer = AgentOffer(id: "cursor", name: "Cursor", models: models)
  t.eq(ThreadLaunchOptions(model: "grok-4.7[fast=true]").normalized(for: offer).model, "grok-4.7")
  var known = offer
  known.effortsByModel = ["grok-4.7": ["low", "high"]]
  known.settingsByModel = ["grok-4.7": [SessionSetting(
    id: "fast", name: "Fast", current: "true", choices: ["false", "true"].map { SessionChoice(id: $0, name: $0) })]]
  // What the old id said still holds, unless it was picked apart from it.
  t.eq(ThreadLaunchOptions(model: "grok-4.7[context=1m,reasoning_effort=high,fast=false]").normalized(for: known),
    ThreadLaunchOptions(model: "grok-4.7", effort: "high", settings: ["fast": "false"]))
  t.eq(ThreadLaunchOptions(model: "grok-4.7[effort=high]", effort: "low").normalized(for: known).effort, "low")
  t.expect(known.knowsSettings && !known.knowsEveryModel)
  known.models.append(SessionChoice(id: "old[fast=true]", name: "old"))
  t.expect(!known.knowsSettings, "a catalog from before the settings left the ids is asked again")
  t.eq(ThreadLaunchOptions(model: "opus[1m]").normalized(for: offer).model, nil)

  // An on/off Thinking is not the effort picker, with or without one beside it.
  let thinking = SessionSetting(
    id: "thinking", name: "Thinking", current: "true",
    choices: ["false", "true"].map { SessionChoice(id: $0, name: $0) }, category: "thought_level")
  let reasoning = SessionSetting(
    id: "reasoning", name: "Reasoning", current: "high",
    choices: ["low", "high"].map { SessionChoice(id: $0, name: $0) }, category: "thought_level")
  t.eq(ThreadSession.matchSetting("effort", in: [thinking])?.id, nil)
  t.eq(ThreadSession.matchSetting("effort", in: [thinking, reasoning])?.id, "reasoning")
  t.eq(ThreadSession.matchSetting("thinking", in: [reasoning, thinking])?.id, "thinking")
}

/// Picking an agent no chat has used starts it once to learn its settings.
func optionsLookupTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let catalog = rig.dir.appendingPathComponent("catalog.json")
    @MainActor func coordinator() -> SubagentCoordinator {
      SubagentCoordinator(
        bridge: SubagentBridgeServer(
          socketPath: rig.dir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8)),
        catalogURL: catalog, stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    }
    @MainActor func spec(_ name: String, _ flags: [String] = []) -> (AgentSpec, String) {
      let pidfile = rig.dir.appendingPathComponent(name).path
      return (AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile, "--log"] + flags), pidfile)
    }
    @MainActor func look(_ c: SubagentCoordinator, _ s: AgentSpec, timeout: TimeInterval = 10) {
      var done = 0
      // Twice at once: the second waits for the first instead of starting another agent.
      for _ in 0..<2 { Task { await c.lookUpOptions(for: s, timeout: timeout); done += 1 } }
      t.expect(rig.wait(15) { done == 2 }, "the lookup returns")
    }
    func log(_ pidfile: String) -> [String] {
      ((try? String(contentsOfFile: pidfile + ".log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    func pid(_ pidfile: String) -> Int32? {
      (try? String(contentsOfFile: pidfile, encoding: .utf8)).flatMap { Int32($0) }
    }

    // An entry from a build that didn't record settings counts as not known.
    try Data(#"{"fake":{"models":[{"id":"old","name":"Old"}],"modes":[],"effortsByModel":{}}}"#.utf8).write(to: catalog)
    let c = coordinator()
    let (good, goodPid) = spec("good.pid")
    t.expect(!c.offer(for: good).knowsSettings)
    look(c, good)
    t.expect(c.offer(for: good).knowsSettings)
    t.eq(c.offer(for: good).models.map(\.id), ["small", "big"])
    t.eq(c.offer(for: good).startModel, "small")
    // Nothing is sent or changed in that session, and its agent is gone.
    t.eq(log(goodPid), ["initialize", "session/new"])
    t.expect(rig.wait { !FakeAgentRig.alive(pid(goodPid)) }, "the agent was stopped")

    // Known, also after a restart: not started again.
    look(c, good)
    c.flushCatalog()
    look(coordinator(), good)
    t.eq(log(goodPid).count, 2)

    // An adapter that keeps a model to its session is asked about each one.
    c.forgetOptions(agent: "fake")
    let adapter = rig.dir.appendingPathComponent("codex-acp")
    try FileManager.default.copyItem(at: rig.script, to: adapter)
    var visiting = good
    visiting.command[1] = adapter.path
    look(c, visiting)
    t.expect(c.offer(for: visiting).knowsEveryModel)
    t.eq(c.offer(for: visiting).startModel, "small")
    t.eq(c.offer(for: visiting).efforts(for: "big"), ["low", "high", "max"])

    // A Cursor id saved with its effort keeps it on reconnect; a disconnected Thinking pick
    // and an effort pick don't replace each other.
    let (saved, _) = rig.session()
    defer { saved.terminateNow() }
    saved.updateThread { $0.model = "big[effort=max]" }
    saved.connect()
    t.expect(rig.wait { saved.isConnected && saved.status == .idle }, "the saved chat connects")
    t.eq(saved.thread.model, "big")
    t.eq(saved.thread.settings, ["reasoning_effort": "max"])
    let (idle, _) = rig.session()
    var stored = false
    Task { try? await idle.applyRequestedOptions(settings: ["effort": "high", "thinking": "true"]); stored = true }
    t.expect(rig.wait { stored })
    t.eq(idle.thread.settings, ["effort": "high", "thinking": "true"])

    // A changed command is asked again; one that can't answer is stopped, and asked once.
    c.forgetOptions(agent: "fake")
    let (stuck, stuckPid) = spec("stuck.pid", ["--gate-session"])
    look(c, stuck, timeout: 0.7)
    t.expect(!c.offer(for: stuck).knowsSettings)
    t.expect(rig.wait { !FakeAgentRig.alive(pid(stuckPid)) }, "the stuck agent was stopped")
    let asked = log(stuckPid).count
    look(c, stuck, timeout: 0.7)
    t.eq(log(stuckPid).count, asked)

    // Quitting stops one still running, and an edited agent drops the old command's answer.
    for quit in [true, false] {
      c.forgetOptions(agent: "fake")
      let (slow, slowPid) = spec("slow-\(quit).pid", ["--gate-session"])
      var done = false
      Task { await c.lookUpOptions(for: slow); done = true }
      t.expect(rig.wait { log(slowPid).contains("session/new") }, "the lookup got to its session")
      if quit { c.stopLookups() } else { c.forgetOptions(agent: "fake") }
      t.expect(rig.wait { done && !FakeAgentRig.alive(pid(slowPid)) }, "the running lookup stops")
      t.expect(!c.offer(for: slow).knowsSettings)
    }
  }
}

/// The lookup through a real session host, and a window that never asks an older one.
func optionsLookupHostTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let agent = AgentSpec(
      id: "fake", name: "Fake",
      command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("one.pid").path])
    var config = WalrusConfig()
    config.agents = [agent]
    for features in [nil, []] as [[String]?] {
      let dir = rig.dir.appendingPathComponent(features == nil ? "current" : "older")
      let store = makeStore(in: dir)
      let project = Project(name: "Test", path: rig.dir.path)
      store.seed(project, [])
      store.flush()
      let bridge = "/tmp/walrus-lookup-test-\(UUID()).sock"
      defer { try? FileManager.default.removeItem(atPath: bridge) }
      let client = try SessionHostClient(
        helper: Bundle.main.executableURL!, store: store, handoffs: dir.appendingPathComponent("handoffs"),
        bridgePath: bridge, hostFeatures: features)
      try client.start()
      defer { try? client.quit() }
      try client.configure(config, projects: [project])
      client.settle()
      var result: Result<[AgentOffer]?, Error>?
      @MainActor func ask(_ id: String) -> [AgentOffer]? {
        result = nil
        Task {
          do { result = .success(try await client.lookUpOptions(agent: id)) } catch { result = .failure(error) }
        }
        t.expect(rig.wait(15) { result != nil }, "the host answers")
        if case .failure(let error)? = result { t.fail("\(error)") }
        return (try? result?.get()) ?? nil
      }
      if features == nil {
        t.eq(ask("nobody")?.first?.knowsSettings, false)
        let offers = ask("fake")
        t.eq(offers?.first?.knowsSettings, true)
        t.eq(offers?.first?.efforts(for: "small"), ["low", "high"])
      } else {
        t.expect(ask("fake") == nil, "an older host is not asked")
      }
    }
  }
}
