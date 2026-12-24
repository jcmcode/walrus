import Foundation
import WalrusCore

/// This agent advertises a plan mode and can refuse (or silently substitute) an advertised choice.
let statusAgentScript = #"""
import json, sys
mode, model, effort, ultracode = "auto", "small", "low", "off"
offered = ["auto"] if "--auto-only" in sys.argv else ["auto", "plan", "full-access"]
modes = [{"id": m, "name": m.title()} for m in offered]
def option(key, category, current, values):
    return {"id": key, "category": category, "currentValue": current,
            "options": [{"value": v, "name": v} for v in values]}
def options():
    result = [option("model", "model", model, ["small", "big"])]
    if "--no-effort" not in sys.argv:
        result.append(option("reasoning_effort", "thought_level", effort,
                             ["low", "high"] + (["max"] if model == "big" else [])))
    if "--ultracode" in sys.argv:
        result.append(option("ultracode", "model_config", ultracode, ["on", "off"]))
    return result
for line in sys.stdin:
    request = json.loads(line)
    method, params = request["method"], request.get("params", {})
    reply = {"jsonrpc": "2.0", "id": request["id"], "result": {}}
    if method == "initialize":
        reply["result"] = {"protocolVersion": 1, "agentCapabilities": {}}
    elif method == "session/new":
        reply["result"] = {"sessionId": "s", "modes": {"availableModes": modes, "currentModeId": mode},
                           "configOptions": options()}
    elif method == "session/set_config_option":
        key = params["configId"]
        if "--reject=" + key in sys.argv:
            del reply["result"]
            reply["error"] = {"code": -32000, "message": "choice refused"}
        else:
            if "--ignore=" + key not in sys.argv:
                if key == "model": model = params["value"]
                elif key == "ultracode": ultracode = params["value"]
                else:
                    effort = params["value"]
                    if "--reset-model" in sys.argv: model = "small"
            reply["result"] = {"configOptions": options()}
    elif method == "session/set_mode":
        mode = params["modeId"]
    elif method == "session/prompt":
        said = [mode, model, effort] + (["ultracode=" + ultracode] if "--ultracode" in sys.argv else [])
        update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": " ".join(said)}}
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": update}}))
        reply["result"] = {"stopReason": "end_turn"}
    print(json.dumps(reply), flush=True)
"""#

func statusSessionPrefsTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    try statusAgentScript.write(to: rig.script, atomically: true, encoding: .utf8)
    @MainActor func run(
      model: String? = nil, effort: String? = nil, flags: [String] = [], planner: Bool = false,
      expectedError: String? = nil, reply: String? = nil
    ) {
      let (s, _) = rig.session(flags: flags)
      defer { s.terminateNow() }
      s.updateThread {
        $0.isStatusAgent = !planner
        $0.isRamblePlanner = planner
        $0.model = model
        $0.settings = effort.map { ["effort": $0] }
      }
      s.configurePermissions(config: WalrusConfig(agents: [s.spec]), projectPath: nil)
      var errors: [String] = []
      var turns = 0
      var prompts = 0
      s.onTrace = { incoming, line in
        if !incoming, (try? JSON.parse(Data(line.utf8)))?["method"]?.string == "session/prompt" { prompts += 1 }
      }
      s.onError = { _, message in errors.append(message) }
      s.onTurnEnd = { _, _ in turns += 1 }
      s.send("report")
      t.expect(rig.wait { !errors.isEmpty || turns > 0 }, "session settles")
      if let expectedError {
        t.eq(errors, ["The \(expectedError) isn't available for Fake. Pick another in Settings › Status."])
        t.eq(s.status, .error)
        t.eq(s.thread.model, model)
        t.eq(s.thread.settings, effort.map { ["effort": $0] })
        t.expect(s.queued.isEmpty)
        t.eq(turns, 0)
        t.eq(prompts, 0)
      } else {
        t.eq(errors, [])
        t.eq(s.latestAssistantReply, reply)
        t.eq(turns, 1)
      }
    }
    run(model: "haiku", expectedError: "model 'haiku'")
    run(model: "big", flags: ["--reject=model"], expectedError: "model 'big'")
    run(model: "big", flags: ["--ignore=model"], expectedError: "model 'big'")
    run(effort: "low", flags: ["--no-effort"], expectedError: "effort 'low'")
    run(model: "big", effort: "ultra", expectedError: "effort 'ultra'")
    run(effort: "high", flags: ["--reject=reasoning_effort"], expectedError: "effort 'high'")
    run(effort: "high", flags: ["--ignore=reasoning_effort"], expectedError: "effort 'high'")
    run(model: "big", effort: "high", flags: ["--reset-model"], expectedError: "model 'big'")
    run(model: "big", effort: "max", reply: "plan big max")
    run(reply: "plan small low")
    run(model: "haiku", effort: "ultra", planner: true, reply: "plan small low")
  }
}

/// A pick made in one chat is applied before its first prompt, and the catalog new chats read
/// still says what a fresh session starts with.
func launchSettingsSessionTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    try statusAgentScript.write(to: rig.script, atomically: true, encoding: .utf8)
    let catalog = rig.dir.appendingPathComponent("catalog.json")
    let coordinator = SubagentCoordinator(
      bridge: SubagentBridgeServer(
        socketPath: rig.dir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8)),
      catalogURL: catalog, stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    let (s, _) = rig.session(flags: ["--ultracode"])
    defer { s.terminateNow() }
    s.onOptionsChange = { coordinator.noteOptions(from: $0) }
    s.updateThread { ThreadLaunchOptions(effort: "high", settings: ["ultracode": "on"]).apply(to: &$0) }
    var turns = 0
    s.onTurnEnd = { _, _ in turns += 1 }
    s.send("go")
    t.expect(rig.wait { turns > 0 }, "the turn ends")
    t.eq(s.latestAssistantReply, "auto small high ultracode=on")
    t.eq(s.thread.settings?["ultracode"], "on")

    let offered = coordinator.offer(for: s.spec).settings(for: "small")
    t.eq(offered.map(\.id), ["ultracode"])  // effort has its own picker
    t.eq(offered.first?.current, "off")  // a chat's pick isn't the next one's default
    coordinator.flushCatalog()
    let saved = try JSON.parse(Data(contentsOf: catalog))["fake"]?["settingsByModel"]?["small"]
    t.eq(saved?.array?.count, 1)

    // Switching models later doesn't change what the next session starts on.
    s.setModel("big")
    t.expect(rig.wait { coordinator.offer(for: s.spec).settingsByModel["big"] != nil }, "big is recorded")
    t.eq(coordinator.offer(for: s.spec).startModel, "small")

    // A restored thread keeps its own model's start value over other models' older ones.
    let onOff = ["off", "on"].map { SessionChoice(id: $0, name: $0) }
    func entry(_ v: String) -> [SessionSetting] {
      [SessionSetting(id: "ultracode", name: "ultracode", current: v, choices: onOff)]
    }
    let models = ["a", "b", "c", "d"].map { SessionChoice(id: $0, name: $0) }
    let stale = try String(decoding: JSONEncoder().encode(models), as: UTF8.self)
    let off = try String(decoding: JSONEncoder().encode(entry("off")), as: UTF8.self)
    let on = try String(decoding: JSONEncoder().encode(entry("on")), as: UTF8.self)
    try Data(#"{"fake":{"models":\#(stale),"modes":[],"effortsByModel":{},"startModel":"c","settingsByModel":{"a":\#(off),"b":\#(off),"c":\#(on),"d":\#(off)}}}"#.utf8)
      .write(to: catalog)
    let reopened = SubagentCoordinator(
      bridge: SubagentBridgeServer(
        socketPath: rig.dir.appendingPathComponent("unused2.sock").path, secretKey: Data("test".utf8)),
      catalogURL: catalog, stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    let (old, _) = rig.session()
    old.models = models
    old.currentModel = "c"
    old.settings = entry("off")
    reopened.noteOptions(from: old)
    t.eq(reopened.offer(for: old.spec).settings(for: "c").first?.current, "on")
    t.eq(reopened.offer(for: old.spec).startModel, "c")
  }
}

/// Settings reads the catalog after any session connects, including a subagent with a restricted picker.
func statusCatalogModesTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    try statusAgentScript.write(to: rig.script, atomically: true, encoding: .utf8)
    let catalog = rig.dir.appendingPathComponent("catalog.json")
    let stagingDir = rig.dir.appendingPathComponent("bridge-sessions")
    let bridge = SubagentBridgeServer(
      socketPath: rig.dir.appendingPathComponent("unused.sock").path, secretKey: Data("test".utf8))
    let legacy = #"{"fake":{"models":[{"id":"cached","name":"Cached"}],"modes":[{"id":"auto","name":"Auto"}],"effortsByModel":{}}}"#
    try Data(legacy.utf8).write(to: catalog)
    let coordinator = SubagentCoordinator(
      bridge: bridge, catalogURL: catalog, stagingBaseDir: stagingDir)
    let spec = AgentSpec(id: "fake", name: "Fake", command: [])
    t.eq(coordinator.offer(for: spec).models.map(\.id), ["cached"])
    t.eq(coordinator.knownModes(agent: "fake"), nil)
    for subagent in [true, false, true] {
      let (s, _) = rig.session(subagent: subagent)
      defer { s.terminateNow() }
      s.onOptionsChange = { coordinator.noteOptions(from: $0) }
      s.connect()
      t.expect(rig.wait { s.status == .idle && s.isConnected })
      let all = ["auto", "plan", "full-access"]
      t.eq(s.modes.map(\.id), subagent ? ["auto", "full-access"] : all)
      t.eq(coordinator.offer(for: s.spec).modes.map(\.id), all)
    }
    coordinator.flushCatalog()
    let reopened = SubagentCoordinator(
      bridge: bridge, catalogURL: catalog, stagingBaseDir: stagingDir)
    t.eq(reopened.knownModes(agent: "fake")?.map(\.id), ["auto", "plan", "full-access"])

    // A fresh advertisement can establish that auto really is the agent's only mode.
    let (limited, _) = rig.session(flags: ["--auto-only"], subagent: true)
    defer { limited.terminateNow() }
    limited.onOptionsChange = { reopened.noteOptions(from: $0) }
    limited.connect()
    t.expect(rig.wait { limited.status == .idle && limited.isConnected })
    reopened.flushCatalog()
    let updated = SubagentCoordinator(
      bridge: bridge, catalogURL: catalog, stagingBaseDir: stagingDir)
    t.eq(updated.knownModes(agent: "fake")?.map(\.id), ["auto"])
  }
}
