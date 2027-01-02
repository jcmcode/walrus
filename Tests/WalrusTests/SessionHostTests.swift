import Foundation
import WalrusCore

func sessionHostTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let helper = Bundle.main.executableURL!
    let store = makeStore(in: rig.dir)
    let handoffs = rig.dir.appendingPathComponent("handoffs")
    let bridge = "/tmp/walrus-host-test-\(UUID()).sock"
    let pidfile = rig.dir.appendingPathComponent("parent.pid").path
    let childPID = rig.dir.appendingPathComponent("child.pid").path
    let node = rig.dir.appendingPathComponent("node")
    func setNodeVersion(_ version: String) throws {
      try writeScript(node.path, "#!/bin/sh\nprintf '%s\\n' \(version)\n")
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
    var config = WalrusConfig(agents: [parentSpec, childSpec])
    config.subagentsEnabled = true
    config.subagentAutoApprove = false

    let mirrors = Mirrors()
    var completions: [UUID] = []
    @MainActor func open(_ build: String?, grace: TimeInterval? = nil, owner: pid_t? = nil) throws -> SessionHostClient {
      let client = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: bridge,
        guiBuild: build, grace: grace, owner: owner)
      mirrors.serve(client) { config.agent($0.agent) }
      client.onTurnEnd = { info, _, _ in completions.append(info.id) }
      try client.start()
      try client.configure(config, projects: [project])
      return client
    }

    let first = try open("100")
    t.eq(first.hostBuild, "100")
    t.expect(!first.isStale)
    // These copies never start. Their separate recovery record keeps simulated
    // deliveries out of the real client's sequence.
    do {
      let copies = Mirrors()
      defer { copies.sessions.removeAll() }
      let records = rig.dir.appendingPathComponent("split-notices")
      try FileManager.default.copyItem(at: handoffs, to: records)
      var alerts: [String?] = []
      @MainActor func copy(of previous: SessionHostClient? = nil) throws -> SessionHostClient {
        let client = try SessionHostClient(helper: helper, store: store,
          handoffs: records, reattaching: previous)
        copies.serve(client, spec: { _ in parentSpec }, made: { mirror in
          mirror.onNeedsInput = { [weak mirror] _ in alerts.append(mirror?.permission?.id) }
        })
        return client
      }
      let old = try copy(of: first)
      let a = ThreadSession(thread: thread, spec: parentSpec)
      let b = ThreadSession(thread: ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path), spec: parentSpec)
      old.applyPermissionBatch([], notices: [a.thread, b.thread])
      old.applyPermissionBatch([b], notices: [])  // B was canceled before its state arrived.
      t.eq(alerts, [])
      copies.sessions[a.thread.id] = nil  // The next delivery builds a new mirror.
      a.permission = PermissionPrompt(id: "a", tool: nil, options: [])
      old.applyPermissionBatch([a], notices: [])
      b.permission = PermissionPrompt(id: "b", tool: nil, options: [])
      old.applyPermissionBatch([a, b], notices: [])
      t.eq(alerts, ["a"])
      old.applyPermissionBatch([], notices: [b.thread, b.thread])  // Already visible, no more changes needed.
      t.eq(alerts, ["a", "b"])

      a.permission = nil
      b.permission = nil
      old.applyPermissionBatch([a, b], notices: [])
      old.applyPermissionBatch([], notices: [a.thread, b.thread])
      let back = try copy(of: old)
      a.permission = PermissionPrompt(id: "again", tool: nil, options: [])
      back.applyPermissionBatch([a], notices: [], restoring: true)
      b.permission = PermissionPrompt(id: "later", tool: nil, options: [])
      back.applyPermissionBatch([b], notices: [])  // B was absent from the snapshot.
      back.applyPermissionBatch([], notices: [a.thread], restoring: true)  // A's old mirror still holds its prompt.
      t.eq(alerts, ["a", "b", "again"])
      a.permission = nil
      back.applyPermissionBatch([a], notices: [])
      back.applyPermissionBatch([], notices: [a.thread])
      a.permission = PermissionPrompt(id: "new", tool: nil, options: [])
      back.applyPermissionBatch([a], notices: [a.thread])  // A notice with the state must not alert twice.
      t.eq(alerts, ["a", "b", "again", "new"])

      a.permission = nil
      back.applyPermissionBatch([a], notices: [])
      back.applyPermissionBatch([], notices: [a.thread])
      a.permission = PermissionPrompt(id: "relaunch", tool: nil, options: [])
      let recovered = try copy()
      recovered.applyPermissionBatch([a], notices: [], restoring: true)
      let again = try copy()
      again.applyPermissionBatch([a], notices: [], restoring: true)
      t.eq(alerts, ["a", "b", "again", "new", "relaunch"])
    }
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
    // A banner must describe the prompt already on the mirror, including
    // when the user answers the first of several requests after relaunch.
    var promptsAtNotice: [String?] = []
    original.onNeedsInput = { [weak original] _ in promptsAtNotice.append(original?.permission?.id) }
    original.send("perm2")
    original.send("count")
    t.expect(rig.wait { original.permission != nil }, "permission appears before update")
    t.eq(promptsAtNotice, [original.permission?.id])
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
    mirrors.sessions.removeAll()
    try Data().write(to: URL(fileURLWithPath: childPID + ".ready"))
    t.expect(rig.wait { spawned != nil || spawnError != nil }, "spawn completes with no GUI")
    t.eq(spawned?["isError"]?.bool, false)
    t.expect(FakeAgentRig.alive(pid))
    let second = try open("101")
    defer { try? second.quit() }
    t.eq(second.hostBuild, "100")
    t.expect(second.isStale, "attach identifies the surviving process, even after the GUI build changed")
    guard let restored = mirrors.sessions[thread.id] else { return t.fail("running thread restored without opening a pane") }
    t.eq(restored.agentPID, pid)
    t.eq(restored.status, .needsInput)
    t.eq(restored.queued, ["count"])
    t.eq(mirrors.sessions.values.filter { $0.thread.parentThreadID == thread.id }.count, 1)
    t.eq(completions.count, 1)
    t.eq(try second.retireIfIdle(mirrorsIdle: true), false)
    promptsAtNotice = []
    restored.onNeedsInput = { [weak restored] _ in promptsAtNotice.append(restored?.permission?.id) }
    restored.respond(optionID: "deny")
    t.expect(rig.wait { restored.permission != nil }, "the second prompt replaces the answered one")
    t.eq(promptsAtNotice, [restored.permission?.id])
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
    index.threads = mirrors.sessions.values.map(\.thread)
    store.save(index)
    store.flush()
    let dormant = second.sessionForDelivery!(ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path))!
    let fresh = try open("101")
    defer { try? fresh.quit() }
    fresh.reconnect(Array(mirrors.sessions.values))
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
      var info = ThreadInfo(projectID: project.id, agent: "parent", cwd: rig.dir.path)
      info.acpSessionID = "saved-parent"
      store.saveTranscript(info.id, saved)
      store.flush()
      let mirror = fresh.session(info, spec: parentSpec, cached: shown)
      mirrors.sessions[info.id] = mirror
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
    mirrors.sessions[deletedInfo.id] = deleted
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
    mirrors.sessions[deletedInfo.id] = nil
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
    idle.reconnect(Array(mirrors.sessions.values))
    t.expect(rig.wait { restored.isConnected && mirrors.sessions.values.allSatisfy { !$0.isBusy } })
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
    mirrors.sessions.removeAll()
    let old = try open(nil)
    let busy = old.sessionForDelivery!(thread)!
    busy.send("perm2")
    t.expect(rig.wait { busy.permission != nil })
    try old.handOff()
    mirrors.sessions.removeAll()
    let legacy = try open("102")
    defer { try? legacy.quit() }
    t.eq(legacy.hostBuild, nil)
    t.expect(legacy.isStale)
    t.eq(try legacy.retireIfIdle(mirrorsIdle: false), false)
    t.eq(try legacy.retireIfIdle(mirrorsIdle: true), false)  // host sees the permission even if the GUI missed it
    // A reclaimed host keeps its recovery record in case this window crashes.
    t.eq((try FileManager.default.contentsOfDirectory(atPath: handoffs.path)).count, 1)
    guard let reclaimed = mirrors.sessions[thread.id] else { return t.fail("legacy mirror missing") }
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
    mirrors.sessions.removeAll()
    var owner = try stand_in()
    var doomed = try open("103", grace: 60, owner: owner.processIdentifier)
    let working = doomed.sessionForDelivery!(thread)!
    working.send("perm2")
    t.expect(rig.wait { working.permission != nil })
    let workingPID = working.agentPID
    crash(doomed, owner)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    t.expect(FakeAgentRig.alive(workingPID), "a busy agent outlives a crashed window")
    mirrors.sessions.removeAll()
    let relaunched = try open("103")
    guard let resumed = mirrors.sessions[thread.id] else { return t.fail("relaunch did not reattach the busy thread") }
    t.eq(resumed.agentPID, workingPID)
    t.eq(resumed.status, .needsInput)
    resumed.respond(optionID: "deny")
    t.expect(rig.wait { resumed.permission != nil }, "the second prompt replaces the answered one")
    resumed.respond(optionID: "allow")
    t.expect(rig.wait { resumed.status == .idle }, "the reattached turn finishes")
    try relaunched.quit()
    t.expect(!FakeAgentRig.alive(workingPID))

    // Nobody comes back: the host stops its agents once the grace period runs out.
    mirrors.sessions.removeAll()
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
    mirrors.sessions.removeAll()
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
    mirrors.sessions.removeAll()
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
  try worktreeRemovalCoordinatorTests(t)
  try worktreeControlHostTests(t)
}

// MARK: - Worktree removal while threads stay

/// A `bridge/call` answered later, so several can be in flight while the main run loop serves them.
private final class PendingCall: @unchecked Sendable {
  var reply: JSON?
  var failed: String?
  var done: Bool { reply != nil || failed != nil }
  var isError: Bool { reply?["isError"]?.bool != false }
  var text: String { reply?["text"]?.string ?? failed ?? "" }
  /// A successful reply's payload.
  var payload: JSON? { isError ? nil : try? JSON.parse(Data(text.utf8)) }
}

@MainActor
private func startCall(_ client: SubagentBridgeClient, _ tool: String, _ args: JSON) -> PendingCall {
  let call = PendingCall()
  DispatchQueue.global().async {
    let result = Result { try client.requestSync("bridge/call", params: ["tool": .string(tool), "arguments": args]) }
    DispatchQueue.main.async {
      switch result {
      case .success(let reply): call.reply = reply
      case .failure(let error): call.failed = "\(error)"
      }
    }
  }
  return call
}

@MainActor
private func finishCall(_ t: T, _ rig: FakeAgentRig, _ client: SubagentBridgeClient, _ tool: String, _ args: JSON,
  timeout: TimeInterval = 30) -> PendingCall {
  let call = startCall(client, tool, args)
  t.expect(rig.wait(timeout) { call.done }, "\(tool) answered")
  return call
}

/// A process with its working directory in `folder`, standing in for anything still running in a checkout.
private func occupy(_ folder: String, seconds: Int) throws -> Process {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sleep")
  p.arguments = [String(seconds)]
  p.currentDirectoryURL = URL(fileURLWithPath: folder)
  try p.run()
  return p
}

/// `finish_agent_worktree remove`, `send_to_agent` and `prepareWorktreeRemoval` against one
/// in-process coordinator: concurrent removals, re-checks after each wait, and threads whose
/// folder is gone.
private func worktreeRemovalCoordinatorTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let fm = FileManager.default
    let repo = makeRepo()
    let wtRoot = scratchDir("removal-wts")
    defer {
      removeCheckout(repo)
      try? fm.removeItem(atPath: wtRoot)
    }
    try fm.createDirectory(atPath: repo + "/pkg", withIntermediateDirectories: true)
    write(repo, "a.txt", "x\n")
    write(repo, "pkg/b.txt", "y\n")
    try gitCommit(repo, "init")

    let pidfile = rig.dir.appendingPathComponent("agent.pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
    var config = WalrusConfig(agents: [spec])
    config.subagentsEnabled = true
    config.subagentAutoApprove = true
    config.worktreeRoot = wtRoot
    let bridge = SubagentBridgeServer(
      socketPath: "/tmp/walrus-rm-\(UUID().uuidString.prefix(8)).sock",
      keyFileURL: rig.dir.appendingPathComponent("bridge.key"))
    let coordinator = SubagentCoordinator(
      bridge: bridge, helperPath: "/bin/echo", catalogURL: nil,
      stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    coordinator.installedCheck = { _ in true }
    let host = FakeSubagentHost(config: config, coordinator: coordinator)
    host.onNewSession = { s, _ in
      s.onTurnEnd = { info, reason in coordinator.noteTurnFinished(info.id, stopReason: reason) }
      s.onError = { info, message in coordinator.noteTurnError(info.id, message: message) }
    }
    try bridge.start()
    defer {
      for s in host.sessions.values { s.shutdown() }
      bridge.stop()
    }
    host.projects = [repo]

    @MainActor func worktree(_ branch: String) throws -> String {
      guard case .success(let path) = Git.addWorktree(repo: repo, branch: branch, root: wtRoot) else {
        throw GitError("addWorktree \(branch)")
      }
      return path
    }
    let projectID = UUID()
    let parentWT = try worktree("feat/parent")
    let parent = ThreadInfo(projectID: projectID, agent: "fake", title: "Parent", cwd: parentWT, branch: "feat/parent",
      isWorktree: true)
    @MainActor func subagent(_ title: String, cwd: String, worktree: Bool) -> ThreadInfo {
      ThreadInfo(projectID: projectID, agent: "fake", title: title, cwd: cwd, branch: worktree ? "feat/\(title)" : nil,
        isWorktree: worktree, worktreePath: worktree ? cwd : nil, parentThreadID: parent.id, subagentDepth: 1)
    }
    let inherited = subagent("inherited", cwd: parentWT + "/pkg", worktree: false)
    let childWT = try worktree("feat/child")
    let child = subagent("child", cwd: childWT, worktree: true)
    host.threads = [parent, inherited, child]
    let token = bridge.register(threadID: parent.id, depth: 0)
    @MainActor func connect() throws -> SubagentBridgeClient {
      let c = SubagentBridgeClient(socketPath: bridge.socketPath, token: token)
      try c.connect()
      return c
    }
    let a = try connect()
    let b = try connect()
    defer {
      a.close()
      b.close()
    }
    @MainActor func id(_ thread: ThreadInfo) -> JSON { .string(thread.id.uuidString.lowercased()) }
    @MainActor func prepare(_ ids: Set<UUID>, requireIdle: Bool) -> WorktreeRemovalPrep? {
      var out: WorktreeRemovalPrep?
      Task { @MainActor in out = await coordinator.prepareWorktreeRemoval(ids: Array(ids), requireIdle: requireIdle) }
      t.expect(rig.wait(20) { out != nil }, "prepareWorktreeRemoval answered")
      return out
    }

    // 1. prepareWorktreeRemoval: a thread mid-turn is named and left running; without
    // requireIdle it is stopped, and its agent has exited by the time the answer comes.
    let session = host.sessionForSubagent(child)
    session.send("hold")
    t.expect(rig.wait { session.isBusy && FakeAgentRig.alive(session.agentPID) }, "the child is mid-turn")
    let pid = session.agentPID
    t.eq(prepare([child.id, inherited.id], requireIdle: true), .busy(child.id))
    t.expect(session.isBusy && FakeAgentRig.alive(pid), "a busy answer stops nothing")
    t.eq(prepare([child.id], requireIdle: false), .ready)
    t.expect(!FakeAgentRig.alive(pid), "the agent has exited when the host answers ready")
    t.expect(!session.isBusy && !session.isConnected)
    t.eq(prepare([inherited.id], requireIdle: true), .ready)  // no session at all

    // …and a setup still running for one of them has ended.
    if Tmux.available {
      let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
      let setupDst = scratchDir("removal-setup")
      let confDir = URL(fileURLWithPath: scratchDir("removal-setup-tmux"))
      defer {
        Shell.run(["tmux", "-L", socket, "kill-server"])
        try? fm.removeItem(atPath: setupDst)
        try? fm.removeItem(at: confDir)
      }
      if let folder = FreshWorktrees.Folder(setupDst) {
        let setupThread = UUID()
        WorktreeSetupRuns.start(thread: setupThread, setup: WorktreeSetup(command: "sleep 60"), from: repo,
          to: setupDst, folder: folder, session: Tmux.threadSessionName(setupThread), socket: socket,
          confDir: confDir) { _ in }
        t.expect(WorktreeSetupRuns.isRunning(setupThread), "setup is running")
        t.eq(prepare([setupThread], requireIdle: true), .ready)
        t.expect(!WorktreeSetupRuns.isRunning(setupThread), "the setup ended before ready")
      } else {
        t.fail("setup folder identity")
      }
    }

    // 2. A removal under way: one per checkout, its thread takes no messages, and a delete or
    // the window's own removal waits for it.
    write(childWT, "dirty.txt", "uncommitted\n")
    var occupant = try occupy(childWT, seconds: 3)
    let removing = startCall(a, "finish_agent_worktree", ["subagent_id": id(child), "action": "remove"])
    t.expect(rig.wait { coordinator.isRemovingWorktree(of: child) }, "the removal is under way")
    let again = finishCall(t, rig, b, "finish_agent_worktree", ["subagent_id": id(child), "action": "remove"])
    t.expect(again.isError && again.text.contains("already being removed"), again.text)
    let message = finishCall(t, rig, b, "send_to_agent", ["subagent_id": id(child), "message": "hi", "wait": false])
    t.expect(message.isError && message.text.contains("being removed"), message.text)
    t.expect(!session.isConnected && !session.isBusy, "the refused message started nothing")
    // A thread working inside the checkout counts too, and other threads aren't held up.
    t.expect(coordinator.isRemovingWorktree(of: subagent("inside", cwd: childWT + "/sub", worktree: false)))
    var unrelatedDone = false
    Task { @MainActor in
      await coordinator.waitForWorktreeRemovals(for: [UUID()])
      unrelatedDone = true
    }
    t.expect(rig.wait(2) { unrelatedDone }, "a waiter for other threads returns at once")
    t.expect(coordinator.isRemovingWorktree(of: child), "…while the removal still runs")
    var deleteWaited: Bool?
    Task { @MainActor in
      await coordinator.waitForWorktreeRemovals(for: [child.id])
      deleteWaited = !fm.fileExists(atPath: childWT)
    }
    let windowPrep = prepare([child.id], requireIdle: false)
    t.eq(windowPrep, .ready)
    t.expect(!fm.fileExists(atPath: childWT), "the window's prepare returned only after the removal")
    t.expect(rig.wait(15) { removing.done && deleteWaited != nil }, "the removal finished")
    t.eq(deleteWaited, true)
    t.expect(!removing.isError, removing.text)
    let removedReply = removing.payload
    t.eq(removedReply?["removed"]?.bool, true)
    let saved = removedReply?["saved_uncommitted_branch"]?.string
    t.expect(saved?.hasPrefix("walrus-wt-delete") == true, "dirty work saved: \(removing.text)")
    t.eq(host.removed.count, 1)
    t.eq(host.removed.first?.thread.id, child.id)
    t.eq(host.removed.first?.path, childWT)
    t.eq(host.removed.first?.savedBranch, saved)
    t.expect(!coordinator.isRemovingWorktree(of: child))
    occupant.waitUntilExit()

    // Afterwards: no message gets through, status says so, and a second removal is a no-op.
    let late = finishCall(t, rig, a, "send_to_agent", ["subagent_id": id(child), "message": "hi"])
    t.expect(late.isError && late.text.contains("was removed") && late.text.contains("feat/child"), late.text)
    let status = finishCall(t, rig, a, "agent_status", ["subagent_id": id(child)])
    t.eq(status.payload?["worktree_removed"]?.bool, true)
    let twice = finishCall(t, rig, a, "finish_agent_worktree", ["subagent_id": id(child), "action": "remove"])
    t.eq(twice.payload?["already_removed"]?.bool, true)
    t.eq(host.removed.count, 1)

    // 3. A nested worktree inside the checkout, its cwd moved elsewhere, still holds it.
    let secondWT = try worktree("feat/second")
    let second = subagent("second", cwd: secondWT, worktree: true)
    var nested = subagent("nested", cwd: repo, worktree: true)
    nested.worktreePath = secondWT + "/.nested/wt"
    host.threads += [second, nested]
    let blocked = finishCall(t, rig, a, "finish_agent_worktree", ["subagent_id": id(second), "action": "remove"])
    t.expect(blocked.isError && blocked.text.contains("uses this checkout") && blocked.text.contains("nested"), blocked.text)
    t.expect(fm.fileExists(atPath: secondWT))
    host.threads.removeAll { $0.id == nested.id }

    // 4. Every check is made again after the waits. A thread that started working in the
    // checkout meanwhile keeps it…
    occupant = try occupy(secondWT, seconds: 2)
    let raced = startCall(a, "finish_agent_worktree", ["subagent_id": id(second), "action": "remove"])
    t.expect(rig.wait { coordinator.isRemovingWorktree(of: second) })
    let newcomer = subagent("newcomer", cwd: secondWT + "/pkg", worktree: false)
    host.threads.append(newcomer)
    t.expect(rig.wait(15) { raced.done })
    t.expect(raced.isError && raced.text.contains("uses this checkout") && raced.text.contains("kept"), raced.text)
    t.expect(fm.fileExists(atPath: secondWT), "kept for the newcomer")
    t.eq(host.removed.count, 1)
    occupant.waitUntilExit()
    host.threads.removeAll { $0.id == newcomer.id }

    // …and so does a delete of the thread itself.
    occupant = try occupy(secondWT, seconds: 2)
    let orphaned = startCall(a, "finish_agent_worktree", ["subagent_id": id(second), "action": "remove"])
    t.expect(rig.wait { coordinator.isRemovingWorktree(of: second) })
    host.threads.removeAll { $0.id == second.id }
    t.expect(rig.wait(15) { orphaned.done })
    t.expect(orphaned.isError && orphaned.text.contains("deleted or moved"), orphaned.text)
    t.expect(fm.fileExists(atPath: secondWT), "a deleted thread's checkout is left to the delete")
    t.eq(host.removed.count, 1)
    occupant.waitUntilExit()

    // 5. A subagent that inherited its parent's folder fails at once once that worktree is
    // gone, instead of queueing a start that can only fail.
    try git(repo, ["worktree", "remove", "--force", parentWT])
    let stranded = finishCall(t, rig, a, "send_to_agent", ["subagent_id": id(inherited), "message": "hi"])
    t.expect(stranded.isError && stranded.text.contains("can't continue") && stranded.text.contains("no longer exists"),
      stranded.text)
    t.expect(host.sessions[inherited.id] == nil, "no session was made for it")
    let strandedStatus = finishCall(t, rig, a, "agent_status", ["subagent_id": id(inherited)])
    t.eq(strandedStatus.payload?["worktree_removed"]?.bool, true)
    t.eq(strandedStatus.payload?["is_worktree"], nil)
    // A worktree subagent whose subdirectory alone is gone gets the folder wording.
    let thirdWT = try worktree("feat/third")
    var third = subagent("third", cwd: thirdWT, worktree: true)
    third.cwd = thirdWT + "/gone"
    host.threads.append(third)
    let subdir = finishCall(t, rig, a, "send_to_agent", ["subagent_id": id(third), "message": "hi"])
    t.expect(subdir.isError && subdir.text.contains("The folder") && subdir.text.contains("/gone"), subdir.text)

    // 6. A session whose folder is gone refuses before installing an adapter.
    // Its PATH has no node or npm, so a regression fails on the runtime check, never reaching the network.
    let npmSpec = AgentSpec(id: "npm", name: "Needs Install", command: ["$ADAPTERS/none"], env: ["PATH": rig.dir.path],
      npmPackage: "walrus-test-never")
    let missing = ThreadSession(
      thread: ThreadInfo(projectID: projectID, agent: "npm", cwd: rig.dir.appendingPathComponent("nope").path), spec: npmSpec)
    missing.adapterInstallDir = rig.dir.appendingPathComponent("adapters")
    var sawInstall = false
    missing.connect()
    t.expect(rig.wait {
      sawInstall = sawInstall || missing.installingAdapter
      return missing.status == .error
    }, "a missing folder fails the connect")
    t.expect(missing.lastError?.contains("no longer exists") == true, missing.lastError ?? "")
    t.expect(!sawInstall, "no adapter install was started")
  }
}

/// `SessionHostFeature.worktreeControl` across the socket: the host's prepare answers,
/// `worktreeRemovedNotices` for windows that list it, and both kinds of older peer.
private func worktreeControlHostTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let fm = FileManager.default
    let repo = makeRepo()
    let wtRoot = scratchDir("host-removal-wts")
    defer {
      removeCheckout(repo)
      try? fm.removeItem(atPath: wtRoot)
    }
    write(repo, "a.txt", "x\n")
    try gitCommit(repo, "init")

    let helper = Bundle.main.executableURL!
    let store = makeStore(in: rig.dir)
    let handoffs = rig.dir.appendingPathComponent("handoffs")
    let hostBridge = "/tmp/walrus-wtc-\(UUID().uuidString.prefix(8)).sock"
    let pidfile = rig.dir.appendingPathComponent("agent.pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
    var config = WalrusConfig(agents: [spec])
    config.subagentsEnabled = true
    config.subagentAutoApprove = true
    config.worktreeRoot = wtRoot
    let project = Project(name: "Repo", path: repo)
    let parent = ThreadInfo(projectID: project.id, agent: "fake", title: "Parent", cwd: repo)
    store.seed(project, [parent])

    let mirrors = Mirrors()
    var notices: [WorktreeRemovedNotice] = []
    @MainActor func open(hostFeatures: [String]? = nil, windowFeatures: [String]? = nil) throws -> SessionHostClient {
      mirrors.sessions.removeAll()
      let c = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: hostBridge,
        guiBuild: "1", hostFeatures: hostFeatures, windowFeatures: windowFeatures)
      mirrors.serve(c) { config.agent($0.agent) }
      c.onWorktreeRemovedNotice = { notices.append($0) }
      try c.start()
      try c.configure(config, projects: [project])
      c.startDrain()
      return c
    }
    @MainActor func prepare(_ c: SessionHostClient, _ ids: Set<UUID>, requireIdle: Bool) -> WorktreeRemovalPrep? {
      var out: WorktreeRemovalPrep?
      Task { @MainActor in out = await c.prepareWorktreeRemoval(ids: ids, requireIdle: requireIdle) }
      t.expect(rig.wait(30) { out != nil }, "prepareWorktreeRemoval answered")
      return out
    }
    let keys = SubagentBridgeServer(socketPath: hostBridge, keyFileURL: rig.dir.appendingPathComponent("bridge.key"))
    /// Spawns a worktree subagent through the host and removes its worktree again.
    @MainActor func spawnAndRemove(_ title: String) throws -> (id: UUID, path: String)? {
      let mcp = SubagentBridgeClient(socketPath: hostBridge, token: keys.token(for: parent.id))
      try mcp.connect()
      defer { mcp.close() }
      let spawned = finishCall(t, rig, mcp, "spawn_agent", [
        "agent": "fake", "title": .string(title), "prompt": "hi", "workspace": "worktree", "wait": true,
      ])
      guard let raw = spawned.payload?["subagent_id"]?.string, let id = UUID(uuidString: raw),
        let path = spawned.payload?["worktree_path"]?.string
      else {
        t.fail("spawn failed: \(spawned.text)")
        return nil
      }
      t.expect(fm.fileExists(atPath: path))
      let removed = finishCall(t, rig, mcp, "finish_agent_worktree", ["subagent_id": .string(raw), "action": "remove"])
      t.eq(removed.payload?["removed"]?.bool, true)
      t.expect(!fm.fileExists(atPath: path), "removed: \(removed.text)")
      return (id, path)
    }

    // A host from before the feature is never sent the request.
    let older = try open(hostFeatures: [])
    t.eq(prepare(older, [parent.id], requireIdle: true), .unsupported)
    try older.quit()

    let current = try open()
    defer { try? current.quit() }
    t.eq(prepare(current, [], requireIdle: true), .ready)
    // A removal by an agent reaches the window that lists the feature.
    if let removed = try spawnAndRemove("Removed") {
      t.expect(rig.wait { notices.contains { $0.thread.id == removed.id } }, "the notice is delivered: \(notices)")
      t.eq(notices.first?.path, removed.path)
      t.eq(notices.first?.thread.isWorktree, true)
      t.eq(notices.first?.savedBranch, nil)  // nothing uncommitted
    }
    // A busy thread is named and left running; without requireIdle the host stops it and
    // answers once its agent has exited.
    let mirror = current.sessionForDelivery!(parent)!
    mirror.send("hold")
    t.expect(rig.wait { mirror.isBusy && FakeAgentRig.alive(mirror.agentPID) }, "the parent is mid-turn")
    let pid = mirror.agentPID
    t.eq(prepare(current, [parent.id], requireIdle: true), .busy(parent.id))
    current.settle()
    t.expect(mirror.isBusy && FakeAgentRig.alive(pid), "a busy answer stops nothing")
    t.eq(prepare(current, [parent.id], requireIdle: false), .ready)
    t.expect(!FakeAgentRig.alive(pid), "the agent had exited when the host answered")
    t.expect(rig.wait { !mirror.isBusy }, "the mirror shows the stop")
    try current.quit()

    // A window from before the feature gets no notices, and its deliveries keep decoding.
    notices.removeAll()
    let legacyWindow = try open(windowFeatures: SessionHostFeature.all.filter { $0 != SessionHostFeature.worktreeControl.rawValue })
    defer { try? legacyWindow.quit() }
    let unseen = try spawnAndRemove("Unseen")
    t.expect(unseen != nil)
    legacyWindow.settle()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    t.expect(notices.isEmpty, "an older window receives no worktreeRemovedNotices: \(notices)")
    t.expect(unseen.map { mirrors.sessions[$0.id] != nil } == true, "it still receives the subagent's delivery")
    // The host still answers its prepare (the host lists the feature).
    t.eq(prepare(legacyWindow, [parent.id], requireIdle: true), .ready)
    try legacyWindow.quit()
  }
}
