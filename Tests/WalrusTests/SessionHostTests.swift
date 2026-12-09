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
    var thread = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
    thread.acpSessionID = "saved-parent"  // The fake returns "s1" on session/new.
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
    @MainActor func open(_ build: String?, grace: TimeInterval? = nil, owner: pid_t? = nil) throws -> SessionHostClient {
      let client = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: bridge,
        guiBuild: build, grace: grace, owner: owner)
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

    let first = try open("100")
    t.eq(first.hostBuild, "100")
    t.expect(!first.isStale)
    let tui = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
    @MainActor func prepareTUI() -> String? {
      var command: String?
      Task { command = try? await first.tui("codex", thread: tui) }
      t.expect(rig.wait { command != nil }, "TUI preparation returned")
      return command
    }
    first.index([tui])
    let prepared = prepareTUI()
    if SubagentCoordinator.resolveHelperExecutable() != nil {
      t.expect(prepared?.contains("mcp_servers.walrus") == true, "an indexed TUI receives its bridge")
    }
    first.forget(tui.id)
    t.expect(prepareTUI() == "codex", "late TUI preparation leaves a deleted thread unregistered")
    let original = first.sessionForDelivery!(thread)!
    // A foreground edit can overlap the delivery of an installer notice. The host
    // must see the GUI acknowledge the notice before returning the edited state.
    var overlappingNotices = 0
    first.onInstallRequested = { overlappingNotices += 1 }
    try SessionHostClient.requestUpdate(for: getpid())
    first.startDrain()
    original.updateThread { $0.title = "Edited during delivery" }
    t.eq(original.thread.title, "Edited during delivery")  // shown before the host answers
    t.expect(rig.wait { overlappingNotices == 1 })
    first.settle()
    t.eq(original.thread.title, "Edited during delivery")  // the reply keeps the edit
    t.eq(overlappingNotices, 1)  // the edit acknowledged the notice, not received it again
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
    do { try first.handOff(); t.fail("unwritable handoff should fail") } catch {}
    try FileManager.default.removeItem(at: handoffs)
    try FileManager.default.moveItem(at: saved, to: handoffs)
    t.eq(original.agentPID, pid)
    try first.handOff()
    mirrors.removeAll()
    try Data().write(to: URL(fileURLWithPath: childPID + ".ready"))
    t.expect(rig.wait { spawned != nil || spawnError != nil }, "spawn completes with no GUI")
    t.eq(spawned?["isError"]?.bool, false)
    t.expect(FakeAgentRig.alive(pid))
    let second = try open("101")
    defer { try? second.quit() }
    t.eq(second.hostBuild, "100")
    t.expect(second.isStale, "attach identifies the surviving process, even after the GUI build changed")
    guard let restored = mirrors[thread.id] else { return t.fail("running thread restored without opening a pane") }
    t.eq(restored.agentPID, pid)
    t.eq(restored.status, .needsInput)
    t.eq(restored.queued, ["count"])
    t.eq(mirrors.values.filter { $0.thread.parentThreadID == thread.id }.count, 1)
    t.eq(completions.count, 1)
    t.eq(try second.retireIfIdle(mirrorsIdle: true), false)
    restored.respond(optionID: "deny")
    t.expect(rig.wait { restored.permission != nil }, "the second prompt replaces the answered one")
    restored.respond(optionID: "allow")
    t.expect(rig.wait { completions.filter { $0 == thread.id }.count == 2 })
    t.eq(restored.items.filter { $0.kind == .assistant }.map(\.text), ["a=deny,7=allow", "prompts=2"])
    t.eq(restored.items.filter { $0.kind == .user }.count, 2)

    // The mirror can show idle before the host's last delivery is acknowledged.
    // Retry a deferred retirement as the GUI does, and surface any RPC error.
    @MainActor func waitForRetirement(_ client: SessionHostClient) throws -> Bool {
      let deadline = Date().addingTimeInterval(10)
      repeat {
        if try client.retireIfIdle(mirrorsIdle: true) { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      } while Date() < deadline
      return false
    }
    t.expect(try waitForRetirement(second), "the host can retire once its last delivery is acknowledged")
    t.expect(!FakeAgentRig.alive(pid), "retirement stops the original adapter")
    index.threads = mirrors.values.map(\.thread)
    store.save(index)
    store.flush()
    let dormant = second.sessionForDelivery!(ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path))!
    let fresh = try open("101")
    defer { try? fresh.quit() }
    fresh.reconnect(Array(mirrors.values))
    t.expect(!fresh.isStale)
    t.expect(rig.wait { restored.isConnected && restored.agentPID != pid && restored.status == .idle })
    t.eq(restored.thread.acpSessionID, "saved-parent")
    t.eq(restored.items.filter { $0.kind == .user }.count, 2)
    t.expect(dormant.agentPID == nil && !dormant.isConnected)
    dormant.updateThread { $0.title = "Edited after replacement" }
    t.eq(dormant.thread.title, "Edited after replacement")
    // A first connect doesn't resend a transcript the mirror already shows. A mirror whose
    // rows differ from the file anywhere, even in an earlier row, gets the file's rows.
    @MainActor func connectCached(_ shown: [ChatItem], saved: [ChatItem]) -> [String] {
      let info = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
      store.saveTranscript(info.id, saved)
      store.flush()
      let mirror = fresh.session(info, spec: parentSpec, cached: shown)
      mirrors[info.id] = mirror
      mirror.connect()
      mirror.connect()  // views connect on every appearance; only one goes out
      t.expect(rig.wait { mirror.isConnected && mirror.status == .idle })
      mirror.shutdown()
      fresh.settle()
      return mirror.items.map(\.text)
    }
    let onDisk = [ChatItem(id: "u1", kind: .user, text: "from disk"), ChatItem(id: "a1", kind: .assistant, text: "reply")]
    var shown = onDisk
    shown[0].text = "from the mirror"
    t.eq(connectCached(onDisk, saved: onDisk), ["from disk", "reply"])
    t.eq(connectCached(shown, saved: onDisk), ["from disk", "reply"])
    t.eq(connectCached(shown + [ChatItem(id: "a2", kind: .assistant, text: "more")], saved: onDisk),
      ["from disk", "reply"])
    // A delete is answered once the agent has exited, so worktree cleanup can't race it.
    let deletedInfo = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
    let deleted = fresh.session(deletedInfo, spec: parentSpec, cached: [])
    mirrors[deletedInfo.id] = deleted
    deleted.connect()
    t.expect(rig.wait { deleted.isConnected && deleted.agentPID != nil })
    let deletedPID = deleted.agentPID
    var deleteAnswered = false
    let stopping = fresh.forget(deletedInfo.id)
    Task { @MainActor in
      await stopping.value
      deleteAnswered = !FakeAgentRig.alive(deletedPID)
    }
    t.expect(rig.wait { deleteAnswered }, "the agent was gone when the delete was answered")
    mirrors[deletedInfo.id] = nil
    let freshPID = restored.agentPID
    restored.send("perm2")
    t.expect(rig.wait { restored.permission != nil })
    restored.send("count")
    try fresh.quit()
    t.expect(!FakeAgentRig.alive(freshPID), "explicit Quit interrupts a busy adapter")
    t.expect(store.loadTranscript(thread.id).contains { $0.text == "prompts=2" })
    t.expect((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).isEmpty)
    let idle = try open(nil)
    t.expect(!idle.isStale, "unbundled builds skip stale detection")
    idle.reconnect(Array(mirrors.values))
    t.expect(rig.wait { restored.isConnected && mirrors.values.allSatisfy { !$0.isBusy } })
    t.eq(restored.permission, nil)
    t.eq(restored.queued, [])
    t.eq(restored.thread.acpSessionID, "saved-parent")
    var installerRequests = 0
    idle.onInstallRequested = { installerRequests += 1 }
    try SessionHostClient.requestUpdate(for: getpid())
    t.expect(rig.wait { installerRequests == 1 }, "installer asks the active GUI to hand off")
    try idle.handOff()
    t.expect((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).isEmpty,
      "an idle update can adopt the newly bundled host")

    // A nil bootstrap build produces the same v1 attach packet as a legacy helper.
    mirrors.removeAll()
    let old = try open(nil)
    let busy = old.sessionForDelivery!(thread)!
    busy.send("perm2")
    t.expect(rig.wait { busy.permission != nil })
    try old.handOff()
    mirrors.removeAll()
    let legacy = try open("102")
    defer { try? legacy.quit() }
    t.eq(legacy.hostBuild, nil)
    t.expect(legacy.isStale)
    t.eq(try legacy.retireIfIdle(mirrorsIdle: false), false)
    t.eq(try legacy.retireIfIdle(mirrorsIdle: true), false)  // host sees the permission even if the GUI missed it
    // A reclaimed host keeps its recovery record in case this window crashes.
    t.eq((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).count, 1)
    guard let reclaimed = mirrors[thread.id] else { return t.fail("legacy mirror missing") }
    t.eq(reclaimed.agentPID, busy.agentPID)
    reclaimed.respond(optionID: "deny")
    t.expect(rig.wait { reclaimed.permission != nil }, "the second prompt replaces the answered one")
    reclaimed.respond(optionID: "allow")
    t.expect(rig.wait { reclaimed.status == .idle })
    t.expect(try waitForRetirement(legacy), "the legacy host retires after its final delivery")
    t.expect((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).isEmpty)

    // A crash or force quit (the window process dies with no handoff) leaves busy agents
    // running for the grace period, and the next launch reattaches to them.
    @MainActor func stand_in() throws -> Process {
      let owner = Process()
      owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
      owner.arguments = ["120"]
      try owner.run()
      return owner
    }
    @MainActor func crash(_ client: SessionHostClient, _ owner: Process) {
      client.abandon()
      owner.terminate()
      owner.waitUntilExit()
    }
    mirrors.removeAll()
    var owner = try stand_in()
    var doomed = try open("103", grace: 60, owner: owner.processIdentifier)
    let working = doomed.sessionForDelivery!(thread)!
    working.send("perm2")
    t.expect(rig.wait { working.permission != nil })
    let workingPID = working.agentPID
    crash(doomed, owner)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    t.expect(FakeAgentRig.alive(workingPID), "a busy agent outlives a crashed window")
    mirrors.removeAll()
    let relaunched = try open("103")
    guard let resumed = mirrors[thread.id] else { return t.fail("relaunch did not reattach the busy thread") }
    t.eq(resumed.agentPID, workingPID)
    t.eq(resumed.status, .needsInput)
    resumed.respond(optionID: "deny")
    t.expect(rig.wait { resumed.permission != nil }, "the second prompt replaces the answered one")
    resumed.respond(optionID: "allow")
    t.expect(rig.wait { resumed.status == .idle }, "the reattached turn finishes")
    try relaunched.quit()
    t.expect(!FakeAgentRig.alive(workingPID))

    // Nobody comes back: the host stops its agents once the grace period runs out.
    mirrors.removeAll()
    owner = try stand_in()
    doomed = try open("104", grace: 1, owner: owner.processIdentifier)
    let abandoned = doomed.sessionForDelivery!(thread)!
    abandoned.send("perm2")
    t.expect(rig.wait { abandoned.permission != nil })
    let abandonedPID = abandoned.agentPID
    abandoned.updateThread { $0.title = "Renamed by the host" }  // a change only the host holds
    doomed.settle()  // a crash loses controls that haven't left yet
    crash(doomed, owner)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    t.expect(FakeAgentRig.alive(abandonedPID), "still running inside the grace period")
    t.expect(rig.wait { !FakeAgentRig.alive(abandonedPID) }, "stopped when the grace period ends")
    store.flush()
    t.expect(rig.wait {
      store.load().threads.first { $0.id == thread.id }?.title == "Renamed by the host"
    }, "with no window to deliver to, the host saves the threads' final state")

    // An idle host has nothing to finish, so it stops as soon as its window dies.
    mirrors.removeAll()
    owner = try stand_in()
    doomed = try open("105", grace: 60, owner: owner.processIdentifier)
    let resting = doomed.sessionForDelivery!(thread)!
    resting.connect()
    t.expect(rig.wait { resting.isConnected && resting.status == .idle })
    let restingPID = resting.agentPID
    crash(doomed, owner)
    t.expect(rig.wait(3) { !FakeAgentRig.alive(restingPID) }, "an idle host stops with its window")

    // After the link is lost, later controls fail rather than run on a new connection in a
    // context the user never saw, and optimistic state goes back to what the host confirmed.
    mirrors.removeAll()
    let lost = try open("106")
    let asking = lost.sessionForDelivery!(thread)!
    asking.send("perm2")
    t.expect(rig.wait { asking.permission != nil })
    let askingPID = asking.agentPID
    let confirmedTitle = asking.thread.title
    lost.simulateLostConnection()
    asking.respond(optionID: "deny")
    t.eq(asking.permission, nil)  // hidden at once
    asking.updateThread { $0.title = "B" }
    asking.updateThread { $0.title = "C" }
    t.eq(asking.thread.title, "C")
    lost.settle()
    t.expect(asking.permission != nil, "a respond that never reached the host brings its prompt back")
    t.eq(asking.thread.title, confirmedTitle)  // not "B", which the host never accepted
    t.expect(FakeAgentRig.alive(askingPID), "nothing reached the host")
    try lost.quit()  // lifecycle calls still go out
    t.expect(rig.wait(3) { !FakeAgentRig.alive(askingPID) })
    try? FileManager.default.removeItem(at: handoffs)
  }
}
