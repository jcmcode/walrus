import Foundation
import WalrusCore

func sessionHostTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let helper = Bundle.main.executableURL!
    let store = Store(stateURL: rig.dir.appendingPathComponent("state.json"),
      threadsDir: rig.dir.appendingPathComponent("threads"))
    let handoffs = rig.dir.appendingPathComponent("handoffs")
    let bridge = "/tmp/walrus-host-test-\(UUID()).sock"
    let pidfile = rig.dir.appendingPathComponent("parent.pid").path
    let childPID = rig.dir.appendingPathComponent("child.pid").path
    let node = rig.dir.appendingPathComponent("node")
    func setNodeVersion(_ version: String) throws {
      try "#!/bin/sh\nprintf '%s\\n' \(version)\n".write(to: node, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
    }
    try setNodeVersion("v20.0.0")
    let parentSpec = AgentSpec(id: "parent", name: "Parent", command: [rig.python, rig.script.path, pidfile],
      env: ["PATH": rig.dir.path], npmPackage: "fake-acp")
    let childSpec = AgentSpec(id: "child", name: "Child", command: [rig.python, rig.script.path, childPID, "--gate-session"])
    let project = Project(name: "Test", path: rig.dir.path)
    let thread = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
    var index = AppState()
    index.projects = [project]
    index.threads = [thread]
    store.save(index)
    store.flush()
    var config = WalrusConfig()
    config.agents = [parentSpec, childSpec]
    config.subagentsEnabled = true
    config.subagentAutoApprove = false

    var mirrors: [UUID: ThreadSession] = [:]
    var completions: [UUID] = []
    @MainActor func open() throws -> SessionHostClient {
      let client = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: bridge)
      client.sessionForDelivery = { [weak client] info in
        if let s = mirrors[info.id] { return s }
        guard let client, let spec = config.agent(info.agent) else { return nil }
        let s = client.session(info, spec: spec, cached: [])
        mirrors[info.id] = s
        return s
      }
      client.onTurnEnd = { info, _, _ in completions.append(info.id) }
      try client.start()
      try client.configure(config, projects: [project])
      return client
    }

    let first = try open()
    let original = first.sessionForDelivery!(thread)!
    original.connect()
    t.expect(rig.wait { original.status == .error }, "the host rejects an old Node for an installed adapter")
    t.expect(original.lastError?.contains("v20.0.0") == true)
    t.expect(!FileManager.default.fileExists(atPath: pidfile))
    try setNodeVersion("v22.0.0")  // The installed adapter can run without npm on this PATH.
    original.send("perm2")
    original.send("count")
    t.expect(rig.wait { original.permission != nil }, "permission appears before update")
    let pid = original.agentPID
    t.expect(pid != nil && FakeAgentRig.alive(pid))

    // Keep a real non-idempotent spawn-and-wait request open on the agent-facing
    // socket while the GUI disconnects. A second spawn would duplicate user work.
    let keys = SubagentBridgeServer(socketPath: bridge, keyFileURL: rig.dir.appendingPathComponent("bridge.key"))
    let mcp = SubagentBridgeClient(socketPath: bridge, token: keys.token(for: thread.id))
    defer { mcp.close() }
    var spawned: JSON?
    var spawnError: Error?
    let task = Task {
      do {
        spawned = try await mcp.request("bridge/call", params: ["tool": "spawn_agent",
          "arguments": ["agent": "child", "prompt": "hello", "wait": true]])
      } catch { spawnError = error }
    }
    defer { task.cancel() }
    t.expect(rig.wait { FileManager.default.fileExists(atPath: childPID) }, "child is connecting")
    // A failed handoff must leave the current client usable and its agent alive.
    let saved = rig.dir.appendingPathComponent("saved-handoffs")
    try FileManager.default.moveItem(at: handoffs, to: saved)
    try Data().write(to: handoffs)
    do { try first.prepareForUpdate(); t.fail("unwritable handoff should fail") } catch {}
    try FileManager.default.removeItem(at: handoffs)
    try FileManager.default.moveItem(at: saved, to: handoffs)
    t.eq(original.agentPID, pid)
    try first.prepareForUpdate()
    mirrors.removeAll()
    try Data().write(to: URL(fileURLWithPath: childPID + ".ready"))
    t.expect(rig.wait { spawned != nil || spawnError != nil }, "spawn completes with no GUI")
    t.eq(spawned?["isError"]?.bool, false)
    t.expect(FakeAgentRig.alive(pid))
    let second = try open()
    defer { try? second.quit() }
    guard let restored = mirrors[thread.id] else { return t.fail("running thread restored without opening a pane") }
    t.eq(restored.agentPID, pid)
    t.eq(restored.status, .needsInput)
    t.eq(restored.queued, ["count"])
    t.eq(mirrors.values.filter { $0.thread.parentThreadID == thread.id }.count, 1)
    t.eq(completions.count, 1)
    restored.respond(optionID: "deny")
    restored.respond(optionID: "allow")
    t.expect(rig.wait { completions.filter { $0 == thread.id }.count == 2 })
    t.eq(restored.items.filter { $0.kind == .assistant }.map(\.text), ["a=deny,7=allow", "prompts=2"])
    t.eq(restored.items.filter { $0.kind == .user }.count, 2)
    restored.send("perm2")
    t.expect(rig.wait { restored.permission != nil })
    try second.quit()
    t.expect(!FakeAgentRig.alive(pid), "explicit Quit terminates the original adapter")
    t.expect(store.loadTranscript(thread.id).contains { $0.text == "prompts=2" })
    t.expect((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).isEmpty)
    mirrors.removeAll()
    let idle = try open()
    var installerRequests = 0
    idle.onInstallRequested = { installerRequests += 1 }
    try SessionHostClient.requestUpdate(for: getpid())
    t.expect(rig.wait { installerRequests == 1 }, "installer asks the active GUI to hand off")
    try idle.prepareForUpdate()
    t.expect((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).isEmpty,
      "an idle update can adopt the newly bundled host")
  }
}
