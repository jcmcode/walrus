import Foundation
import WalrusCore

/// A real `sshd` on localhost, run as this user with keys, home and known hosts of its own,
/// so nothing in `~/.ssh` is read or written. `body` gets a device that reaches it.
@MainActor
func withLocalSSHServer(_ t: T, _ body: (RemoteDevice, URL) async throws -> Void) async throws {
  let dir = URL(fileURLWithPath: "/tmp/walrus-sshd-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
  let home = dir.appendingPathComponent("home")
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700])
  defer {
    // The agent just stopped can still be writing its last files.
    for _ in 0..<20 where FileManager.default.fileExists(atPath: dir.path) {
      try? FileManager.default.removeItem(at: dir)
      usleep(100_000)
    }
  }
  for key in ["host", "user"] {
    guard Shell.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", dir.appendingPathComponent(key).path]).ok
    else { return t.fail("ssh-keygen failed") }
  }
  let port = Int.random(in: 20000...50000)
  try """
    Port \(port)
    ListenAddress 127.0.0.1
    HostKey \(dir.path)/host
    AuthorizedKeysFile \(dir.path)/user.pub
    PidFile none
    UsePAM no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    StrictModes no
    SetEnv HOME=\(home.path) CODEX_HOME=\(NSHomeDirectory())/.codex
    """.write(to: dir.appendingPathComponent("sshd_config"), atomically: true, encoding: .utf8)
  try """
    UserKnownHostsFile \(dir.path)/known_hosts
    GlobalKnownHostsFile /dev/null
    IdentityAgent none
    """.write(to: dir.appendingPathComponent("ssh_config"), atomically: true, encoding: .utf8)
  let ssh = dir.appendingPathComponent("ssh")
  try "#!/bin/sh\nexec /usr/bin/ssh -F \(dir.path)/ssh_config \"$@\"\n".write(to: ssh, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)

  let server = Process()
  server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
  server.arguments = ["-D", "-e", "-f", dir.appendingPathComponent("sshd_config").path]
  server.standardError = try? FileHandle(forWritingTo: {
    let log = dir.appendingPathComponent("sshd.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    return log
  }())
  try server.run()
  defer { server.terminate() }
  RemoteCommand.testExecutable = ssh.path
  defer { RemoteCommand.testExecutable = nil }
  try await Task.sleep(for: .milliseconds(500))
  try await body(RemoteDevice(name: "Test box", destination: "\(NSUserName())@127.0.0.1", port: port,
    identityFile: dir.appendingPathComponent("user").path), home)
}

/// `WALRUS_LIVE=1`: a device without Node.js gets one from nodejs.org, for the relay.
func remoteNodeLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else { return print("  (skipped; set WALRUS_LIVE=1)") }
  try withDirectory("remote-node") { home in
    let spec = AgentSpec(id: "cat", name: "Cat", command: ["cat"])
    let script = try RemoteCommand.launch(spec, path: home.path, device: "Test box", slot: "a")
    for (run, installs) in [(1, true), (2, false)] {
      let r = Shell.run(["/usr/bin/env", "-i", "HOME=\(home.path)", "PATH=/usr/bin:/bin", "/bin/sh", "-c", script], timeout: 120)
      t.expect(r.ok, "run \(run): \(r.status) \(r.stderr)")
      t.eq(r.stderr.contains("walrus-status: installing"), installs)
    }
    let node = try String(contentsOf: home.appendingPathComponent(".walrus/node.path"), encoding: .utf8)
    print("  node:", Shell.run([node.trimmingCharacters(in: .newlines) + "/bin/node", "--version"]).stdout)
  }
}

/// `WALRUS_LIVE=1`: Git between this Mac and a device through the real `ssh` and `sshd`.
func remoteGitLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else { return print("  (skipped; set WALRUS_LIVE=1)") }
  var done = false
  Task { @MainActor in
    defer { done = true }
    do { try await withLocalSSHServer(t) { device, home in
      guard let key = RemoteConnection.unknownHostKey(of: device) else { return t.fail("no host key question") }
      if let e = RemoteConnection.trust(key, of: device) { return t.fail(e.message) }
      let repo = home.deletingLastPathComponent().appendingPathComponent("mac repo")
      try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
      try git(repo, "init", "-q", "-b", "main")
      try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
      try git(repo, "add", "a.txt")
      try git(repo, "commit", "-q", "-m", "one")
      // An empty server folder becomes a copy, a task gets its own worktree there, and its
      // commit comes back.
      let copy = try RemoteGit.createCopy(of: repo.path, on: device, folder: "~/work/it's a copy").get()
      let wt = try RemoteGit.createWorktree(repo: repo.path, copy: copy, device: device, branch: "walrus/task", skills: nil).get()
      let there = URL(fileURLWithPath: wt.path)
      try "two\n".write(to: there.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
      let early = RemoteGit.fetch(branch: wt.branch, from: device, copy: copy, into: repo.path, requiringClean: wt)
      if case .success = early { t.fail("uncommitted work was left behind silently") }
      try git(there, "commit", "-qam", "two")
      t.eq(try RemoteGit.status(of: wt, on: device).get().commits.map(\.subject), ["two"])
      let sha = try RemoteGit.fetch(branch: wt.branch, from: device, copy: copy, into: repo.path, requiringClean: wt).get()
      t.eq(Git.resolveCommit(repo.path, ref: "walrus/task"), sha)
      t.eq(try String(contentsOf: repo.appendingPathComponent("a.txt"), encoding: .utf8), "one\n")
      try "three\n".write(to: there.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
      let saved = try RemoteGit.removeWorktree(wt, on: device).get()
      t.expect(saved?.hasPrefix("walrus-wt-delete-") == true, saved ?? "nothing saved")
      t.expect(!FileManager.default.fileExists(atPath: wt.path))
    } } catch { t.fail("\(error)") }
  }
  t.expect(spin(90) { done }, "timed out")
}

/// `WALRUS_LIVE=1`: a whole remote chat, through OpenSSH and the real npm adapter.
func remoteLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else { return print("  (skipped; set WALRUS_LIVE=1)") }
  var done = false
  Task { @MainActor in
    defer { done = true }
    do { try await withLocalSSHServer(t) { device, home in
      // Host keys: refused until the user accepts, and only the one they saw.
      if case .failure(let e) = RemoteConnection.check(device, agents: AgentSpec.defaults) { t.eq(e.kind, .unknownHost) }
      else { t.fail("an unknown host was accepted") }
      guard let key = RemoteConnection.unknownHostKey(of: device) else { return t.fail("no host key question") }
      RemoteConnection.trust(RemoteHostKey(fingerprint: "SHA256:" + String(repeating: "A", count: 43), prompt: ""), of: device)
      t.expect(RemoteConnection.unknownHostKey(of: device) != nil, "a different key was trusted")
      RemoteConnection.trust(key, of: device)
      t.expect(RemoteConnection.unknownHostKey(of: device) == nil, "the accepted key wasn't remembered")

      switch RemoteConnection.check(device, agents: AgentSpec.defaults) {
      case .success(let found):
        print("  check:", found)
        t.eq(found.os, "Darwin")
        t.eq(found.home, home.path)
      case .failure(let e): return t.fail(e.message)
      }

      let folder = home.appendingPathComponent("it's a $(touch pwned) folder")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      guard case .success(let listed) = RemoteConnection.folder("~", on: device) else { return t.fail("no listing") }
      t.expect(listed.folders.contains(folder.lastPathComponent), "\(listed)")
      guard case .success(let real) = RemoteConnection.folder(folder.path, on: device) else { return t.fail("no folder") }

      var config = WalrusConfig()
      config.devices = [device]
      config.remoteDevicesEnabled = true
      let project = Project.remote(on: device, folder: real.path, in: home.deletingLastPathComponent())
      try RemoteAnchor.prepare(project)
      @MainActor func session(_ thread: ThreadInfo) -> ThreadSession {
        let s = ThreadSession(thread: thread, spec: config.agent("codex")!)
        s.configurePermissions(config: config, project: project)
        return s
      }
      @MainActor func finish(_ s: ThreadSession, _ what: String) async {
        let end = Date().addingTimeInterval(100)
        while s.isBusy || s.status == .starting, Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
        t.eq(s.status, .idle)
        if let e = s.lastError { t.fail("\(what): \(e)") }
      }
      let first = session(ThreadInfo(projectID: project.id, agent: "codex", cwd: project.path))
      let started = Date()
      first.send("Create a file named made-here.txt containing the word hello in the current folder. Remember the code word PELICAN. Then reply DONE.")
      await finish(first, "first turn")
      print("  first turn: \(Int(Date().timeIntervalSince(started))) s;", first.latestAssistantReply)
      t.expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("made-here.txt").path), "the agent didn't work in the remote folder")
      t.eq(try FileManager.default.contentsOfDirectory(atPath: project.path), [])
      t.expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("pwned").path))

      func adapters() -> Set<String> {
        Set(Shell.run(["/usr/bin/pgrep", "-f", home.path + "/.walrus/relay-.* serve "]).stdout.split(separator: "\n").map(String.init))
      }
      // The connection dies under it: the same agent carries on when the link is back.
      let before = adapters()
      t.expect(!before.isEmpty, "no agent found")
      Shell.run(["/usr/bin/pkill", "-KILL", "-P", String(first.agentPID ?? 0)])
      let dropped = Date().addingTimeInterval(5)
      while !first.isOffline, Date() < dropped { try await Task.sleep(for: .milliseconds(20)) }
      t.expect(first.isOffline, "the drop wasn't noticed")
      first.send("What was the code word? Reply with only that word.")
      await finish(first, "after the drop")
      t.expect(first.latestAssistantReply.contains("PELICAN"), first.latestAssistantReply)
      t.eq(adapters(), before)

      // Walrus quits mid-turn (or the laptop is closed for good). The agent finishes anyway,
      // and the next Walrus shows what it did.
      first.send("Run the shell command `sleep 6`, wait for it, then create a file named late.txt containing ok, then reply with only LATE-DONE.")
      let begun = Date().addingTimeInterval(30)
      while first.items.last?.kind == .user, Date() < begun { try await Task.sleep(for: .milliseconds(100)) }
      first.terminateNow()
      let late = folder.appendingPathComponent("late.txt").path
      t.expect(!FileManager.default.fileExists(atPath: late), "it finished before we quit")
      let gone = Date().addingTimeInterval(60)
      while !FileManager.default.fileExists(atPath: late), Date() < gone { try await Task.sleep(for: .milliseconds(200)) }
      t.expect(FileManager.default.fileExists(atPath: late), "the agent stopped with Walrus")
      let second = ThreadSession(thread: first.thread, spec: config.agent("codex")!, cachedItems: first.items)
      second.configurePermissions(config: config, project: project)
      second.connect()
      await finish(second, "the next launch")
      t.expect(second.latestAssistantReply.contains("LATE-DONE"), second.latestAssistantReply)
      print("  rows after relaunch:", second.items.map { "\($0.kind.rawValue)" }.joined(separator: " "))
      await second.terminate()
      let end = Date().addingTimeInterval(5)
      while !adapters().isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(100)) }
      t.eq(adapters(), [])
    } } catch { t.fail("\(error)") }
  }
  t.expect(spin(240) { done }, "timed out")
}
