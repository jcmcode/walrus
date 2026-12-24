import Foundation
import WalrusCore

private struct CmdResult {
  var status: Int32
  var stdout: String
  var stderr: String
}

/// Runs `exe` directly with an isolated environment and no controlling tty (matching `ssh -T`),
/// capturing stdout and stderr. Uses Python's `start_new_session=True` on a forked child because
/// Swift's `Process` leaves the child attached to the test runner's tty, which stops interactive
/// `zsh -lic` (`STAT=T`).
private func runShell(
  _ exe: String, _ args: [String], env: [String: String], input: Data? = nil, timeout: TimeInterval = 5,
  detached: Bool = false
) throws -> CmdResult {
  let p = Process()
  if detached, let py = Shell.which("python3") {
    p.executableURL = URL(fileURLWithPath: py)
    p.arguments = [
      "-c",
      """
      import sys, subprocess
      rc = subprocess.call(sys.argv[1:], start_new_session=True)
      sys.exit(rc)
      """,
      exe,
    ] + args
  } else {
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
  }
  p.environment = env
  let inPipe = input.map { _ in Pipe() }
  let outPipe = Pipe(), errPipe = Pipe()
  p.standardInput = inPipe ?? FileHandle.nullDevice
  p.standardOutput = outPipe
  p.standardError = errPipe
  var outData = Data(), errData = Data()
  let group = DispatchGroup()
  group.enter()
  DispatchQueue.global().async {
    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    group.leave()
  }
  group.enter()
  DispatchQueue.global().async {
    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    group.leave()
  }
  try p.run()
  if let inPipe, let input {
    try? inPipe.fileHandleForWriting.write(contentsOf: input)
    try? inPipe.fileHandleForWriting.close()
  }
  let exited = DispatchSemaphore(value: 0)
  p.terminationHandler = { _ in exited.signal() }
  if exited.wait(timeout: .now() + timeout) == .timedOut {
    p.terminate()
    _ = exited.wait(timeout: .now() + 1)
    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    _ = exited.wait(timeout: .now() + 1)
  }
  _ = group.wait(timeout: .now() + 2)
  return CmdResult(
    status: p.isRunning ? -1 : p.terminationStatus,
    stdout: String(decoding: outData, as: UTF8.self),
    stderr: String(decoding: errData, as: UTF8.self))
}

// MARK: - remote.model

/// A `node` for tests of the launch script alone: where the relay would start, it runs the
/// agent in its folder directly.
private let relaylessNode = """
  #!/bin/sh
  if [ "$1" = "-p" ]; then echo "22"; exit 0; fi
  if [ "$1" = "--version" ]; then echo "v22.5.0"; exit 0; fi
  [ "$2" = attach ] || exit 1
  cd "$5"; shift 5; exec "$@"
  """

/// Remote devices turned on, with these.
private func remoteConfig(_ devices: [RemoteDevice]) -> WalrusConfig {
  var c = WalrusConfig()
  c.remoteDevicesEnabled = true
  c.devices = devices
  return c
}

func remoteModelTests(_ t: T) throws {
  // RemoteDevice.parse: accepted forms.
  do {
    let plain = RemoteDevice.parse("alice@example.com")
    t.eq(plain?.destination, "alice@example.com")
    t.eq(plain?.port, nil)
    t.eq(plain?.identityFile, nil)

    let alias = RemoteDevice.parse("  devbox  ")
    t.eq(alias?.destination, "devbox")
    t.eq(alias?.port, nil)
    t.eq(alias?.identityFile, nil)

    let pasted = RemoteDevice.parse("ssh -p 2222 -i ~/.ssh/id_ed25519 alice@dev.example")
    t.eq(pasted?.destination, "alice@dev.example")
    t.eq(pasted?.port, 2222)
    t.eq(pasted?.identityFile, "~/.ssh/id_ed25519")

    let attachedPort = RemoteDevice.parse("ssh -p2222 dev.example")
    t.eq(attachedPort?.destination, "dev.example")
    t.eq(attachedPort?.port, 2222)

    let attachedKey = RemoteDevice.parse("-i/tmp/my_key dev.example")
    t.eq(attachedKey?.destination, "dev.example")
    t.eq(attachedKey?.identityFile, "/tmp/my_key")

    let url = RemoteDevice.parse("ssh://alice@dev.example:2200")
    t.eq(url?.destination, "alice@dev.example")
    t.eq(url?.port, 2200)

    let urlBare = RemoteDevice.parse("ssh://dev.example")
    t.eq(urlBare?.destination, "dev.example")
    t.eq(urlBare?.port, nil)

    let urlWithFlagPort = RemoteDevice.parse("ssh -p 3333 ssh://alice@dev.example:2200")
    t.eq(urlWithFlagPort?.destination, "alice@dev.example")
    t.eq(urlWithFlagPort?.port, 3333)

    let login = RemoteDevice.parse("ssh -l bob dev.example")
    t.eq(login?.destination, "bob@dev.example")

    let loginAttached = RemoteDevice.parse("ssh -lbob dev.example")
    t.eq(loginAttached?.destination, "bob@dev.example")

    // Existing user@ in destination is preserved when -l is also given.
    let loginExistingUser = RemoteDevice.parse("ssh -l bob alice@dev.example")
    t.eq(loginExistingUser?.destination, "alice@dev.example")
  }

  // RemoteDevice.parse: refused forms.
  do {
    let badInputs = [
      "",
      "   ",
      "ssh",
      "ssh -o ProxyCommand=id host",
      "ssh -oBatchMode=no host",
      "ssh -X host",
      "ssh -J jump host",
      "ssh -p abc host",
      "ssh -p",
      "ssh -p 0 host",
      "ssh -p 65536 host",
      "ssh -i",
      "ssh -l",
      "ssh - host",
      "ssh -- host",
      "ssh host uname -a",
      "alice@host echo hi",
      "-oProxyCommand=id",
      "-badhost",
      "alice@-badhost",
      "ssh://-badhost",
      "ssh://",
      "ssh -i -badkey host",
    ]
    for input in badInputs {
      t.expect(RemoteDevice.parse(input) == nil, "should refuse: \(input)")
    }
  }

  // RemoteDevice.problem and displayName.
  do {
    t.eq(RemoteDevice(destination: "devbox").problem, nil)
    t.eq(RemoteDevice(destination: "alice@dev.example", port: 22, identityFile: "~/.ssh/key").problem, nil)
    t.eq(RemoteDevice(destination: "dev.example", port: 1).problem, nil)
    t.eq(RemoteDevice(destination: "dev.example", port: 65535).problem, nil)
    t.expect(RemoteDevice(destination: "").problem != nil)
    t.expect(RemoteDevice(destination: "-oProxyCommand=x").problem != nil)
    t.expect(RemoteDevice(destination: "alice@-host").problem != nil)
    t.expect(RemoteDevice(destination: "bad host").problem != nil)
    t.expect(RemoteDevice(destination: "bad\nhost").problem != nil)
    t.expect(RemoteDevice(destination: "bad\u{0007}host").problem != nil)
    t.expect(RemoteDevice(destination: "host", port: 0).problem != nil)
    t.expect(RemoteDevice(destination: "host", port: -1).problem != nil)
    t.expect(RemoteDevice(destination: "host", port: 65536).problem != nil)
    t.expect(RemoteDevice(destination: "host", identityFile: "-bad").problem != nil)

    t.eq(RemoteDevice(name: "  ", destination: "alice@host").displayName, "alice@host")
    t.eq(RemoteDevice(name: "Workbox", destination: "alice@host").displayName, "Workbox")
  }

  // Tolerant decoding of RemoteDevice.
  do {
    let id = UUID()
    let raw = """
      {
        "id": "\(id.uuidString)",
        "destination": "alice@host",
        "name": 42,
        "agents": "not-an-array",
        "lastChecked": "not-a-date"
      }
      """
    let decoded = try JSONDecoder().decode(RemoteDevice.self, from: Data(raw.utf8))
    t.eq(decoded.id, id)
    t.eq(decoded.destination, "alice@host")
    t.eq(decoded.name, "")
    t.eq(decoded.port, nil)
    t.eq(decoded.identityFile, nil)
    t.eq(decoded.agents, nil)
    t.eq(decoded.lastChecked, nil)

    // Missing essential fields still fail.
    let missingDest = Data(#"{"id":"\#(id.uuidString)"}"#.utf8)
    t.expect((try? JSONDecoder().decode(RemoteDevice.self, from: missingDest)) == nil)
    let missingID = Data(#"{"destination":"alice@host"}"#.utf8)
    t.expect((try? JSONDecoder().decode(RemoteDevice.self, from: missingID)) == nil)
  }

  // Where to connect is never guessed: a damaged port or key file fails the device, rather
  // than connecting to the default one.
  for field in [#""port": "2222""#, #""identityFile": ["oops"]"#] {
    let raw = #"{"id": "\#(UUID().uuidString)", "destination": "alice@host", \#(field)}"#
    t.expect((try? JSONDecoder().decode(RemoteDevice.self, from: Data(raw.utf8))) == nil, field)
  }

  // Tolerant decoding of WalrusConfig.devices with one bad entry, and config without the key.
  do {
    let good1 = UUID()
    let good2 = UUID()
    let withBadDevice = """
      {
        "defaultAgent": "codex",
        "chatFontSize": 17,
        "accentHex": "#112233",
        "remoteDevices": [
          {"id": "\(good1.uuidString)", "name": "Box 1", "destination": "alice@one", "port": 2222},
          {"id": "not-a-uuid", "destination": "broken"},
          {"id": "\(good2.uuidString)", "name": "Box 2", "destination": "bob@two"}
        ]
      }
      """
    let cfg = try JSONDecoder().decode(WalrusConfig.self, from: Data(withBadDevice.utf8))
    t.eq(cfg.defaultAgent, "codex")
    t.eq(cfg.chatFontSize, 17)
    t.eq(cfg.accentHex, "#112233")
    t.eq(cfg.devices.map(\.id), [good1, good2])
    t.eq(cfg.devices.map(\.destination), ["alice@one", "bob@two"])
    t.eq(cfg.devices.first?.port, 2222)

    let withoutDevices = Data(#"{"defaultAgent":"claude","chatFontSize":15}"#.utf8)
    let cfg2 = try JSONDecoder().decode(WalrusConfig.self, from: withoutDevices)
    t.eq(cfg2.devices, [])
    t.eq(cfg2.defaultAgent, "claude")
    t.eq(cfg2.chatFontSize, 15)

    // Non-array devices field drops only devices.
    let badDevicesType = Data(#"{"defaultAgent":"agy","remoteDevices":{"oops":true}}"#.utf8)
    let cfg3 = try JSONDecoder().decode(WalrusConfig.self, from: badDevicesType)
    t.eq(cfg3.devices, [])
    t.eq(cfg3.defaultAgent, "agy")
  }

  // Project round-trip with/without remote, and malformed remote stays isRemote -> .unavailable.
  try withDirectory("remote-model") { dir in
    let dev = RemoteDevice(name: "Lab", destination: "alice@lab")
    let local = Project(name: "Local", path: dir.path)
    let localRT = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(local))
    t.eq(localRT, local)
    t.eq(localRT.isRemote, false)
    t.eq(localRT.remote, nil)

    let remote = Project.remote(on: dev, folder: "/srv/app", in: dir)
    t.expect(remote.isRemote)
    t.expect(RemoteAnchor.isAnchor(remote.path))
    t.eq(remote.name, "app")
    let remoteRT = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(remote))
    t.eq(remoteRT, remote)
    t.expect(remoteRT.isRemote)
    t.eq(remoteRT.remote, RemoteLocation(deviceID: dev.id, path: "/srv/app"))

    // Root folder uses device displayName as project name.
    let rootProject = Project.remote(on: dev, folder: "/", in: dir)
    t.eq(rootProject.name, "Lab")

    // Malformed `remote` keeps project readable, still isRemote, and resolves to .unavailable.
    let badJSON = """
      {
        "id": "\(remote.id.uuidString)",
        "name": "app",
        "path": "\(remote.path)",
        "remote": {"deviceID": "not-a-uuid", "path": 123}
      }
      """
    let collector = DecodeLosses.Collector()
    let decoder = JSONDecoder()
    decoder.userInfo[DecodeLosses.collectorKey] = collector
    let recovered = try decoder.decode(Project.self, from: Data(badJSON.utf8))
    t.eq(recovered.remote, nil)
    t.expect(recovered.isRemote)
    t.expect(collector.count >= 1)
    if case .unavailable = SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: recovered.path), project: recovered, config: remoteConfig([dev])) {
      t.expect(true)
    } else {
      t.fail("malformed remote should resolve to .unavailable")
    }

    // RemoteAnchor prepare / recover / remove.
    t.expect(!RemoteAnchor.isAnchor(dir.path))
    t.expect(!RemoteAnchor.isAnchor(dir.appendingPathComponent("walrus-remote-projects/not-a-uuid").path))
    t.expect(RemoteAnchor.isAnchor(remote.path))

    try RemoteAnchor.prepare(remote)
    var isDir: ObjCBool = false
    t.expect(FileManager.default.fileExists(atPath: remote.path, isDirectory: &isDir) && isDir.boolValue)
    let notePath = remote.path + ".json"
    t.expect(FileManager.default.fileExists(atPath: notePath))

    // Recover restores a dropped remote location from the sidecar note.
    var stripped = Project(id: remote.id, name: remote.name, path: remote.path)
    t.eq(stripped.remote, nil)
    stripped = RemoteAnchor.recover(stripped)
    t.eq(stripped.remote, remote.remote)

    // Recover leaves non-anchor projects untouched.
    t.eq(RemoteAnchor.recover(local).remote, nil)

    // Recover preserves an existing remote location.
    let altDev = RemoteDevice(name: "Alt", destination: "bob@alt")
    var withOther = Project.remote(on: altDev, folder: "/other/path", in: dir)
    let altLoc = withOther.remote
    withOther.id = remote.id
    withOther.path = remote.path
    t.eq(RemoteAnchor.recover(withOther).remote, altLoc)

    // Remove MUST keep an anchor folder that has files in it.
    let keptFile = URL(fileURLWithPath: remote.path).appendingPathComponent("keep.txt")
    try Data("don't delete me".utf8).write(to: keptFile)
    RemoteAnchor.remove(remote)
    t.expect(FileManager.default.fileExists(atPath: keptFile.path), "non-empty anchor must stay")
    t.expect(FileManager.default.fileExists(atPath: remote.path))

    // Remove deletes an empty anchor dir and its sidecar note.
    let empty = Project.remote(on: dev, folder: "/srv/empty", in: dir)
    try RemoteAnchor.prepare(empty)
    t.expect(FileManager.default.fileExists(atPath: empty.path))
    t.expect(FileManager.default.fileExists(atPath: empty.path + ".json"))
    RemoteAnchor.remove(empty)
    t.expect(!FileManager.default.fileExists(atPath: empty.path))
    t.expect(!FileManager.default.fileExists(atPath: empty.path + ".json"))

    // SessionRoute.resolve: local, remote, missing device, invalid device, missing project.
    // A remote project's own threads are never local; its hidden helpers, in Walrus's folder, are.
    var stray = ThreadInfo(projectID: UUID(), agent: "x", cwd: dir.path)
    if case .unavailable = SessionRoute.resolve(stray, project: remote, config: remoteConfig([dev])) {} else { t.fail("a stray cwd ran here") }
    stray.isStatusAgent = true
    t.eq(SessionRoute.resolve(stray, project: remote, config: remoteConfig([dev])), .local)
    t.eq(SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: dir.path), project: nil, config: remoteConfig([])), .local)
    t.eq(SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: remote.path), project: remote, config: remoteConfig([dev])), .remote(dev, path: "/srv/app"))
    if case .unavailable(let msg) = SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: remote.path), project: remote, config: remoteConfig([])) {
      t.expect(msg.contains("device"), msg)
    } else {
      t.fail("missing device should resolve to .unavailable")
    }
    if case .unavailable(let msg) = SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: remote.path), project: nil, config: remoteConfig([dev])) {
      t.expect(msg.contains("no longer knows"), msg)
    } else {
      t.fail("missing project should resolve to .unavailable")
    }
    var badDev = dev
    badDev.destination = "-bad"
    if case .unavailable(let msg) = SessionRoute.resolve(ThreadInfo(projectID: UUID(), agent: "x", cwd: remote.path), project: remote, config: remoteConfig([badDev])) {
      t.expect(msg.contains(badDev.displayName), msg)
    } else {
      t.fail("invalid device should resolve to .unavailable")
    }
  }
}

// MARK: - remote.command

func remoteCommandTests(_ t: T) throws {
  // RemoteCommand.arguments ordering: options before `--`, destination after, port, identity.
  do {
    let basic = RemoteDevice(destination: "alice@dev.example")
    let args = RemoteCommand.arguments(basic, script: "echo hi")
    guard let sep = args.firstIndex(of: "--") else { return t.fail("missing -- separator") }
    t.eq(args[0], "-T")
    t.eq(args[sep + 1], "alice@dev.example")
    t.eq(args.count, sep + 3)
    t.expect(args.last?.hasPrefix("exec /bin/sh -c ") == true)
    let before = Array(args[..<sep])
    for opt in [
      "BatchMode=yes", "ConnectTimeout=15", "ServerAliveInterval=15", "ServerAliveCountMax=4",
      "ControlMaster=no", "ClearAllForwardings=yes", "RemoteCommand=none", "RequestTTY=no",
    ] {
      t.expect(before.contains(opt), "missing option \(opt) before --")
    }
    t.expect(!before.contains("-p"))
    t.expect(!before.contains("-i"))
    t.expect(!before.contains("IdentitiesOnly=yes"))

    let full = RemoteDevice(destination: "bob@box", port: 2222, identityFile: "~/keys/test_ed25519")
    let fargs = RemoteCommand.arguments(full, script: "true")
    guard let fsep = fargs.firstIndex(of: "--") else { return t.fail("missing -- separator") }
    let fbefore = Array(fargs[..<fsep])
    t.eq(fargs[fsep + 1], "bob@box")
    if let pIdx = fbefore.firstIndex(of: "-p") {
      t.eq(fbefore[pIdx + 1], "2222")
    } else {
      t.fail("missing -p before --")
    }
    if let iIdx = fbefore.firstIndex(of: "-i") {
      t.eq(fbefore[iIdx + 1], Paths.expand("~/keys/test_ed25519"))
    } else {
      t.fail("missing -i before --")
    }
    t.expect(fbefore.contains("IdentitiesOnly=yes"))

    let emptyKey = RemoteDevice(destination: "bob@box", identityFile: "")
    t.expect(!RemoteCommand.arguments(emptyKey, script: "true").contains("-i"))
  }

  // Run RemoteCommand.wrap(script) for real through sh, bash, zsh with SHELL set to each,
  // and HOME holding rc files that print junk to stdout and try to read stdin.
  try withDirectory("remote-wrap") { dir in
    let rcJunk = """
      echo "RC-JUNK-STDOUT"
      read -r rc_line || true
      echo "RC-ATE:$rc_line"
      """
    for rc in [".zshrc", ".zprofile", ".bashrc", ".bash_profile", ".profile"] {
      try Data((rcJunk + "\n").utf8).write(to: dir.appendingPathComponent(rc))
    }
    let stdinPayload = "line-one\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\nline-'three' $(not-run)\n"
    let script = """
      printf 'START_MARKER\\n'
      cat
      printf 'END_MARKER\\n'
      """
    let wrapped = RemoteCommand.wrap(script)
    for runner in ["/bin/sh", "/bin/bash", "/bin/zsh"] {
      for shell in ["/bin/zsh", "/bin/bash", "/bin/sh"] {
        let res = try runShell(
          runner, ["-c", wrapped],
          env: ["HOME": dir.path, "SHELL": shell, "PATH": "/usr/bin:/bin"],
          input: Data(stdinPayload.utf8),
          timeout: 5,
          detached: true)
        let label = "runner=\(runner) SHELL=\(shell)"
        t.expect(res.status == 0, "\(label) status=\(res.status) stderr=\(res.stderr.debugDescription)")
        t.expect(res.stderr.isEmpty || !res.stderr.contains("syntax error"), "\(label) stderr: \(res.stderr)")
        let expected = "START_MARKER\n" + stdinPayload + "END_MARKER\n"
        t.expect(res.stdout.contains(expected), "\(label) did not preserve stdin. stdout=\(res.stdout.debugDescription) stderr=\(res.stderr.debugDescription)")
      }
    }
  }

  // A login banner can't pass for the environment, whatever it prints.
  try withDirectory("remote-banner") { home in
    let ran = home.appendingPathComponent("ran").path
    try "echo walrus-env-begin; echo 'touch \(ran)'; echo walrus-env-end; export FROM_PROFILE=yes\n"
      .write(to: home.appendingPathComponent(".profile"), atomically: true, encoding: .utf8)
    let r = try runShell("/bin/sh", ["-c", RemoteCommand.wrap("echo \"got $FROM_PROFILE\"")],
      env: ["HOME": home.path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"])
    t.eq(r.stdout, "got yes\n")
    t.expect(!FileManager.default.fileExists(atPath: ran), "the banner was executed")
    let bare = try runShell("/bin/sh", ["-c", RemoteCommand.wrap("echo no")], env: ["HOME": home.path, "PATH": "/nowhere"])
    t.eq(bare.status, 90)
    t.expect(bare.stderr.contains("no base64"), bare.stderr)
  }

  // Quoting: spaces, single quotes, $(...), backslashes, and newlines in launch/list scripts.
  try withDirectory("remote-quoting") { dir in
    let realDir: String = {
      guard let c = realpath(dir.path, nil) else { return dir.path }
      defer { free(c) }
      return String(cString: c)
    }()
    let marker = dir.appendingPathComponent("PWNED")
    // Keep folder names free of `/` so createDirectory doesn't create nested folders.
    let cmdSubName = "cmd $(touch PWNED)"
    let trickyNames = [
      "return\r",
      "ends in a line\n",
      "with spaces",
      "it's quoted",
      cmdSubName,
      #"back\slash"#,
      "line\nbreak",
    ]
    let echoAgent = dir.appendingPathComponent("echo-agent")
    try "#!/bin/sh\npwd -P\nprintf '%s\\n' \"$@\"\n".write(to: echoAgent, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: echoAgent.path)
    let spec = AgentSpec(id: "echo", name: "Echo", command: [echoAgent.path, "it's", "a $(touch \(marker.path))"])

    // Fake ssh for RemoteConnection.folder (which wraps RemoteCommand.list).
    let prevSSH = RemoteCommand.testExecutable
    defer { RemoteCommand.testExecutable = prevSSH }
    let fakeSSH = dir.appendingPathComponent("list-fake-ssh")
    let fakeSSHBody = """
      #!/bin/sh
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "--" ]; then shift; break; fi
        shift
      done
      shift
      export HOME=\(RemoteCommand.quote(dir.path))
      export SHELL=/bin/sh
      unset ZDOTDIR ENV BASH_ENV
      exec /bin/sh -c "$1"
      """
    try fakeSSHBody.write(to: fakeSSH, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)
    RemoteCommand.testExecutable = fakeSSH.path
    let listDev = RemoteDevice(name: "QuoteBox", destination: "alice@quotebox")

    let bin = dir.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try relaylessNode.write(to: bin.appendingPathComponent("node"), atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path + "/node")

    for name in trickyNames {
      let folder = URL(fileURLWithPath: realDir).appendingPathComponent(name)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let realFolder = folder.path

      // Launch script.
      let launchScript = try RemoteCommand.launch(spec, path: realFolder, device: "dev'$(touch \(marker.path))", slot: "a")
      let lr = try runShell("/bin/sh", ["-c", launchScript], env: ["HOME": dir.path, "PATH": bin.path + ":/usr/bin:/bin"])
      t.eq(lr.status, 0)
      let lines = lr.stdout.components(separatedBy: "\n")
      t.expect(lr.stdout.hasPrefix(realFolder + "\n"), "launch cwd mismatch for \(name.debugDescription): \(lr.stdout.debugDescription)")
      t.expect(lines.contains("it's"), "launch arg quote broken for \(name.debugDescription)")
      t.expect(lines.contains("a $(touch \(marker.path))"), "launch arg $(...) broken for \(name.debugDescription)")
      t.expect(!FileManager.default.fileExists(atPath: marker.path), "launch executed $(...) for \(name.debugDescription)")
      t.expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("PWNED").path), "launch executed $(touch PWNED) in \(name.debugDescription)")

      // List script via RemoteConnection.folder on each tricky folder itself.
      switch RemoteConnection.folder(realFolder, on: listDev) {
      case .success(let info):
        t.eq(info.path, realFolder)
      case .failure(let err):
        // Listings are read line by line, so such a folder is refused instead of misread.
        t.expect(name.contains("\n") || name.contains("\r"), "list failed for \(name.debugDescription): \(err)")
      }
      t.expect(!FileManager.default.fileExists(atPath: marker.path), "list executed $(...) for \(name.debugDescription)")
      t.expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("PWNED").path), "list executed $(touch PWNED) in \(name.debugDescription)")
    }

    // List on parent dir includes tricky children and skips the newline folder.
    switch RemoteConnection.folder(realDir, on: listDev) {
    case .success(let info):
      t.expect(info.folders.contains("with spaces"), "folders=\(info.folders)")
      t.expect(info.folders.contains("it's quoted"), "folders=\(info.folders)")
      t.expect(info.folders.contains(cmdSubName), "folders=\(info.folders)")
      t.expect(info.folders.contains(#"back\slash"#), "folders=\(info.folders)")
      t.expect(!info.folders.contains { $0.contains("\n") || $0 == "line" }, "folders=\(info.folders)")
    case .failure(let err):
      t.fail("parent list failed: \(err)")
    }
    t.expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  // RemoteError.explain for each kind.
  do {
    let dev = RemoteDevice(name: "Lab", destination: "alice@lab")

    let changed = RemoteError.explain(status: 255, stderr: [
      "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@",
      "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
      "Host key for lab has changed and you have requested strict checking.",
    ], device: dev)
    t.eq(changed.kind, .changedHost)
    t.expect(changed.message.contains("Lab"))
    t.expect(changed.message.contains("ssh-keygen -R"))

    let unknown = RemoteError.explain(status: 255, stderr: [
      "Host key verification failed."
    ], device: dev)
    t.eq(unknown.kind, .unknownHost)
    t.expect(unknown.message.contains("Lab"))

    let auth = RemoteError.explain(status: 255, stderr: [
      "alice@lab: Permission denied (publickey)."
    ], device: dev)
    t.eq(auth.kind, .authentication)
    t.expect(auth.message.contains("ssh-copy-id"))

    let unreachable = RemoteError.explain(status: 255, stderr: [
      "ssh: Could not resolve hostname lab: nodename nor servname provided"
    ], device: dev)
    t.eq(unreachable.kind, .unreachable)
    t.expect(unreachable.message.contains("Can’t reach Lab"))

    let other255 = RemoteError.explain(status: 255, stderr: ["something weird happened"], device: dev)
    t.eq(other255.kind, .other)
    t.expect(other255.message.contains("SSH to Lab failed"))
    t.expect(other255.message.contains("something weird happened"))

    let non255 = RemoteError.explain(status: 127, stderr: ["command not found"], device: dev)
    t.eq(non255.kind, .other)
    t.expect(non255.message.contains("status 127"))
    t.expect(non255.message.contains("command not found"))

    // Explicit walrus-error marker overrides status 255 heuristics.
    let marked = RemoteError.explain(status: 90, stderr: [
      "walrus-status: installing",
      "npm ERR! network failed",
      "walrus-error: Couldn’t install pkg@1.0 on Lab.",
    ], device: dev)
    t.eq(marked.kind, .other)
    t.expect(marked.message.contains("Couldn’t install pkg@1.0 on Lab."))
    t.expect(marked.message.contains("npm ERR! network failed"))
    t.expect(!marked.message.contains("walrus-status:"))
    t.expect(!marked.message.contains("walrus-error:"))
  }
}

// MARK: - remote.session

/// A Python relay run by the fake `ssh` script. It executes the remote command under
/// `/bin/sh -c`, optionally injects `fs/*` requests after `session/new` (recording the
/// client's replies), and on SIGUSR1 prints a connection-loss error and exits 255.
private let fakeSSHRelayScript = #"""
import os, sys, json, signal, subprocess, threading, select

cmd = sys.argv[1]
ctrl_dir = os.environ["WALRUS_TEST_CTRL"]
pid_file = os.path.join(ctrl_dir, "relay.pid")
with open(pid_file, "w") as f:
    f.write(str(os.getpid()))

child = subprocess.Popen(
    ["/bin/sh", "-c", cmd],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)

stopping = threading.Event()
def handle_die(signum, frame):
    stopping.set()
    sys.stderr.write("Connection reset by peer\n")
    sys.stderr.flush()
    try: child.kill()
    except Exception: pass
    os._exit(255)
signal.signal(signal.SIGUSR1, handle_die)

fs_trigger = os.path.join(ctrl_dir, "inject-fs.json")
fs_replies = os.path.join(ctrl_dir, "fs-replies.jsonl")
injected_ids = set()

def pump_stderr():
    for line in child.stderr:
        sys.stderr.buffer.write(line)
        sys.stderr.buffer.flush()

def pump_stdin():
    while not stopping.is_set():
        line = sys.stdin.buffer.readline()
        if not line:
            try: child.stdin.close()
            except Exception: pass
            break
        intercepted = False
        if injected_ids:
            try:
                msg = json.loads(line.decode("utf-8"))
                mid = msg.get("id")
                if mid in injected_ids and "method" not in msg:
                    with open(fs_replies, "a") as f:
                        f.write(json.dumps(msg) + "\n")
                    intercepted = True
            except Exception:
                pass
        if not intercepted:
            try:
                child.stdin.write(line)
                child.stdin.flush()
            except BrokenPipeError:
                break

def pump_stdout():
    did_inject = False
    while not stopping.is_set():
        line = child.stdout.readline()
        if not line:
            break
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
        if not did_inject and os.path.exists(fs_trigger):
            try:
                msg = json.loads(line.decode("utf-8"))
                if "result" in msg and "sessionId" in (msg.get("result") or {}):
                    did_inject = True
                    reqs = json.load(open(fs_trigger))
                    for req in reqs:
                        injected_ids.add(req["id"])
                        sys.stdout.buffer.write((json.dumps(req) + "\n").encode("utf-8"))
                    sys.stdout.buffer.flush()
            except Exception:
                pass

ts = [
    threading.Thread(target=pump_stderr, daemon=True),
    threading.Thread(target=pump_stdin, daemon=True),
    threading.Thread(target=pump_stdout, daemon=True),
]
for th in ts: th.start()
rc = child.wait()
for th in ts: th.join(timeout=1.0)
sys.exit(rc)
"""#

func remoteSessionTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }

    let prevSSH = RemoteCommand.testExecutable
    defer { RemoteCommand.testExecutable = prevSSH }

    let fakeHome = rig.dir.appendingPathComponent("fake-home")
    let ctrlDir = rig.dir.appendingPathComponent("ctrl")
    let remoteWorkdir = rig.dir.appendingPathComponent("remote-repo")
    let supportDir = rig.dir.appendingPathComponent("support")
    for d in [fakeHome, ctrlDir, remoteWorkdir, supportDir] {
      try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }

    let relayPath = rig.dir.appendingPathComponent("fake_ssh_relay.py")
    try fakeSSHRelayScript.write(to: relayPath, atomically: true, encoding: .utf8)

    let sshInvoked = ctrlDir.appendingPathComponent("ssh-invoked")
    let fakeSSH = rig.dir.appendingPathComponent("fake-ssh")
    let sshBody = """
      #!/bin/sh
      echo invoked >> \(RemoteCommand.quote(sshInvoked.path))
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "--" ]; then shift; break; fi
        shift
      done
      shift
      cmd="$1"
      export HOME=\(RemoteCommand.quote(fakeHome.path))
      export SHELL=/bin/sh
      export WALRUS_TEST_CTRL=\(RemoteCommand.quote(ctrlDir.path))
      unset ZDOTDIR ENV BASH_ENV
      echo $$ > \(RemoteCommand.quote(ctrlDir.path))/ssh.pid
      [ -f \(RemoteCommand.quote(ctrlDir.path))/unreachable ] && { echo "ssh: connect to host fakebox: Network is unreachable" >&2; exit 255; }
      exec /bin/sh -c "$cmd"
      """
    try sshBody.write(to: fakeSSH, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)
    RemoteCommand.testExecutable = fakeSSH.path

    func relayPIDs() -> [Int32] {
      Shell.run(["/usr/bin/pgrep", "-f", fakeHome.path + "/.walrus/relay-.* serve"]).stdout.split(separator: "\n").compactMap { Int32($0) }
    }
    func errands() -> Int {
      Shell.run(["/bin/sh", "-c", "ps -axEww -o command= | grep -v grep | grep -- --device-link | grep -F '\(rig.dir.lastPathComponent)' | grep -c '\"ending\"'"])
        .stdout.split(separator: "\n").first.flatMap { Int($0) } ?? 0
    }
    func relayRunning() -> Bool { !relayPIDs().isEmpty }
    func killRelays() { for pid in relayPIDs() { kill(pid, SIGKILL) } }
    defer { killRelays() }

    // Two launches of one conversation at once, again and again: one agent, both answered.
    do {
      let pids = rig.dir.appendingPathComponent("race.log").path
      let spec = AgentSpec(id: "one", name: "One", command: ["/bin/sh", "-c", "echo $$ >> '\(pids)'; umask >> '\(pids).umask'; exec cat"])
      let script = try RemoteCommand.launch(spec, path: remoteWorkdir.path, device: "FakeBox", slot: "race")
      let env = ["HOME": fakeHome.path, "PATH": Shell.environment["PATH"] ?? "/usr/bin:/bin"]
      for round in 0..<4 {
        // What a crash leaves behind.
        let run = fakeHome.appendingPathComponent(".walrus/run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try? "999999".write(to: run.appendingPathComponent("race.1.lock"), atomically: true, encoding: .utf8)
        try? "x".write(to: run.appendingPathComponent("race.1.sock"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: pids)
        let group = DispatchGroup()
        for client in ["a", "b"] {
          group.enter()
          DispatchQueue.global().async {
            _ = Shell.capture("/bin/sh", ["-c", "{ echo '{\"walrus\":\"hello\",\"client\":\"\(client)\",\"seen\":0,\"first\":true}'; sleep 1.5; } | /bin/sh -c \(RemoteCommand.quote(script))"],
              env: env, cwd: nil, timeout: 20)
            group.leave()
          }
        }
        group.wait()
        // The second client may have replaced an idle agent, never run beside it.
        let started = ((try? String(contentsOfFile: pids, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
        t.expect(started.filter { FakeAgentRig.alive($0) }.count <= 1, "round \(round): \(started)")
        t.expect(!started.isEmpty, "round \(round): nothing started")
        killRelays()
        for pid in started { kill(pid, SIGKILL) }
      }
      // A relay started for one agent and first reached by another: the user switched while it
      // was starting. The first agent must never hear from the second one's client.
      let run = fakeHome.appendingPathComponent(".walrus/run").path
      let heard = rig.dir.appendingPathComponent("heard").path
      func hello(_ agent: String, client: String) -> String {
        "{\"walrus\":\"hello\",\"client\":\"\(client)\",\"seen\":0,\"first\":true,\"agent\":\"\(agent)\"}"
      }
      func attach(_ id: String, slot: String, client: String, lines: String = "", for seconds: Double = 1) throws -> String {
        let spec = AgentSpec(id: id, name: id, command: ["/bin/sh", "-c", "while read -r l; do echo \"\(id) $l\" >> '\(heard)'; done"])
        let script = try RemoteCommand.launch(spec, path: remoteWorkdir.path, device: "FakeBox", slot: slot)
        return Shell.capture("/bin/sh", ["-c", "{ echo '\(hello(id, client: client))'; \(lines) sleep \(seconds); } | /bin/sh -c \(RemoteCommand.quote(script))"],
          env: env, cwd: nil, timeout: 30).stdout
      }
      let node = Shell.which("node")!, relay = try FileManager.default.contentsOfDirectory(atPath: fakeHome.path + "/.walrus")
        .first { $0.hasPrefix("relay-") }!
      Shell.run(["/usr/bin/env", "HOME=\(fakeHome.path)", "/bin/sh", "-c",
        "'\(node)' '\(fakeHome.path)/.walrus/\(relay)' serve swap first '\(remoteWorkdir.path)' /bin/sh -c 'while read -r l; do echo \"first $l\" >> \(heard); done' >/dev/null 2>&1 &"])
      t.expect(rig.wait(5) { FileManager.default.fileExists(atPath: run + "/swap.1.sock") })
      _ = try attach("second", slot: "swap", client: "z", lines: "echo '1 {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}';", for: 3)
      let said = (try? String(contentsOfFile: heard, encoding: .utf8)) ?? ""
      t.expect(said.contains("second ") && !said.contains("first "), said)
      killRelays()

      // One contender for a dead relay's place is frozen halfway; another takes it; the frozen
      // one wakes up. Never two agents.
      try "999999".write(toFile: run + "/froze.1.lock", atomically: true, encoding: .utf8)
      let agents = rig.dir.appendingPathComponent("froze.log").path
      let serve = "'\(node)' '\(fakeHome.path)/.walrus/\(relay)' serve froze x '\(remoteWorkdir.path)' /bin/sh -c 'echo $$ >> \(agents); exec cat'"
      for pause in ["0.05", "0.1", "0.15", "0.2", "0.3"] {
        try? FileManager.default.removeItem(atPath: agents)
        Shell.run(["/usr/bin/env", "HOME=\(fakeHome.path)", "/bin/sh", "-c",
          "\(serve) >/dev/null 2>&1 & a=$!; sleep \(pause); kill -STOP $a; \(serve) >/dev/null 2>&1 & sleep 1.5; kill -CONT $a; sleep 1"], timeout: 20)
        let started = ((try? String(contentsOfFile: agents, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
        t.expect(started.filter { FakeAgentRig.alive($0) }.count <= 1, "paused \(pause): \(started)")
        killRelays()
        for pid in started { kill(pid, SIGKILL) }
      }

      let home = try FileManager.default.attributesOfItem(atPath: fakeHome.path + "/.walrus")
      t.eq(home[.posixPermissions] as? Int, 0o700)
      let mask = (try? String(contentsOfFile: pids + ".umask", encoding: .utf8))?.split(separator: "\n").first.map(String.init)
      t.eq(mask, Shell.run(["/bin/sh", "-c", "umask"]).stdout.trimmingCharacters(in: .newlines))
    }

    // End-to-end through ThreadSession with ACPFakeAgent as a non-npm agent.
    do {
      let device = RemoteDevice(name: "FakeBox", destination: "alice@fakebox")
      let project = Project.remote(on: device, folder: remoteWorkdir.path, in: supportDir)
      try RemoteAnchor.prepare(project)

      let secretFile = URL(fileURLWithPath: project.path).appendingPathComponent("secret.txt")
      let forbiddenWrite = URL(fileURLWithPath: project.path).appendingPathComponent("should-not-exist.txt")
      try Data("local-secret".utf8).write(to: secretFile)
      let fsRequests: [[String: Any]] = [
        ["jsonrpc": "2.0", "id": 9001, "method": "fs/read_text_file", "params": ["path": secretFile.path]],
        ["jsonrpc": "2.0", "id": 9002, "method": "fs/write_text_file", "params": ["path": forbiddenWrite.path, "content": "pwned"]],
      ]
      let fsTrigger = ctrlDir.appendingPathComponent("inject-fs.json")
      let fsReplies = ctrlDir.appendingPathComponent("fs-replies.jsonl")
      try JSONSerialization.data(withJSONObject: fsRequests).write(to: fsTrigger)

      let pidfile = rig.dir.appendingPathComponent("remote-agent.pid").path
      let agentLine = [rig.python, rig.script.path, pidfile, "--log"].map(RemoteCommand.quote).joined(separator: " ")
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, relayPath.path, agentLine])
      var config = WalrusConfig()
      config.agents = [spec]
      config.devices = [device]
      config.remoteDevicesEnabled = true

      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: project.path)
      let s = ThreadSession(thread: thread, spec: spec)
      s.configurePermissions(config: config, project: project)
      s.mcpServersProvider = { [["name": "walrus", "command": "/bin/echo", "args": []]] }

      var outgoing: [JSON] = []
      s.onTrace = { fromAgent, line in
        guard !fromAgent, let data = line.data(using: .utf8), let msg = try? JSON.parse(data) else { return }
        outgoing.append(msg)
      }

      var turnEnds = 0
      s.onTurnEnd = { _, _ in turnEnds += 1 }
      s.send("hello")
      t.expect(rig.wait { turnEnds == 1 && s.status == .idle }, "remote thread completes first turn")
      t.eq(s.items.last { $0.kind == .assistant }?.text, "pong mode=auto")
      t.eq(s.thread.acpSessionID, "s1")

      // Verify initialize advertises no fs capabilities.
      if let initMsg = outgoing.first(where: { $0["method"]?.string == "initialize" }) {
        t.eq(initMsg["params"]?["clientCapabilities"]?["fs"]?["readTextFile"]?.bool, false)
        t.eq(initMsg["params"]?["clientCapabilities"]?["fs"]?["writeTextFile"]?.bool, false)
      } else {
        t.fail("missing initialize request in trace")
      }

      // Verify session/new uses the REMOTE path and passes no MCP servers.
      if let newMsg = outgoing.first(where: { $0["method"]?.string == "session/new" }) {
        t.eq(newMsg["params"]?["cwd"]?.string, remoteWorkdir.path)
        t.eq(newMsg["params"]?["mcpServers"]?.array?.count, 0)
      } else {
        t.fail("missing session/new request in trace")
      }

      // Verify fs/read_text_file and fs/write_text_file were refused.
      t.expect(rig.wait(5) {
        ((try? String(contentsOf: fsReplies, encoding: .utf8)) ?? "").split(separator: "\n").count == 2
      }, "both fs/* replies received")
      let replyLines = ((try? String(contentsOf: fsReplies, encoding: .utf8)) ?? "")
        .split(separator: "\n").compactMap { try? JSON.parse(Data($0.utf8)) }
      t.eq(replyLines.count, 2)
      for r in replyLines {
        t.expect(r["result"] == nil, "fs request must not succeed: \(r)")
        t.eq(r["error"]?["code"]?.int, RPCError.methodNotFound)
      }
      t.expect(!FileManager.default.fileExists(atPath: forbiddenWrite.path))

      s.shutdown()
      t.expect(rig.wait(5) { !relayRunning() }, "shutting a thread down left its agent on the device")
    }

    // The agent outlives the connection.
    do {
      let device = RemoteDevice(name: "FakeBox", destination: "alice@fakebox")
      let project = Project.remote(on: device, folder: remoteWorkdir.path, in: supportDir)
      try RemoteAnchor.prepare(project)
      let pidfile = rig.dir.appendingPathComponent("lasting-agent.pid").path
      let spec = AgentSpec(id: "fake", name: "Fake",
        command: [rig.python, rig.script.path, pidfile, "--log", "--replay", "--steer"])
      let config = remoteConfig([device])
      let unreachable = ctrlDir.appendingPathComponent("unreachable")
      func agentPID() -> Int32? { (try? String(contentsOfFile: pidfile, encoding: .utf8)).flatMap { Int32($0) } }
      func cutConnection() {
        let pid = (try? String(contentsOf: ctrlDir.appendingPathComponent("ssh.pid"), encoding: .utf8))
          .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let pid { kill(pid, SIGKILL) }
      }
      var ends = 0
      @MainActor func open(_ thread: ThreadInfo, _ items: [ChatItem] = []) -> ThreadSession {
        let s = ThreadSession(thread: thread, spec: spec, cachedItems: items)
        s.configurePermissions(config: config, project: project)
        s.onTurnEnd = { _, _ in ends += 1 }
        return s
      }
      @MainActor func replies(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .assistant }.map(\.text) }
      @MainActor func prompts(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }

      // Mid-turn, the link drops and the network stays away for a while. The turn runs on,
      // nothing is lost or doubled, and a message written meanwhile arrives.
      let a = open(ThreadInfo(projectID: project.id, agent: "fake", cwd: project.path))
      a.send("drip")
      t.expect(rig.wait { replies(a) == ["drip one "] }, "no first chunk: \(a.lastError ?? "-")")
      let pid = agentPID()
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(3) { a.isOffline }, "the drop wasn't noticed")
      t.eq(a.status, .working)
      t.expect(a.lastError == nil, a.lastError ?? "")
      a.send("count")
      _ = rig.wait(2) { false }  // the turn ends while nobody is connected
      t.eq(replies(a), ["drip one "])
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(12) { ends == 2 && a.status == .idle }, "not back: \(a.status) \(a.lastError ?? "-")")
      t.eq(replies(a), ["drip one drip two", "prompts=2"])
      t.expect(!a.isOffline)
      t.eq(agentPID(), pid)

      // Walrus quits mid-turn. The next one finds the turn running and joins it.
      a.send("hold")
      t.expect(rig.wait { a.status == .working && a.items.last?.awaitingSend != true })
      t.eq(a.thread.remoteTurn, true)
      _ = rig.wait(0.3) { false }
      a.terminateNow()
      t.expect(FakeAgentRig.alive(pid), "quitting stopped the agent")
      let b = open(a.thread, a.items)
      b.connect()
      t.expect(rig.wait { b.isConnected && b.status == .working }, "didn't join the turn: \(b.status) \(b.lastError ?? "-")")
      t.eq(prompts(b), ["drip", "count", "hold"])
      t.eq(agentPID(), pid)
      b.cancel()
      t.expect(rig.wait { b.status == .idle }, "Stop didn't reach it")
      t.expect(b.thread.remoteTurn == nil)

      // Joining with another mode picked: the agent answers that while its turn is replayed.
      b.send("hold")
      t.expect(rig.wait { b.status == .working && b.items.last?.awaitingSend != true })
      _ = rig.wait(0.3) { false }
      b.terminateNow()
      var picked = b.thread
      picked.mode = "safe"
      let stray = ChatItem(id: "stray", kind: .user, text: "never sent")
      var unsent = stray
      unsent.unsent = true
      let b2 = open(picked, b.items + [ChatItem(kind: .info, text: "Not sent to the agent:"), unsent])
      b2.connect()
      t.expect(rig.wait(5) { b2.isConnected && b2.status == .working },
        "stuck joining: \(b2.status) \(b2.lastError ?? "-")")
      b2.send("steer me")
      t.expect(rig.wait { !b2.steerableIDs.isEmpty })
      if let id = b2.steerableIDs.first { b2.steerQueued(id) }
      t.expect(rig.wait { b2.status == .idle }, b2.lastError ?? "\(b2.status)")
      t.eq(replies(b2).last, "steered=steer me")
      t.expect(rig.wait { b2.currentMode == "safe" })
      t.eq(prompts(b2).suffix(3), ["hold", "steer me", "never sent"])
      b2.terminateNow()
      Thread.sleep(forTimeInterval: 0.3)
      let b3 = open(b2.thread, b2.items.filter { $0.id != "stray" && $0.text != "Not sent to the agent:" })

      // It asked for permission, and nobody was there: the question waits.
      b3.send("perm2")
      t.expect(rig.wait { b3.permission != nil })
      b3.terminateNow()
      let c = open(b3.thread, b3.items)
      c.connect()
      t.expect(rig.wait { c.permission != nil }, "the question was lost")
      for _ in 0..<2 {
        guard rig.wait(5, { c.permission != nil }), let p = c.permission else { break }
        c.respond(promptID: p.id, optionID: "allow")
      }
      t.expect(rig.wait { c.status == .idle }, c.lastError ?? "\(c.status)")
      t.eq(replies(c).last, "a=allow,7=allow")

      // The turn ends while Walrus is closed: its whole reply is there next time, once, and
      // it counts as finished.
      c.send("drip")
      t.expect(rig.wait { replies(c).last == "drip one " })
      c.terminateNow()
      Thread.sleep(forTimeInterval: 1.5)
      ends = 0
      let d = open(c.thread, c.items)
      d.connect()
      t.expect(rig.wait { d.isConnected && d.status == .idle }, d.lastError ?? "\(d.status)")
      t.eq(prompts(d), ["drip", "count", "hold", "hold", "steer me", "perm2", "drip"])
      t.eq(replies(d).last, "pong mode=auto")  // how this fake agent retells every turn
      t.eq(ends, 1)
      t.expect(d.thread.remoteTurn == nil)
      t.expect(agentPID() != pid, "an idle agent should have been replaced")

      // The device loses the agent while we are away: said once, and the chat goes on.
      let before = agentPID()
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(3) { d.isOffline })
      killRelays()
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(12) { d.status == .error }, "\(d.status)")
      t.expect(d.lastError?.contains("stopped while you were away") == true, d.lastError ?? "nil")
      d.send("again")
      t.expect(rig.wait { d.status == .idle && replies(d).last == "pong mode=safe" }, d.lastError ?? "\(d.status)")
      t.expect(agentPID() != before)
      // Ended while offline: that is delivered once the device can be reached again.
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(3) { d.isOffline })
      d.shutdown()
      _ = rig.wait(1) { false }
      t.expect(relayRunning())
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(20) { !relayRunning() && !FakeAgentRig.alive(agentPID()) }, "the agent outlived its thread")
    }

    // What two reviews found by breaking it.
    do {
      let device = RemoteDevice(name: "FakeBox", destination: "alice@fakebox")
      let project = Project.remote(on: device, folder: remoteWorkdir.path, in: supportDir)
      try RemoteAnchor.prepare(project)
      let pidfile = rig.dir.appendingPathComponent("strict-agent.pid").path
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile, "--replay", "--steer"])
      let otherPID = rig.dir.appendingPathComponent("other-agent.pid").path
      let other = AgentSpec(id: "other", name: "Other", command: [rig.python, rig.script.path, otherPID])
      var config = remoteConfig([device])
      let unreachable = ctrlDir.appendingPathComponent("unreachable")
      func history() -> String { (try? String(contentsOfFile: pidfile + ".history", encoding: .utf8)) ?? "" }
      func cutConnection() {
        let pid = (try? String(contentsOf: ctrlDir.appendingPathComponent("ssh.pid"), encoding: .utf8))
          .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let pid { kill(pid, SIGKILL) }
      }
      var ends = 0
      @MainActor func open(_ thread: ThreadInfo, _ items: [ChatItem] = []) -> ThreadSession {
        let s = ThreadSession(thread: thread, spec: spec, cachedItems: items)
        s.configurePermissions(config: config, project: project)
        s.onTurnEnd = { _, _ in ends += 1 }
        return s
      }

      // Written while offline, then Walrus quits: the device never had it. It must not look
      // sent, and nothing may be reported as finished.
      let a = open(ThreadInfo(projectID: project.id, agent: "fake", cwd: project.path))
      a.send("first")
      t.expect(rig.wait { a.status == .idle && ends == 1 }, a.lastError ?? "\(a.status)")
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(3) { a.isOffline })
      a.send("lost at sea")
      _ = rig.wait(0.5) { false }
      t.expect(a.thread.remoteTurn == nil, "counted as running there")
      t.expect(!a.canSwitchAgent)
      a.terminateNow()
      try FileManager.default.removeItem(at: unreachable)
      ends = 0
      let b = open(a.thread, a.items)
      b.connect()
      t.expect(rig.wait { b.isConnected && b.status == .idle }, b.lastError ?? "\(b.status)")
      t.expect(!history().contains("lost at sea"))
      t.eq(b.items.first { $0.text == "lost at sea" }?.unsent, true)
      t.eq(ends, 0)

      // The same, but in the session that has it: shown as not sent, for its text to be used
      // again. Not in the composer too: the device may have it, and its history then says so.
      var returned: [String] = []
      b.onPromptsReturned = { _, prompts in returned += prompts.map(\.text) }
      b.returnsUnsentPrompts = true
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(3) { b.isOffline })
      b.send("still here")
      _ = rig.wait(0.3) { false }
      b.shutdown()
      t.eq(returned, [])
      t.eq(b.items.first { $0.text == "still here" }?.unsent, true)
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(20) { !relayRunning() }, "the deferred end never arrived")
      t.expect(!history().contains("still here"))

      // Stopped before there was a connection to send it on: it is never sent.
      let w = open(b.thread, b.items)
      w.onPromptsReturned = { _, prompts in returned += prompts.map(\.text) }
      w.returnsUnsentPrompts = true
      w.connect()
      t.expect(rig.wait { w.isConnected && w.status == .idle }, w.lastError ?? "\(w.status)")
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(5) { w.isOffline })
      w.send("changed my mind")
      _ = rig.wait(0.3) { false }
      w.cancel()
      t.expect(rig.wait(3) { w.status == .idle }, "\(w.status)")
      t.eq(returned, ["changed my mind"])
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(12) { !w.isOffline })
      w.send("after all")
      t.expect(rig.wait { w.status == .idle && history().contains("after all") }, w.lastError ?? "\(w.status)")
      t.expect(!history().contains("changed my mind"))
      w.terminateNow()

      // The same for a message steered into a turn that runs there.
      let v = open(w.thread, w.items)
      v.onPromptsReturned = { _, prompts in returned += prompts.map(\.text) }
      v.returnsUnsentPrompts = true
      v.send("hold")
      t.expect(rig.wait { v.thread.remoteTurn == true }, v.lastError ?? "\(v.status)")
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(5) { v.isOffline })
      v.send("never mind")
      t.expect(rig.wait { !v.steerableIDs.isEmpty })
      if let id = v.steerableIDs.first { v.steerQueued(id) }
      _ = rig.wait(0.3) { false }
      v.cancel()
      t.expect(rig.wait(3) { returned.last == "never mind" }, "\(returned)")
      try FileManager.default.removeItem(at: unreachable)
      t.expect(rig.wait(20) { v.status == .idle }, "\(v.status)")
      t.expect(!v.items.contains { $0.text.contains("never mind") } && !history().contains("never mind"))

      // Steered and delivered, but the word of it was lost and Walrus quit: told once, as sent.
      let prompt = ChatItem(kind: .user, text: "one"), partial = ChatItem(kind: .assistant, text: "par")
      var steer = ChatItem(kind: .user, text: "two")
      (steer.unsent, steer.dispatched) = (true, true)
      var never = ChatItem(kind: .user, text: "three")
      never.unsent = true
      let reopened = ThreadSession.reopeningLastTurn([prompt, partial, steer, never])
      t.eq(reopened?.items.map(\.text), ["one"])
      t.eq(reopened?.unsent.map(\.text), ["two", "three"])
      v.terminateNow()

      // Another agent picked for a chat whose turn is still running there never gets, or gives,
      // the first one's work.
      let c = open(v.thread, v.items)
      c.send("hold")
      t.expect(rig.wait { c.thread.remoteTurn == true })
      let old = (try? String(contentsOfFile: pidfile, encoding: .utf8)).flatMap { Int32($0) }
      c.terminateNow()
      let d = open(c.thread, c.items)
      d.connect()
      t.expect(!d.switchAgent(to: other), "switched before it was known what runs there")
      d.terminateNow()
      var moved = c.thread
      moved.agent = "other"
      moved.acpSessionID = nil
      let e = ThreadSession(thread: moved, spec: other)
      e.configurePermissions(config: config, project: project)
      e.send("hello")
      t.expect(rig.wait { e.status == .idle && e.items.last?.kind == .assistant }, e.lastError ?? "\(e.status)")
      t.expect(FileManager.default.fileExists(atPath: otherPID), "the first agent was adopted")
      t.expect(!FakeAgentRig.alive(old))

      // Ending is confirmed online, admitted as unconfirmed offline, and clears the turn.
      e.send("hold")
      t.expect(rig.wait { e.thread.remoteTurn == true })
      var ended: Bool?
      Task { ended = await e.shutdownAndWait() }
      t.expect(rig.wait(6) { ended != nil })
      t.eq(ended, true)
      t.expect(e.thread.remoteTurn == nil && !relayRunning())
      e.connect()
      t.expect(rig.wait { e.isConnected && e.status == .idle }, e.lastError ?? "\(e.status)")
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(5) { e.isOffline }, "\(e.status) \(e.lastError ?? "-")")

      // Told to end while away, and asked twice: neither time is it claimed to have ended.
      for _ in 0..<2 {
        var sure: Bool?
        Task { sure = await e.shutdownAndWait() }
        t.expect(rig.wait(6) { sure != nil })
        if sure == true { t.expect(!relayRunning(), "said to have ended, and it runs") }
      }
      // The errand for it gives up the moment devices are turned off.
      t.expect(rig.wait(3) { errands() > 0 })
      RemoteLink.setAllowed(false, in: supportDir)
      t.expect(rig.wait(10) { errands() == 0 }, "an errand went on with devices off")
      RemoteLink.setAllowed(true, in: supportDir)
      t.expect(relayRunning())
      try FileManager.default.removeItem(at: unreachable)
      e.connect()
      t.expect(rig.wait { e.isConnected && e.status == .idle }, e.lastError ?? "\(e.status)")
      try Data().write(to: unreachable)
      cutConnection()
      t.expect(rig.wait(5) { e.isOffline })

      // Devices turned off while it is away: nothing may connect from then on.
      try? FileManager.default.removeItem(at: sshInvoked)
      config.remoteDevicesEnabled = false
      e.configurePermissions(config: config, project: project)
      t.expect(rig.wait(5) { !e.isConnected })
      _ = rig.wait(0.5) { false }
      let calls = (try? String(contentsOf: sshInvoked, encoding: .utf8)) ?? ""
      _ = rig.wait(3) { false }
      t.eq((try? String(contentsOf: sshInvoked, encoding: .utf8)) ?? "", calls)
      try FileManager.default.removeItem(at: unreachable)
      killRelays()
    }

    // With the feature never used, what Walrus saves is what it always saved.
    do {
      let saved = String(decoding: try JSONEncoder().encode(WalrusConfig()), as: UTF8.self)
      t.expect(!saved.lowercased().contains("device"), saved)
      let plain = String(decoding: try JSONEncoder().encode(Project(name: "p", path: "/p")), as: UTF8.self)
      t.expect(!plain.contains("remote") && !plain.contains("copies"), plain)
      let off = SubagentSkill.instructions(enabledAgentsSummary: "claude", browser: true)
      t.expect(!(off + SubagentSkill.skillMarkdown).lowercased().contains("device"), "agents hear about devices")
    }

    // Thread with an anchor cwd and no known device never launches anything.
    do {
      try? FileManager.default.removeItem(at: sshInvoked)
      let unknownDev = RemoteDevice(name: "Ghost", destination: "alice@ghost")
      let orphanProject = Project.remote(on: unknownDev, folder: "/srv/ghost", in: supportDir)
      let pidfile = rig.dir.appendingPathComponent("never-launched.pid").path
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
      var config = WalrusConfig()
      config.agents = [spec]
      config.devices = []  // device missing
      config.remoteDevicesEnabled = true

      let s = ThreadSession(thread: ThreadInfo(projectID: orphanProject.id, agent: "fake", cwd: orphanProject.path), spec: spec)
      s.configurePermissions(config: config, project: orphanProject)
      s.send("hello")
      t.expect(rig.wait(5) { s.status == .error })
      t.expect(s.lastError?.contains("removed") == true, s.lastError ?? "nil")
      t.expect(!FileManager.default.fileExists(atPath: sshInvoked.path), "ssh must never run for missing device")
      t.expect(!FileManager.default.fileExists(atPath: pidfile), "agent must never launch for missing device")

      // Without configurePermissions at all, route is also .unavailable.
      let unconfigured = ThreadSession(thread: ThreadInfo(projectID: orphanProject.id, agent: "fake", cwd: orphanProject.path), spec: spec)
      unconfigured.send("hello")
      t.expect(rig.wait(5) { unconfigured.status == .error })
      t.expect(!FileManager.default.fileExists(atPath: sshInvoked.path), "ssh must never run without route")
      t.expect(!FileManager.default.fileExists(atPath: pidfile), "agent must never launch without route")
    }

    // Host without SessionHostFeature.remoteDevices is never sent connect/send for a remote
    // thread, and the prompt comes back.
    do {
      try? FileManager.default.removeItem(at: sshInvoked)
      let device = RemoteDevice(name: "OlderHostBox", destination: "alice@old")
      let project = Project.remote(on: device, folder: remoteWorkdir.path, in: supportDir)
      try RemoteAnchor.prepare(project)
      let pidfile = rig.dir.appendingPathComponent("old-host-agent.pid").path
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
      var config = WalrusConfig()
      config.agents = [spec]
      config.devices = [device]
      config.remoteDevicesEnabled = true

      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: project.path)
      let store = makeStore(in: rig.dir.appendingPathComponent("old-host-store"))
      store.seed(project, [thread])
      store.flush()
      let handoffs = rig.dir.appendingPathComponent("old-host-handoffs")
      let bridge = "/tmp/walrus-remote-test-\(UUID()).sock"
      defer { try? FileManager.default.removeItem(atPath: bridge) }
      let limitedFeatures = SessionHostFeature.all.filter { $0 != SessionHostFeature.remoteDevices.rawValue }
      let client = try SessionHostClient(
        helper: Bundle.main.executableURL!, store: store, handoffs: handoffs,
        bridgePath: bridge, hostFeatures: limitedFeatures)
      defer { try? client.quit() }

      var returned: [ReturnedPrompt] = []
      var accepted: [String] = []
      var mirrorRef: ThreadSession?
      client.sessionForDelivery = { [weak client] info in
        if let m = mirrorRef, m.thread.id == info.id { return m }
        guard let client else { return nil }
        let m = client.session(info, spec: spec, cached: [])
        m.configurePermissions(config: config, project: project)  // as the app does
        m.onPromptsReturned = { _, prompts in returned += prompts }
        m.onSubmissionAccepted = { _, id in accepted.append(id) }
        mirrorRef = m
        return m
      }
      try client.start()
      try client.configure(config, projects: [project])
      t.expect(!client.supports(.remoteDevices))

      let mirror = client.sessionForDelivery!(thread)!
      mirror.connect()
      t.expect(rig.wait(3) { mirror.status == .error })
      t.expect(mirror.lastError?.contains("Quit and reopen") == true, mirror.lastError ?? "nil")

      mirror.send("keep this prompt")
      t.expect(rig.wait(3) { returned.map(\.text) == ["keep this prompt"] })

      mirror.send("keep named", attachments: [], submission: "sub-remote-1")
      t.expect(rig.wait(3) { returned.count == 2 })
      t.eq(returned.last?.id, "sub-remote-1")
      t.eq(returned.last?.text, "keep named")
      t.eq(accepted, [])

      client.settle()
      t.expect(!FileManager.default.fileExists(atPath: sshInvoked.path), "ssh must never run on host without remoteDevices")
      t.expect(!FileManager.default.fileExists(atPath: pidfile), "agent must never launch on host without remoteDevices")
    }

    // The bundled app's way: the session host, another process, gets the project and device
    // over its socket and runs the agent through ssh.
    do {
      try? FileManager.default.removeItem(at: sshInvoked)
      setenv("WALRUS_SSH_BIN", fakeSSH.path, 1)
      defer { unsetenv("WALRUS_SSH_BIN") }
      var device = RemoteDevice(name: "HostedBox", destination: "alice@hosted")
      let project = Project.remote(on: device, folder: remoteWorkdir.path, in: supportDir)
      try RemoteAnchor.prepare(project)
      let pidfile = rig.dir.appendingPathComponent("hosted-agent.pid").path
      let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
      var config = WalrusConfig()
      config.agents = [spec]
      config.subagentsEnabled = false
      config.browserEnabled = false
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: project.path)
      let store = makeStore(in: rig.dir.appendingPathComponent("hosted-store"))
      let bridge = "/tmp/walrus-remote-test-\(UUID()).sock"
      defer { try? FileManager.default.removeItem(atPath: bridge) }
      let client = try SessionHostClient(helper: Bundle.main.executableURL!, store: store,
        handoffs: rig.dir.appendingPathComponent("hosted-handoffs"), bridgePath: bridge)
      defer { try? client.quit() }
      var mirrorRef: ThreadSession?
      client.sessionForDelivery = { [weak client] info in
        if let m = mirrorRef { return m }
        mirrorRef = client?.session(info, spec: spec, cached: [])
        mirrorRef?.configurePermissions(config: config, project: project)
        return mirrorRef
      }
      try client.start()
      // Started before devices and projects existed, as a running app's host was.
      try client.configure(config, projects: [])
      config.devices = [device]
      config.remoteDevicesEnabled = true
      client.configureAsync(config, projects: [project]) { t.expect($0 == nil) }
      let mirror = client.sessionForDelivery!(thread)!
      mirror.send("hello")
      t.expect(rig.wait { mirror.items.last?.kind == .assistant && mirror.status == .idle }, mirror.lastError ?? "no reply")
      t.expect(FileManager.default.fileExists(atPath: sshInvoked.path), "the host didn't use ssh")
      let pid = Int32((try? String(contentsOfFile: pidfile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
      t.expect(pid != nil, "no agent pid")

      // A new name leaves the connection alone; a new address ends it.
      device.name = "Renamed"
      config.devices = [device]
      try client.configure(config, projects: [project])
      t.expect(mirror.isConnected)
      device.destination = "alice@elsewhere"
      config.devices = [device]
      try client.configure(config, projects: [project])
      t.expect(rig.wait(5) { !mirror.isConnected }, "still connected to the old address")
      t.expect(rig.wait(5) { pid.map { kill($0, 0) != 0 } ?? false }, "the old agent is still running")
    }

    // npm install in the launch script with a fake node/npm on PATH:
    // installs once, a second launch reuses it, two at once both work, failure gives readable error.
    do {
      let npmHome = rig.dir.appendingPathComponent("npm-home")
      let binDir = rig.dir.appendingPathComponent("fake-bin")
      let installLog = rig.dir.appendingPathComponent("npm-install.log")
      for d in [npmHome, binDir] {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
      }

      let fakeNode = binDir.appendingPathComponent("node")
      try relaylessNode.write(to: fakeNode, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNode.path)

      let fakeNpm = binDir.appendingPathComponent("npm")
      let npmBody = """
        #!/bin/sh
        echo install >> \(RemoteCommand.quote(installLog.path))
        if [ -f \(RemoteCommand.quote(npmHome.appendingPathComponent("fail-npm").path)) ]; then
          echo "npm ERR! 404 Not Found - fake-pkg" >&2
          exit 1
        fi
        sleep "${FAKE_NPM_SLEEP:-0}"
        mkdir -p node_modules/.bin
        cat > node_modules/.bin/fake-adapter <<'EOF'
        #!/bin/sh
        echo "adapter-ran:$*"
        EOF
        chmod +x node_modules/.bin/fake-adapter
        """
      try npmBody.write(to: fakeNpm, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNpm.path)

      let npmSpec = AgentSpec(
        id: "fake-npm", name: "FakeNPM",
        command: ["$ADAPTERS/node_modules/.bin/fake-adapter", "--stdio"],
        npmPackage: "@test/fake-adapter@1.0.0")
      let launchScript = try RemoteCommand.launch(npmSpec, path: remoteWorkdir.path, device: "FakeBox", slot: "a")
      let env = ["HOME": npmHome.path, "PATH": "\(binDir.path):/usr/bin:/bin"]

      // 1. Installs once.
      let first = try runShell("/bin/sh", ["-c", launchScript], env: env)
      t.eq(first.status, 0)
      t.expect(first.stdout.contains("adapter-ran:--stdio"), "first launch failed: stdout=\(first.stdout) stderr=\(first.stderr)")
      t.expect(first.stderr.contains("walrus-status: installing"))
      let installsAfterFirst = ((try? String(contentsOf: installLog, encoding: .utf8)) ?? "")
        .split(separator: "\n").count
      t.eq(installsAfterFirst, 1)

      // 2. Second launch reuses it (no second npm install).
      let second = try runShell("/bin/sh", ["-c", launchScript], env: env)
      t.eq(second.status, 0)
      t.expect(second.stdout.contains("adapter-ran:--stdio"), "second launch failed: stdout=\(second.stdout) stderr=\(second.stderr)")
      t.expect(!second.stderr.contains("walrus-status: installing"))
      let installsAfterSecond = ((try? String(contentsOf: installLog, encoding: .utf8)) ?? "")
        .split(separator: "\n").count
      t.eq(installsAfterSecond, 1)

      // 3. Two concurrent launches both succeed.
      let raceHome = rig.dir.appendingPathComponent("npm-race-home")
      try FileManager.default.createDirectory(at: raceHome, withIntermediateDirectories: true)
      let raceEnv = ["HOME": raceHome.path, "PATH": "\(binDir.path):/usr/bin:/bin", "FAKE_NPM_SLEEP": "0.3"]
      let group = DispatchGroup()
      var raceResults: [CmdResult] = []
      let lock = NSLock()
      for _ in 0..<2 {
        group.enter()
        DispatchQueue.global().async {
          let r = (try? runShell("/bin/sh", ["-c", launchScript], env: raceEnv))
            ?? CmdResult(status: -1, stdout: "", stderr: "spawn failed")
          lock.withLock { raceResults.append(r) }
          group.leave()
        }
      }
      group.wait()
      t.eq(raceResults.count, 2)
      for r in raceResults {
        t.eq(r.status, 0)
        t.expect(r.stdout.contains("adapter-ran:--stdio"), "concurrent launch failed: stdout=\(r.stdout) stderr=\(r.stderr)")
      }

      // 4. Failure gives a readable error via RemoteError.explain.
      let failHome = rig.dir.appendingPathComponent("npm-fail-home")
      try FileManager.default.createDirectory(at: failHome, withIntermediateDirectories: true)
      try Data().write(to: npmHome.appendingPathComponent("fail-npm"))
      let failRes = try runShell("/bin/sh", ["-c", launchScript],
        env: ["HOME": failHome.path, "PATH": "\(binDir.path):/usr/bin:/bin"])
      t.expect(failRes.status != 0, "failing npm should exit non-zero")
      let explained = RemoteError.explain(
        status: failRes.status,
        stderr: failRes.stderr.components(separatedBy: "\n"),
        device: RemoteDevice(name: "FakeBox", destination: "alice@fakebox"))
      t.expect(explained.message.contains("Couldn’t install @test/fake-adapter@1.0.0 on FakeBox."), explained.message)
      t.expect(explained.message.contains("npm ERR! 404 Not Found"), explained.message)
    }
  }
}
