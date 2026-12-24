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
  t.eq(ThreadLaunchOptions(model: "grok-4.7[]").normalized(
    for: AgentOffer(id: "cursor", name: "Cursor", models: models)).model, "grok-4.7")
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
    // A retired model's values don't land on the one the agent falls back to.
    let (retired, _) = rig.session()
    defer { retired.terminateNow() }
    retired.updateThread { $0.model = "gone[effort=high]" }
    retired.connect()
    t.expect(rig.wait { retired.isConnected && retired.status == .idle }, "the retired model's chat connects")
    t.eq(retired.thread.settings, nil)
    t.eq(retired.effortSetting?.current, "low")
    // An old id requested on a running chat brings its values too.
    var applied = false
    Task { try? await retired.applyRequestedOptions(model: "big[effort=max]"); applied = true }
    t.expect(rig.wait { applied })
    t.eq(retired.currentModel, "big")
    t.eq(retired.effortSetting?.current, "max")
    let (idle, _) = rig.session()
    var stored = false
    Task { try? await idle.applyRequestedOptions(settings: ["effort": "high", "thinking": "true"]); stored = true }
    t.expect(rig.wait { stored })
    t.eq(idle.thread.settings, ["effort": "high", "thinking": "true"])
    stored = false
    Task { try? await idle.applyRequestedOptions(model: "big[reasoning_effort=max]"); stored = true }
    t.expect(rig.wait { stored })
    t.eq(idle.thread.settings, ["thinking": "true"])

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

/// Before a chat starts, what is offered follows both the agent and the model picked.
func settingsFollowPickTests(_ t: T) throws {
  let onOff = ["off", "on"].map { SessionChoice(id: $0, name: $0) }
  func setting(_ id: String) -> SessionSetting { SessionSetting(id: id, name: id, current: "off", choices: onOff) }
  let claude = AgentOffer(
    id: "claude", name: "Claude", models: ["opus", "fable", "haiku"].map { SessionChoice(id: $0, name: $0) },
    effortsByModel: ["opus": ["low", "max"], "fable": ["low", "high"]],
    settingsByModel: ["opus": [setting("ultracode")], "fable": [setting("fast"), setting("ultracode")], "haiku": []],
    startModel: "opus")
  let codex = AgentOffer(
    id: "codex", name: "Codex", models: [SessionChoice(id: "gpt", name: "gpt")], effortsByModel: ["gpt": ["low"]],
    settingsByModel: ["gpt": [setting("fast-mode")]], startModel: "gpt")
  let groups = UnifiedModelCatalog.groups(
    agents: [(id: "claude", name: "Claude"), (id: "codex", name: "Codex")], offers: [claude, codex], includeDefault: true)
  var agent = "claude"
  var launch = ThreadLaunchOptions()
  func pick(_ a: String, _ model: String?) {
    let entry = groups.first { $0.agent == a }!.entries.first { $0.model == model }!
    launch = UnifiedModelCatalog.launch(choosing: entry, from: launch, fromAgent: agent, offer: a == "claude" ? claude : codex)
    agent = a
  }
  func shown() -> [String] {
    let offer = agent == "claude" ? claude : codex
    return offer.efforts(for: launch.model) + offer.settings(for: launch).map { $0.id + ($0.isOn ? "=on" : "") }
  }
  // Nothing picked: the model the agent starts on.
  t.eq(shown(), ["low", "max", "ultracode"])
  launch.setSetting("ultracode", "on")
  launch.effort = "max"
  // Another model: its own list; a pick it has stays, one it lacks goes.
  pick("claude", "fable")
  t.eq(shown(), ["low", "high", "fast", "ultracode=on"])
  t.eq(launch.effort, nil)
  // A model with neither shows neither.
  pick("claude", "haiku")
  t.eq(shown(), [])
  t.eq(launch, ThreadLaunchOptions(model: "haiku"))
  pick("codex", nil)
  t.eq(shown(), ["low", "fast-mode"])
  pick("claude", nil)
  t.eq(shown(), ["low", "max", "ultracode"])
  t.eq(claude.allEfforts.sorted(), ["high", "low", "max"])
}

/// Cursor's models are listed, never selected: it would save the choice as the user's default.
func cursorLookupTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let script = rig.dir.appendingPathComponent("cursor-agent")
    let log = rig.dir.appendingPathComponent("methods.log")
    try #"""
    import json, sys
    def opt(i, cat, cur, vals):
        return {"id": i, "name": i, "category": cat, "type": "select", "currentValue": cur, "options": [{"value": v, "name": v} for v in vals]}
    model = opt("model", "model", "a", ["a", "b", "c"])
    a = [opt("effort", "thought_level", "low", ["low", "high"]), opt("fast", "model_config", "false", ["false", "true"])]
    b = [opt("thinking", "thought_level", "true", ["false", "true"])]
    # Cursor opens no session in a new folder unless it is told to trust it.
    assert sys.argv[1] == "--trust"
    for line in sys.stdin:
        m = json.loads(line)
        open(sys.argv[2], "a").write(m["method"] + "\n")
        r = {"jsonrpc": "2.0", "id": m.get("id")}
        if m["method"] == "initialize": r["result"] = {"protocolVersion": 1, "agentCapabilities": {}}
        elif m["method"] == "session/new": r["result"] = {"sessionId": "s", "configOptions": [model] + a}
        elif m["method"] == "cursor/list_available_models" and "--old" not in sys.argv:
            r["result"] = {"models": [{"value": "a", "configOptions": a}, {"value": "b", "configOptions": b}, {"value": "c", "configOptions": []}]}
        else: r["error"] = {"code": -32601, "message": "no"}
        print(json.dumps(r), flush=True)
    """#.write(to: script, atomically: true, encoding: .utf8)
    for old in [false, true] {
      try? FileManager.default.removeItem(at: log)
      let spec = AgentSpec(
        id: "cursor", name: "Cursor", command: [rig.python, script.path, log.path] + (old ? ["--old"] : []))
      let c = SubagentCoordinator(
        bridge: SubagentBridgeServer(
          socketPath: rig.dir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8)),
        catalogURL: rig.dir.appendingPathComponent("catalog-\(old).json"),
        stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
      var done = false
      Task { await c.lookUpOptions(for: spec); done = true }
      t.expect(rig.wait(15) { done }, "the lookup returns")
      let offer = c.offer(for: spec)
      let sent = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init)
      t.eq(sent, ["initialize", "session/new", "cursor/list_available_models"])
      t.eq(offer.settings(for: "a").map(\.id), ["fast"])
      t.eq(offer.efforts(for: "a"), ["low", "high"])
      t.eq(offer.knowsEveryModel, !old)
      // An older cursor-agent can't list them: other models show what was seen.
      t.eq(offer.settings(for: "b").map(\.id), [old ? "fast" : "thinking"])
      t.eq(offer.efforts(for: "b"), old ? ["low", "high"] : [])
      t.eq(offer.settings(for: "c").map(\.id), old ? ["fast"] : [])
    }
  }
}

/// The value shown for a setting nobody picked is the one that model starts with.
func modelDefaultsTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    // Fast is on by default on "a" and off on "b".
    let source = #"""
    import json, sys
    model = "a"; fast = {"a": "on", "b": "off"}
    def opt(i, cat, cur, vals):
        return {"id": i, "name": i, "category": cat, "type": "select", "currentValue": cur, "options": [{"value": v, "name": v} for v in vals]}
    def options(): return [opt("model", "model", model, ["a", "b"]), opt("fast", "speed", fast[model], ["off", "on"])]
    for line in sys.stdin:
        m = json.loads(line); p = m.get("params") or {}
        r = {"jsonrpc": "2.0", "id": m.get("id"), "result": {}}
        if m["method"] == "initialize": r["result"] = {"protocolVersion": 1, "agentCapabilities": {}}
        elif m["method"] == "session/new": r["result"] = {"sessionId": "s", "configOptions": options()}
        elif m["method"] == "session/set_config_option":
            if p["configId"] == "model": model = p["value"]
            else: fast[model] = p["value"]
            r["result"] = {"configOptions": options()}
        print(json.dumps(r), flush=True)
    """#
    for name in ["plain-agent", "cursor-agent"] {
      let script = rig.dir.appendingPathComponent(name)
      try source.write(to: script, atomically: true, encoding: .utf8)
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, script.path])
      let c = SubagentCoordinator(
        bridge: SubagentBridgeServer(
          socketPath: rig.dir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8)),
        catalogURL: rig.dir.appendingPathComponent(name + ".json"),
        stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
      let s = ThreadSession(thread: ThreadInfo(projectID: UUID(), agent: "fake", cwd: rig.dir.path), spec: spec)
      defer { s.terminateNow() }
      s.onOptionsChange = { c.noteOptions(from: $0) }
      s.updateThread { $0.model = "b" }
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "connects")
      @MainActor func start(_ model: String) -> String? { c.offer(for: spec).settings(for: model).first?.current }
      t.eq(start("a"), "on")
      t.eq(start("b"), "off")
      s.setSetting("fast", value: "on")
      t.expect(rig.wait { s.thread.settings?["fast"] == "on" }, "the pick is applied")
      // Only Cursor keeps a chat's model and picks for its next session.
      let cursor = name == "cursor-agent"
      t.eq(start("b"), cursor ? "on" : "off")
      t.eq(c.offer(for: spec).startModel, cursor ? "b" : "a")
    }
  }
}
