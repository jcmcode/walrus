import Foundation
import WalrusCore

func statusLifecycleTests(_ t: T) throws {
  let project = Project(name: "Example", path: "/tmp/example")
  let user = ThreadInfo(projectID: project.id, agent: "codex", cwd: project.path)
  var helper = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/tmp/status")
  helper.isStatusAgent = true
  var planner = ThreadInfo(projectID: UUID(), agent: "codex", cwd: "/tmp/planner")
  planner.isRamblePlanner = true

  var feed = NotificationFeed()
  for thread in [user, helper, planner] {
    feed.add(AppNotification(kind: .needsInput, title: "Waiting", threadID: thread.id))
  }
  var queried: [UUID] = []
  let activity = ProjectActivity.summarize(
    threads: [user, helper, planner],
    state: { id in
      queried.append(id)
      return (true, .needsInput)
    }, notifications: feed)
  t.eq(queried, [user.id])
  t.eq(activity, [project.id: ProjectActivity(running: 1, needsInput: 1, unread: 1)])

  var spaces = ProjectSpaces(active: project.id)
  for var hidden in [helper, planner] {
    hidden.projectID = project.id
    spaces.remove(thread: hidden) {
      t.fail("Deleting a hidden helper looked for a workspace fallback")
      return user.id
    }
    t.eq(spaces.current.root, nil)
  }
  let other = ThreadInfo(projectID: project.id, agent: "codex", cwd: project.path)
  spaces.open(other.id, in: project.id)
  spaces.remove(thread: other) { user.id }
  t.eq(spaces.current.active, user.id)
  // Closed on purpose: archiving a chat that isn't on screen doesn't open another.
  var closed = ProjectSpaces(active: project.id)
  closed.remove(thread: other) { user.id }
  t.eq(closed.current.root, nil)

  MainActor.assumeIsolated {
    let spec = AgentSpec(id: helper.agent, name: "Test agent", command: [])
    let session = ThreadSession(thread: helper, spec: spec)
    session.configurePermissions(config: WalrusConfig(agents: [spec]), projectPath: project.path)
    t.expect(session.preferReadOnlyMode)
    t.expect(!session.preferAutoMode && !session.autoApprovePermissions && !session.autoApproveWalrusTools)
    t.eq(session.extraReadRoots, [project.path])
  }
}

/// Isolated runs must fail before the installer creates a manifest or invokes npm.
func adapterInstallGuardTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-install-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  // A refused install fails with the reason and never reaches npm (the binary is missing).
  let spec = AgentSpec(id: "fake", name: "Fake", command: [dir.appendingPathComponent("missing-bin").path],
    env: ["PATH": dir.path], npmPackage: "fake-acp")
  AdapterInstaller.refuseInstalls("isolated")
  defer { AdapterInstaller.refuseInstalls(nil) }
  var message = ""
  let done = DispatchSemaphore(value: 0)
  Task.detached {
    do { try await AdapterInstaller.ensure(spec, dir: dir) } catch { message = "\(error)" }
    done.signal()
  }
  done.wait()
  t.eq(message, "isolated")
  t.expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path))
}

/// Status can use a ready adapter while another package installs. It must never start or join npm.
func statusAdapterSessionTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    try statusAgentScript.write(to: rig.script, atomically: true, encoding: .utf8)
    let fm = FileManager.default
    let dir = rig.dir.appendingPathComponent("adapters")
    let adapter = dir.appendingPathComponent("fake-acp")
    let release = dir.appendingPathComponent("release")
    func stub(_ name: String, _ script: String) throws {
      let url = rig.dir.appendingPathComponent(name)
      try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    try stub("node", "echo v22.0.0")
    // Like npm, publish the executable before finishing the rest of the install.
    // A wrapper, not a symlink: /usr/bin/python3 is an xcrun shim that dispatches on its
    // invoked name, so a link called fake-acp makes macOS offer to install the developer tools.
    try stub("npm", """
      printf '#!/bin/sh\\nexec %s "$@"\\n' \(Shell.quote(Shell.quote(rig.python))) > fake-acp.tmp || exit 1
      /bin/chmod +x fake-acp.tmp && /bin/mv fake-acp.tmp fake-acp || exit 1
      for attempt in $(/usr/bin/jot 400); do
        [ -e release ] && exit 0
        /bin/sleep 0.05
      done
      exit 1
      """)
    @MainActor func session(ready: Bool = false, status: Bool = false, planner: Bool = false) -> ThreadSession {
      let (s, _) = rig.session()
      var spec = s.spec
      spec.command[0] = ready ? rig.python : adapter.path
      spec.npmPackage = ready ? "ready-acp" : "fake-acp"
      spec.env["PATH"] = rig.dir.path
      s.updateSpec(spec)
      s.adapterInstallDir = dir
      s.updateThread {
        $0.isStatusAgent = status
        $0.isRamblePlanner = planner
      }
      s.configurePermissions(config: WalrusConfig(agents: [spec]), projectPath: nil)
      return s
    }
    @MainActor func expectMissing() {
      let s = session(status: true)
      defer { s.terminateNow() }
      var errors: [String] = []
      s.onError = { _, message in errors.append(message) }
      s.send("hello")
      t.expect(rig.wait { !errors.isEmpty }, "Status reports the missing adapter")
      t.eq(errors, ["Fake's adapter isn't installed yet. Open a thread with it once, then run Status."])
      t.eq(s.status, .error)
      t.expect(s.agentPID == nil && s.queued.isEmpty)
    }
    expectMissing()
    t.expect(!fm.fileExists(atPath: dir.path))

    let planner = session(planner: true)
    defer { planner.terminateNow() }
    planner.connect()
    // Always release the stub, including when a regression prevents the expected callback.
    defer { try? Data().write(to: release) }
    guard rig.wait(10, { fm.isExecutableFile(atPath: adapter.path) }) else {
      return t.fail("Ramble didn't install its adapter")
    }
    expectMissing()
    for status in [false, true] {
      let ready = session(ready: true, status: status)
      defer { ready.terminateNow() }
      ready.send("hello")
      let reply = status ? "plan small low" : "auto small low"
      t.expect(rig.wait { ready.latestAssistantReply == reply }, "ready adapter runs during an unrelated install")
    }
    t.expect(planner.installingAdapter)
    try Data().write(to: release)
    t.expect(rig.wait { !planner.installingAdapter })
    t.expect(!AdapterInstaller.needsInstall(planner.spec, dir: dir))
  }
}
