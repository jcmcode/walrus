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
    @MainActor func chat(_ title: String, parent: UUID? = nil) -> ThreadInfo {
      ThreadInfo(projectID: project.id, agent: "fake", title: title, cwd: rig.dir.path, parentThreadID: parent)
    }
    let busy = chat("Busy"), quiet = chat("Quiet"), failed = chat("Failed")
    let child = chat("Child", parent: busy.id), other = chat("Unsaved")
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
    @MainActor func made(reattaching lost: SessionHostClient? = nil, helper: URL = helper) throws -> SessionHostClient {
      let client = try SessionHostClient(helper: helper, store: store, handoffs: handoffs, bridgePath: bridge,
        guiBuild: "1", reattaching: lost)
      mirrors.serve(client) { config.agent($0.agent) }
      client.onFailure = { _ in losses += 1 }
      sockets.append(client.hostSocketPath)
      return client
    }
    @MainActor func open() throws -> SessionHostClient {
      let client = try made()
      try client.start()
      try client.configure(config, projects: [project])
      return client
    }
    /// As a window in use does it. Nil: started, configured and (unless told not to) taken on.
    @MainActor func startError(_ client: SessionHostClient, activate: Bool = true, timeout: TimeInterval = 30) -> Error? {
      var result: Result<Void, Error>?
      Task { @MainActor in
        do {
          try await client.startAndConfigure(config, projects: [project])
          if activate { client.activate() }
          result = .success(())
        }
        catch { result = .failure(error) }
      }
      t.expect(rig.wait(timeout) { result != nil }, "the start ended")
      if case .failure(let error)? = result { return error }
      return nil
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
    first.letGo()

    // A host may exit after the recovery record was read but before attach.
    // start() drains the failed request itself. Only its caller retries startup.
    let stale = try made(reattaching: first)
    do {
      try stale.start()
      t.fail("attached to a host that had exited")
    } catch {
      t.expect(stale.isLost)
      t.expect(losses == 1, "a failed attach must not trigger a second reconnect")
    }
    stale.discard()

    // A new host whose client is given up goes with it, or the next try would leave two.
    let unused = try made()
    t.expect(startError(unused) == nil)
    let unusedHost = unused.hostPID
    t.expect(FakeAgentRig.alive(unusedHost))
    unused.discard()
    t.expect(rig.wait { !unused.isHostRunning }, "an unused new host is ended")
    t.eq(find(first, timeout: 10), .gone)

    let second = try made()
    t.expect(startError(second) == nil)
    t.expect(!second.reattached)
    second.reconnect(Array(mirrors.sessions.values))
    t.expect(rig.wait { mirror.isConnected && mirror.status == .idle }, "a new host reconnects the chat")
    t.eq(mirror.lastError, nil)
    t.eq(mirror.permission, nil)
    t.expect(mirror.items.count >= rows)
    mirror.send("perm2")
    t.expect(rig.wait { mirror.permission != nil })
    let working = mirror.agentPID, secondHost = second.hostPID
    // A request still waiting on the old link fails, and that is applied, before a new one is up.
    let quietMirror = second.sessionForDelivery!(quiet)!
    kill(secondHost ?? 0, SIGSTOP)
    quietMirror.updateThread { $0.title = "Quiet, renamed" }
    _ = rig.wait(0.3) { false }
    second.simulateLostConnection()
    second.linkLost(Array(mirrors.sessions.values), message: "Stopped")
    t.eq(quietMirror.lastError, nil)
    let letting = Date()
    second.letGo()
    t.expect(Date().timeIntervalSince(letting) < 0.9, "giving up a link doesn't wait for its answers")
    t.expect(quietMirror.lastError != nil, "the waiting request failed at once")
    kill(secondHost ?? 0, SIGCONT)
    t.eq(find(second, timeout: 10), .answering)
    // A try that fails midway, with the recovery record gone too, leaves the host running and the
    // way back to it open. No other host is started: this helper couldn't run.
    try FileManager.default.removeItem(at: handoffs)
    try FileManager.default.createDirectory(at: handoffs, withIntermediateDirectories: true)
    let nowhere = URL(fileURLWithPath: "/nonexistent")
    let halfway = try made(reattaching: second, helper: nowhere)
    kill(secondHost ?? 0, SIGSTOP)
    var failure: Error?
    Task { @MainActor in
      do { try await halfway.startAndConfigure(config, projects: [project]) } catch { failure = error }
    }
    _ = rig.wait(0.3) { false }
    halfway.discard()
    t.expect(rig.wait { failure != nil }, "a try given up ends")
    t.expect(second.isHostRunning)
    kill(secondHost ?? 0, SIGCONT)
    t.eq(find(second, timeout: 10), .answering)
    // One that got all the way but wasn't taken on has changed nothing in the window either.
    let unwanted = try made(reattaching: second)
    t.expect(startError(unwanted, activate: false) == nil)
    t.eq(mirror.status, .error)
    t.eq(mirror.lastError, "Stopped")
    let beforeActivation = losses
    unwanted.simulateLostConnection()
    unwanted.settle()
    t.expect(unwanted.isLost)
    t.expect(losses == beforeActivation, "a pending reconnect can't report a live disconnect")
    unwanted.activate()
    t.eq(mirror.status, .error)
    unwanted.discard()
    t.eq(find(second, timeout: 10), .answering)
    let third = try made(reattaching: second)
    t.expect(startError(third) == nil)
    t.expect(third.reattached)
    let records = try FileManager.default.contentsOfDirectory(at: handoffs, includingPropertiesForKeys: nil)
    t.eq(records.count, 1)
    if let record = records.first { t.expectPrivateFile(record) }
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

    // A new host has no failed prompt: this chat must offer no Retry and count as waiting for none.
    let stuck = mirrors.sessions[failed.id]
    t.expect(stuck?.retryItemID != nil)

    // A control that doesn't get through shows an error, until there is a host again.
    let unlucky = mirrors.sessions[other.id]

    // Killed outright: known at once, quitting doesn't wait, and a new host takes over.
    guard let last = mirrors.sessions[busy.id], let doomed = fourth.hostPID else { return t.fail("busy chat") }
    losses = 0
    kill(doomed, SIGKILL)
    t.expect(rig.wait { losses == 1 }, "the loss is reported")
    fourth.linkLost(Array(mirrors.sessions.values), message: "Stopped")
    unlucky?.updateThread { $0.title = "Too late" }
    t.expect(rig.wait { unlucky?.status == .error })
    t.eq(find(fourth, timeout: 10), .gone)
    let quitting = Date()
    fourth.stopLostHost()
    fourth.letGo()
    t.expect(Date().timeIntervalSince(quitting) < 1.5, "a dead host doesn't hold up quitting")
    let fifth = try open()
    defer { try? fifth.quit() }
    t.expect(!fifth.reattached)
    fifth.reconnect(Array(mirrors.sessions.values))
    t.expect(rig.wait { last.isConnected && last.status == .idle && last.permission == nil })
    t.eq(losses, 1)
    t.eq(unlucky?.status, .idle)
    t.eq(unlucky?.lastError, nil)
    t.eq(stuck?.retryItemID, nil)
    t.eq(stuck?.hasPendingPrompts, false)
  }
}
