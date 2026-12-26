import Foundation
import WalrusCore

/// A window that lost its host: which host it may take over or start, what happens to the chats,
/// and what a host lets go of before a window attaches.
func sessionHostRecoveryTests(_ t: T) throws {
  let start = Date()
  var policy = HostReconnects()
  t.expect(policy.allowsAutomatic(now: start))
  t.expect(!policy.allowsAutomatic(now: start.addingTimeInterval(60)), "a host that fails again is left to the user")
  t.expect(policy.allowsAutomatic(now: start.addingTimeInterval(3600)), "one lost much later is tried again")

  try withFakeAgent(t) { rig in
    let helper = Bundle.main.executableURL!
    let store = makeStore(in: rig.dir)
    let handoffs = rig.dir.appendingPathComponent("handoffs")
    let bridge = "/tmp/walrus-host-test-\(UUID()).sock"
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("agent.pid").path])
    let project = Project(name: "Test", path: rig.dir.path)
    var config = WalrusConfig(agents: [spec])
    config.subagentsEnabled = false
    @MainActor func made(_ title: String, parent: UUID? = nil) -> ThreadInfo {
      ThreadInfo(projectID: project.id, agent: "fake", title: title, cwd: rig.dir.path, parentThreadID: parent)
    }
    let busy = made("Busy"), quiet = made("Quiet"), failed = made("Failed")
    let child = made("Child", parent: busy.id), other = made("Unsaved")
    let all = [busy, quiet, failed, child, other]
    let mirrors = Mirrors()
    @MainActor func save(except skipped: UUID? = nil) {
      var index = AppState()
      index.projects = [project]
      index.threads = all.map { mirrors.sessions[$0.id]?.thread ?? $0 }
      if let i = index.threads.firstIndex(where: { $0.id == skipped }) { index.threads[i].title = "Older" }
      store.save(index)
      store.flush()
    }
    save()
    var losses = 0
    var sockets: [String] = []
    defer { for path in sockets { unlink(path) } }
    @MainActor func open() throws -> SessionHostClient {
      let client = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: bridge, guiBuild: "1")
      mirrors.serve(client) { config.agent($0.agent) }
      client.onFailure = { _ in losses += 1 }
      sockets.append(client.hostSocketPath)
      try client.start()
      try client.configure(config, projects: [project])
      return client
    }
    @MainActor func find(_ client: SessionHostClient, timeout: TimeInterval) -> LostHost? {
      var state: LostHost?
      Task { @MainActor in state = await client.findHost(timeout: timeout) }
      t.expect(rig.wait(20) { state != nil }, "the search ended")
      return state
    }

    // The link drops while the host works on. Silent, it isn't replaced; answering, the same
    // window takes it over with its agent, its question and the chat's rows.
    let first = try open()
    let mirror = first.sessionForDelivery!(busy)!
    mirror.send("perm2")
    t.expect(rig.wait { mirror.permission != nil })
    let agent = mirror.agentPID, rows = mirror.items.count
    guard let host = first.hostPID else { return t.fail("the host's process is known") }
    t.expect(host != getpid() && FakeAgentRig.alive(host))
    kill(host, SIGSTOP)
    first.simulateLostConnection()
    first.linkLost(Array(mirrors.sessions.values), message: "Stopped")
    t.eq(losses, 1)
    t.expect(first.isLost)
    t.eq(mirror.status, .error)
    t.eq(mirror.lastError, "Stopped")
    t.eq(find(first, timeout: 1), .silent)
    let waited = Date()
    first.stopLostHost()
    t.expect(Date().timeIntervalSince(waited) < 5, "a silent host doesn't hold up quitting")
    kill(host, SIGCONT)
    // The stop it was sent meanwhile may land: it was asked to stop, so start over.
    t.expect(rig.wait { !FakeAgentRig.alive(agent) }, "the queued stop still stops its agents")
    t.eq(find(first, timeout: 10), .gone)
    try first.letGo()

    let second = try open()
    t.expect(!second.reattached)
    second.reconnect(Array(mirrors.sessions.values))
    t.expect(rig.wait { mirror.isConnected && mirror.status == .idle }, "a new host reconnects the chat")
    t.eq(mirror.lastError, nil)
    t.eq(mirror.permission, nil)
    t.expect(mirror.items.count >= rows)
    mirror.send("perm2")
    t.expect(rig.wait { mirror.permission != nil })
    let working = mirror.agentPID, secondHost = second.hostPID
    second.simulateLostConnection()
    second.linkLost(Array(mirrors.sessions.values), message: "Stopped")
    t.eq(find(second, timeout: 10), .answering)
    try second.letGo()
    let third = try open()
    t.expect(third.reattached)
    t.eq(third.hostPID, secondHost)
    third.reconnect(Array(mirrors.sessions.values))
    t.eq(mirror.status, .needsInput)
    t.eq(mirror.lastError, nil)
    t.eq(mirror.agentPID, working)
    t.expect(mirror.permission != nil, "the question is still there to answer")
    mirror.respond(optionID: "deny")
    t.expect(rig.wait { mirror.permission != nil }, "the second question replaces the first")
    mirror.respond(optionID: "allow")
    t.expect(rig.wait { mirror.status == .idle })
    t.eq(mirror.items.last { $0.kind == .assistant }?.text, "a=deny,7=allow")

    // Quiet chats are left out of the next window's attach; the rest are not.
    for info in all where info.id != busy.id {
      let s = third.sessionForDelivery!(info)!
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && s.items.contains { $0.kind == .assistant } }, info.title)
      s.shutdown()
      t.expect(rig.wait { !s.isConnected })
    }
    let crashing = mirrors.sessions[failed.id]!
    crashing.send("crash")
    t.expect(rig.wait { crashing.status == .error }, "a chat with an error")
    mirror.send("perm2")
    t.expect(rig.wait { mirror.permission != nil })
    third.settle()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))  // the last rows reach the disk
    third.settle()
    save(except: other.id)
    let before = mirrors.sessions[quiet.id]!.items
    try third.handOff()
    mirrors.sessions.removeAll()
    let fourth = try open()
    t.expect(fourth.reattached)
    // Left out: only the chat nothing is held for.
    t.eq(Set(mirrors.sessions.keys), Set([busy.id, child.id, failed.id, other.id]))
    fourth.reconnect(Array(mirrors.sessions.values))
    t.expect(mirrors.sessions[failed.id]?.retryItemID != nil, "Retry still works on the host that holds the prompt")
    t.eq(mirrors.sessions[busy.id]?.status, .needsInput)
    // Opened again, it is read from disk and continues.
    let again = fourth.session(quiet, spec: spec, cached: store.loadTranscript(quiet.id))
    mirrors.sessions[quiet.id] = again
    t.eq(again.items.map(\.text), before.map(\.text))
    again.send("hello")
    t.expect(rig.wait { again.status == .idle && again.items.count > before.count })

    // Killed outright: known at once, quitting doesn't wait, and a new host takes over.
    guard let last = mirrors.sessions[busy.id], let doomed = fourth.hostPID else { return t.fail("busy chat") }
    losses = 0
    kill(doomed, SIGKILL)
    t.expect(rig.wait { losses == 1 }, "the loss is reported")
    fourth.linkLost(Array(mirrors.sessions.values), message: "Stopped")
    t.eq(find(fourth, timeout: 10), .gone)
    let quitting = Date()
    fourth.stopLostHost()
    try fourth.letGo()
    t.expect(Date().timeIntervalSince(quitting) < 1.5, "a dead host doesn't hold up quitting")
    let fifth = try open()
    defer { try? fifth.quit() }
    t.expect(!fifth.reattached)
    fifth.reconnect(Array(mirrors.sessions.values))
    t.expect(rig.wait { last.isConnected && last.status == .idle && last.permission == nil })
    t.eq(losses, 1)
  }
}
