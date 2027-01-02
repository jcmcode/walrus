import Foundation
import WalrusCore

/// One slow request must not cost the window its host, or hold up the other chats.
func slowSessionHostTests(_ t: T) throws {
  let timedOut: Error = SubagentBridgeServer.BridgeError.timedOut("host/action send")
  t.eq(timedOut.localizedDescription, "No reply to host/action send in time")

  try withFakeAgent(t) { rig in
    let helper = Bundle.main.executableURL!
    let store = makeStore(in: rig.dir)
    let command = [rig.python, rig.script.path, rig.dir.appendingPathComponent("agent.pid").path]
    let quick = AgentSpec(id: "quick", name: "Quick", command: command)
    // Takes the whole grace period to stop, longer than the host lets a window wait.
    let stubborn = AgentSpec(id: "stubborn", name: "Stubborn", command: command + ["--ignore-term", "--linger"])
    let project = Project(name: "Test", path: rig.dir.path)
    var config = WalrusConfig(agents: [quick, stubborn])
    config.subagentsEnabled = false
    let other = ThreadInfo(projectID: project.id, agent: "quick", title: "Other", cwd: rig.dir.path)
    let deleted = ThreadInfo(projectID: project.id, agent: "stubborn", title: "Deleted", cwd: rig.dir.path)
    let removed = ThreadInfo(projectID: project.id, agent: "stubborn", title: "Removed", cwd: rig.dir.path)
    var index = AppState()
    index.projects = [project]
    index.threads = [other, deleted, removed]
    store.save(index)
    store.flush()

    let mirrors = Mirrors()
    let client = try SessionHostClient(helper: helper, store: store,
      handoffs: rig.dir.appendingPathComponent("handoffs"), bridgePath: "/tmp/walrus-host-test-\(UUID()).sock", guiBuild: "1")
    mirrors.serve(client) { config.agent($0.agent) }
    var losses: [String] = []
    client.onFailure = { losses.append($0) }
    defer { unlink(client.hostSocketPath) }
    try client.start()
    try client.configure(config, projects: [project])
    guard let host = client.hostPID else { return t.fail("the host's process is known") }
    let timeout = SessionHostClient.controlTimeout
    defer {
      SessionHostClient.controlTimeout = timeout
      kill(host, SIGCONT)
      client.stopLostHost()
      if FakeAgentRig.alive(host) { kill(host, SIGKILL) }
    }

    let chat = client.sessionForDelivery!(other)!
    chat.connect()
    t.expect(rig.wait { chat.isConnected })
    @MainActor func connected(_ info: ThreadInfo) -> pid_t? {
      let s = client.sessionForDelivery!(info)!
      s.connect()
      t.expect(rig.wait { s.isConnected && s.agentPID != nil }, info.title)
      return s.agentPID
    }

    // Another chat's prompt is answered while the delete still waits for its agent to exit.
    let deletedAgent = connected(deleted)
    var events: [String] = []
    let stopping = client.forget(deleted.id)
    Task { @MainActor in
      await stopping.value
      events.append(FakeAgentRig.alive(deletedAgent) ? "deleted too early" : "deleted")
    }
    client.index([other])
    client.settle()
    t.expect(events.isEmpty, "a slow delete lets later controls through")
    t.expect(rig.wait { !events.isEmpty })
    t.eq(events, ["deleted"])

    // The same for a checkout about to be removed.
    let removedAgent = connected(removed)
    var prep: WorktreeRemovalPrep?
    Task { @MainActor in prep = await client.prepareWorktreeRemoval(ids: [removed.id], requireIdle: false) }
    _ = rig.wait(0.1) { false }
    client.settle()
    t.expect(prep == nil, "the answer waits for the agent, the channel doesn't")
    // Nor may the host retire with that under way.
    t.eq(try client.retireIfIdle(mirrorsIdle: true), false)
    t.expect(rig.wait { prep != nil })
    t.eq(prep, .ready)
    t.expect(!FakeAgentRig.alive(removedAgent))

    // A host that is slow but alive keeps its window.
    t.expect(try !client.retireIfIdle(mirrorsIdle: false), "a busy mirror defers even a current host's retirement")
    var ready: Bool?, silent: Bool?
    var ticked = false
    // A late delivery can make the idle check return immediately. Pause the
    // host and start probing in the same main-actor turn that found it idle,
    // before another drain can get in between.
    Task { @MainActor in
      for _ in 0..<10 {
        if await client.readyForIdleCheck() {
          ready = true
          SessionHostClient.controlTimeout = 0.3
          kill(host, SIGSTOP)
          // Work already queued must get a turn before the probe returns.
          DispatchQueue.main.async { ticked = silent == nil }
          silent = await client.readyForIdleCheck()
          return
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
      ready = false
    }
    t.expect(rig.wait { ready != nil } && ready == true, "a responsive idle host can be checked")
    guard ready == true else { return }
    t.expect(rig.wait { silent != nil } && silent == false, "a silent host is left alone even with no controls queued")
    t.expect(ticked, "the main thread kept processing events while the host was stopped")
    chat.updateThread { $0.title = "Renamed" }
    let start = ProcessInfo.processInfo.systemUptime
    t.eq(try client.retireIfIdle(mirrorsIdle: true), false)
    t.expect(ProcessInfo.processInfo.systemUptime - start < 0.2, "the idle timer mustn't wait on a stalled control")
    var paused: Bool?
    Task { @MainActor in paused = await client.readyForIdleCheck(waitForControls: .milliseconds(100)) }
    t.expect(rig.wait(1.5) { paused != nil } && paused == false, "manual restart gives up on a stalled control")
    _ = rig.wait(1.5) { false }
    t.eq(losses, [])
    var resumed: Bool?
    Task { @MainActor in
      DispatchQueue.main.async { kill(host, SIGCONT) }
      resumed = await client.readyForIdleCheck(waitForControls: .seconds(1))
    }
    t.expect(rig.wait(3) { resumed != nil } && resumed == true,
      "a manual restart lets the main queue finish a control before checking for work")
    client.settle()
    _ = rig.wait(0.3) { false }
    t.eq(losses, [])
    t.eq(chat.lastError, nil)
    t.eq(chat.thread.title, "Renamed")
    chat.send("hello")
    t.expect(rig.wait { chat.status == .idle && chat.items.contains { $0.kind == .assistant } }, "it still works")

    // One that never answers is given up, by the name of what it didn't answer.
    kill(host, SIGSTOP)
    chat.updateThread { $0.title = "Again" }
    t.expect(rig.wait(20) { !losses.isEmpty })
    t.eq(losses, ["No reply to host/action editThread in time"])
  }
}
