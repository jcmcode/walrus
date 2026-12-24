import Foundation
import WalrusCore

private let example = #"""
{"mcpServers":{
  "docs":{"type":"http","url":"https://example.org/mcp","headers":{"Authorization":"masked-header"}},
  "local":{"command":"example","args":["--a","two words",""],"env":{"KEY":"masked-env"}}
}}
"""#

func sharedMCPTests(_ t: T) throws {
  let project = UUID(), other = UUID()
  let servers = try SharedMCPServer.imported(example, project: project)
  t.eq(servers.map(\.name), ["docs", "local"])
  t.eq(servers[1].arguments, ["--a", "two words", ""])
  t.eq(servers[0].fields.first?.value, "masked-header")
  t.eq(servers[1].fields.first?.value, "masked-env")
  var s = servers[1]
  let thread = ThreadInfo(projectID: project, agent: "claude", cwd: "/tmp")
  var child = ThreadInfo(projectID: other, agent: "codex", cwd: "/tmp")
  child.parentThreadID = thread.id
  t.expect(s.applies(to: thread) && !s.applies(to: child))
  s.project = nil
  t.expect(s.applies(to: child))
  s.disabled.insert(other)
  t.expect(!s.applies(to: child) && s.applies(to: thread))
  s.disabled.removeAll()
  s.agents = ["codex"]
  t.expect(s.applies(to: child) && !s.applies(to: thread))
  let variants = try SharedMCPServer.imported(#"""
    {"servers":{"alpha":{"httpUrl":"https://example.org","headers":[{"name":"X-Key","value":"a"}]},
    "beta":{"type":"stdio","command":"beta","disabled":true,"env":[{"name":"B","value":"b"}]}}}
    """#, project: project)
  t.eq(variants[0].fields.first?.key, "X-Key")
  t.expect(variants[1].disabled.contains(project))
  t.eq(variants[1].fields.first?.value, "b")
  t.eq(try SharedMCPServer.imported(#"{"x":{"serverUrl":"http://localhost:8080"}}"#, project: project).count, 1)
  for invalid in [
    "{}", "bad json", #"{"walrus":{"command":"x"}}"#, #"{"WALRUS":{"command":"y"}}"#,
    #"{"bad.name":{"command":"x"}}"#, #"{"x":{"command":"./repo-tool"}}"#,
    #"{"x":{"command":"a"},"X":{"command":"b"}}"#, #"{"x":{"url":"file:///tmp"}}"#,
    #"{"x":{"url":"https://example.org","command":"a"}}"#, #"{"x":{"command":"a","args":[1]}}"#,
    #"{"x":{"command":"a","env":{"KEY":false}}}"#, #"{"x":{"url":"https://example.org","headers":{"X":"a\nb"}}}"#,
    #"{"x":{"type":"sse","url":"https://example.org"}}"#,
  ] {
    t.expect((try? SharedMCPServer.imported(invalid, project: project)) == nil)
  }
  var blank = MCPForm(SharedMCPServer(project: project))
  t.expect(!blank.hasRequiredFields)
  blank.server.command = "example"
  blank.server.name = "  "
  t.expect(!blank.hasRequiredFields)
  blank.server.name = "docs"
  t.expect(blank.hasRequiredFields)
  blank.server.command = " \t"
  t.expect(!blank.hasRequiredFields)
  blank.http = true
  blank.server.url = " "
  t.expect(!blank.hasRequiredFields)
  blank.server.url = servers[0].url
  t.expect(blank.hasRequiredFields)
  blank.server.agents = []
  t.expect(!blank.hasRequiredFields)
  blank.server.agents = ["claude"]
  blank.server.fields = [.init()]
  t.expect(!blank.hasRequiredFields)
  blank.server.fields[0].key = "X-Example"
  t.expect(blank.hasRequiredFields)
  var form = MCPForm(servers[1])
  form.http = true
  t.expect(form.draft.fields.isEmpty && form.draft.command.isEmpty && form.draft.arguments.isEmpty)
  form.server.url = servers[0].url
  form.server.fields = servers[0].fields
  let httpDraft = form.draft
  form.http = false
  t.eq(form.draft, servers[1])
  form.http = true
  t.eq(form.draft, httpDraft)
  for kind in ["sse", "remote"] {
    do {
      _ = try SharedMCPServer.imported(#"{"docs":{"url":"https://example.org","type":"\#(kind)"}}"#, project: project)
      t.fail("unsupported type")
    } catch { t.eq(error.localizedDescription.contains("SSE"), kind == "sse") }
  }
  try withDirectory("mcp-store") { dir in
    let store = SharedMCPStore(directory: dir)
    try example.write(to: dir.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    t.eq(try store.load(), [])
    let second = Project(name: "Library", path: dir.path)
    let another = try SharedMCPServer.imported(example, project: second.id)[1]
    try store.save(servers + [another])
    t.eq(try store.load(), servers + [another])
    do {
      _ = try store.replacing(servers[1], with: s, in: servers + [another], projects: [second])
      t.fail("scope conflict")
    } catch { t.expect(error.localizedDescription.contains("Library")) }
    var duplicate = another
    duplicate.project = project
    t.expect((try? store.save(servers + [duplicate])) == nil)
    try store.save(servers)
    t.expect((try? store.save(servers + [s])) == nil)
    t.eq(try store.load(), servers)
    let global = try store.replacing(servers[1], with: s, in: servers)
    t.expect(global[1].id != s.id)
    t.expect((try? store.replacing(s, with: nil, in: servers)) == nil)
    var switched = global[1]
    switched.disabled.insert(project)
    let list = try store.replacing(global[1], with: switched, in: global)
    t.eq(list[1].id, global[1].id)
    t.eq(SharedMCPStore.disconnected(in: list, projects: nil), [])
    t.eq(SharedMCPStore.disconnected(in: list + [another], projects: [second]), [project])
    t.expect((try? store.forgetting(second.id, in: [])) == nil, "stale empty list cannot authorize removal")
    t.eq(try store.load(), list)
    let kept = try store.forgetting(project, in: list)
    t.eq(kept, [global[1]])
    t.eq(try store.replacing(global[1], with: nil, in: kept), [])
    try store.save([s])
    t.eq(try store.load(), [s])
    t.eq(try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int, 0o600)
    chmod(store.file.path, 0o644)
    t.expect((try? store.load()) == nil)
    chmod(store.file.path, 0o600)
    var invalid = servers[0]
    invalid.url = "file:///tmp"
    let damaged: JSON = [.object(["name": "broken"]), try JSON.parse(JSONEncoder().encode(invalid)),
      try JSON.parse(JSONEncoder().encode(s))]
    try damaged.data().write(to: store.file)
    let partial = try store.read()
    t.eq(partial.servers, [s])
    t.expect(partial.warning?.contains("broken") == true && partial.warning?.contains("docs") == true)
    t.expect((try? store.replacing(s, with: nil, in: [s])) == nil)
    t.expect((try? store.forgetting(project, in: partial.servers)) == nil)
    t.expect((try? store.forgetting(second.id, in: partial.servers)) == nil, "a broken row could belong to this project")
    t.eq(try JSON.parse(Data(contentsOf: store.file)), damaged)
    var other = another
    other.name = "unrelated"
    try store.save([other] + list)
    t.eq(try store.forgetting(projects: [project], in: [other] + list), [other, global[1]])
    t.eq(try store.load(), [other, global[1]])
    try Data("[{}]".utf8).write(to: store.file)
    t.expect((try? store.load()) == nil)
  }
}

func mcpLaunchTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let isolation = try IsolatedBridgeDir()
    defer { isolation.cleanup() }
    let bridge = SubagentBridgeServer(socketPath: isolation.socketPath, secretKey: SubagentBridgeServer.randomKey())
    let coordinator = SubagentCoordinator(bridge: bridge, helperPath: "/bin/echo", catalogURL: nil,
      stagingBaseDir: isolation.stagingDir)
    let store = SharedMCPStore(directory: isolation.directory)
    let id = UUID()
    var thread = ThreadInfo(projectID: id, agent: "codex", cwd: isolation.directory.path)
    var servers = try SharedMCPServer.imported(example, project: id)
    try store.save(servers)
    t.expect(coordinator.mcpServers(for: thread).isEmpty)
    coordinator.sharedMCP = store
    var launch: MCPLaunch?
    let plain = coordinator.mcpServers(for: thread, capabilities: ["sse": true]) { launch = $0 }
    t.eq(plain.map { $0["name"]?.string }, servers.map(\.agentKey))
    t.eq(launch?.unsupported, [])
    t.eq(launch?.ids, servers.map(\.id))
    t.eq(launch?.notice(for: thread, servers: servers), nil)
    t.expect(plain.allSatisfy { $0["args"]?.array?.first == "--shared-mcp" })
    t.eq(launch?.notice(for: thread, servers: []), MCPLaunch.pending)
    thread.parentThreadID = UUID()
    let all = coordinator.mcpServers(for: thread, capabilities: ["http": true]) { launch = $0 }
    t.eq(all.count, 2)
    t.eq(launch?.unsupported, [])
    t.eq(launch?.notice(for: thread, servers: servers), nil)
    t.expect(!JSON.array(all).compact.contains("masked-"))
    t.expect(all.allSatisfy { $0["args"]?.array?.first == "--shared-mcp" })
    let codex = AgentSpec.defaults.first { $0.id == "codex" }!
    let command = coordinator.tuiLaunchCommand(baseCommand: "codex resume demo", spec: codex, thread: thread) { launch = $0 }
    t.expect(command.contains("mcp_servers.\(servers[0].agentKey).command") && command.contains("mcp_servers.\(servers[1].agentKey).args"))
    t.expect(!command.contains("mcp_servers.docs.") && servers[0].agentKey.hasPrefix("wr_docs_"))
    var off = servers
    off[1].disabled.insert(id)
    t.eq(launch?.notice(for: thread, servers: off), MCPLaunch.pending)
    t.eq(launch?.notice(for: thread, servers: servers), nil)
    t.expect(!command.contains("masked-") && !command.contains("mcp_servers.walrus"))
    let base = isolation.stagingDir.appendingPathComponent(thread.id.uuidString.lowercased())
    chmod(base.path, 0o755)
    let flags = try SubagentSkill.codexConfigFlags(threadID: thread.id, socketPath: isolation.socketPath,
      token: "masked-token", helperExecutable: "/bin/echo", baseDir: isolation.stagingDir, servers: servers)
    t.expect(!flags.joined().contains("masked-"))
    t.eq(try FileManager.default.attributesOfItem(atPath: base.path)[.posixPermissions] as? Int, 0o700)
    t.expect(try PrivateMCPFile.read(base.appendingPathComponent("codex-bridge.json")) != nil)
    for (cli, path) in [("claude", "claude-plugin/.mcp.json"), ("agy", "agy-workspace/.agents/plugins/walrus/mcp_config.json")] {
      let result = coordinator.tuiLaunchCommand(baseCommand: cli, spec: codex, thread: thread)
      t.expect(result != cli && !result.contains("masked-"))
      let data = try Data(contentsOf: base.appendingPathComponent(path))
      t.expect(!String(decoding: data, as: UTF8.self).contains("masked-"))
      let entries = try JSON.parse(data)["mcpServers"]?.object
      t.eq(entries?.count, 2)
      t.eq(entries?[cli == "claude" ? "docs" : servers[0].agentKey]?["args"]?.array?.first, "--shared-mcp")
      t.expect(try PrivateMCPFile.read(base.appendingPathComponent(path)) != nil)
    }
    let custom = AgentSpec(id: "custom", name: "Custom", command: ["custom"])
    t.expect(!SubagentCoordinator.supportsTerminalMCP(custom))
    t.eq(coordinator.tuiLaunchCommand(baseCommand: "custom", spec: custom, thread: thread), "custom")
    servers[0].fields = []
    try store.save(servers)
    t.eq(coordinator.mcpServers(for: thread, capabilities: ["http": true]) { _ in }.first?["type"], "http")
    let relayed = coordinator.mcpServers(for: thread, capabilities: nil) { _ in }
    t.eq(relayed.first?["args"]?.array?.first, "--shared-mcp")
    t.expect(relayed.first?["url"] == nil)
    chmod(store.file.path, 0o644)
    _ = coordinator.tuiLaunchCommand(baseCommand: "codex", spec: codex, thread: thread) { launch = $0 }
    t.expect(launch?.unavailable == true)
    t.expect(launch?.notice(for: thread, servers: [])?.contains("sidebar") == true)
    chmod(store.file.path, 0o600)
    thread.isStatusAgent = true
    t.expect(coordinator.mcpServers(for: thread).isEmpty)
    thread.isStatusAgent = false
    thread.isRamblePlanner = true
    t.expect(coordinator.mcpServers(for: thread).isEmpty)
    t.eq(coordinator.tuiLaunchCommand(baseCommand: "codex", spec: codex, thread: thread), "codex")
  }
}

/// Exercise execve in a subprocess. Only this hard-coded command is available.
func runMCPExecFixture() throws -> Never {
  var server = try SharedMCPServer.imported(example, project: UUID())[1]
  server.command = "/bin/sh"
  server.arguments = ["-c", #"echo "$KEY" >&2; echo "${#KEY} $1 $#""#, "fixture", "a b"]
  try server.execute()
}

func mcpProbeTests(_ t: T) throws {
  let child = Shell.run([Bundle.main.executableURL!.path, "--mcp-exec-fixture"], timeout: 8)
  t.expect(child.ok)
  t.eq(child.stdout, "10 a b 1\n")
  t.expect(child.stderr.isEmpty)
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    var server = try SharedMCPServer.imported(example, project: UUID())[1]
    server.command = rig.python
    let script = #"""
    import json,sys,os,time,signal
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if os.fork()==0:
        open("grandchild","w").write(str(os.getpid()))
        time.sleep(60)
        os._exit(0)
    while not os.path.exists("grandchild"): time.sleep(.01)
    open("pid","w").write(str(os.getpid()))
    assert os.environ["KEY"]=="masked-env"
    for expected in ["initialize","notifications/initialized","tools/list","tools/list"]:
        request=json.loads(input())
        assert request["method"]==expected
        if sys.argv[1] in ["hang","cancel"]: time.sleep(60)
        if sys.argv[1]=="error":
            print(json.dumps(dict(id=request["id"],error=dict(code=-32123,message=os.environ["KEY"]))),flush=True)
            break
        if "id" not in request: continue
        result={"protocolVersion":"2025-06-18"} if expected=="initialize" else (
            {"tools":[{},{}]} if request["params"].get("cursor")=="next" else {"tools":[{}],"nextCursor":"next"})
        print(json.dumps(dict(id=request["id"],result=result)),flush=True)
    time.sleep(60)
    """#
    for mode in ["ok", "error", "hang", "cancel"] {
      let grandchild = rig.dir.appendingPathComponent("grandchild")
      try? FileManager.default.removeItem(at: grandchild)
      server.arguments = ["-c", script, mode]
      var result: String?
      let probe = Task { [server] in
        do { result = String(try await server.test(cwd: rig.dir.path, timeout: mode == "hang" ? 4 : 20)) }
        catch is CancellationError { result = "cancelled" }
        catch { result = error.localizedDescription }
      }
      if mode == "cancel" {
        t.expect(rig.wait { FileManager.default.fileExists(atPath: grandchild.path) })
        probe.cancel()
      }
      t.expect(rig.wait(15) { result != nil })
      t.eq(result, mode == "cancel" ? "cancelled" : mode == "ok" ? "3" : mode == "error" ? "initialize failed (MCP -32123)." : "Test timed out during initialize.")
      let pid = Int32(try String(contentsOf: rig.dir.appendingPathComponent("pid"), encoding: .utf8))
      t.expect(pid != nil && !FakeAgentRig.alive(pid))
      let childPID = Int32(try String(contentsOf: grandchild, encoding: .utf8))
      t.expect(childPID != nil && !FakeAgentRig.alive(childPID))
    }
  }
}

func mcpHostTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let project = Project(name: "Test", path: rig.dir.path)
    let store = makeStore(in: rig.dir)
    let secrets = SharedMCPStore(directory: rig.dir)
    let servers = try SharedMCPServer.imported(example, project: project.id)
    let capture = rig.dir.appendingPathComponent("session")
    let script = fakeAgentScript.replacingOccurrences(of: #"if "--gate-session" in sys.argv:"#,
      with: #"open("session","w").write(json.dumps(p["mcpServers"]));"# + "\n        " + #"if "--gate-session" in sys.argv:"#)
    try script.write(to: rig.script, atomically: true, encoding: .utf8)
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, "pid"])
    var config = WalrusConfig()
    config.agents = [spec]
    config.browserEnabled = false
    config.subagentsEnabled = false
    let thread = ThreadInfo(projectID: project.id, agent: spec.id, cwd: rig.dir.path)
    store.seed(project, [thread])
    store.flush()
    for old in [true, false] {
      try secrets.save([])
      let client = try SessionHostClient(helper: Bundle.main.executableURL!, store: store,
        handoffs: rig.dir.appendingPathComponent("hosts"), bridgePath: "/tmp/walrus-mcp-\(UUID()).sock",
        guiBuild: "test", hostFeatures: old ? [] : nil)
      defer { try? client.quit() }
      let session = client.session(thread, spec: spec, cached: [])
      client.sessionForDelivery = { _ in session }
      try client.start()
      try client.configure(config, projects: [project])
      client.startDrain()
      t.eq(client.supports(.sharedMCP), !old)
      // No configure or action to refresh MCP: the host reads it at connect.
      try secrets.save(servers)
      session.connect()
      guard rig.wait(12, { session.isConnected }) else { return t.fail(session.lastError ?? "connection failed") }
      let message = try JSON.parse(Data(contentsOf: capture))
      t.expect(!message.compact.contains("masked-"))
      if old {
        t.eq(message, [])
      } else {
        t.eq(session.mcpLaunch?.ids, servers.map(\.id))
        t.eq(session.mcpLaunch?.unsupported, [])
        if SubagentCoordinator.resolveHelperExecutable() != nil {
          t.eq(message.array?.map { $0["name"]?.string }, servers.map(\.agentKey))
        } else { t.expect(session.mcpLaunch?.unavailable == true) }
        client.index([thread])
        for corrupt in [true, false] {
          chmod(secrets.file.path, corrupt ? 0o644 : 0o600)
          var revision: MCPLaunch?
          var prepared: String?
          Task { prepared = try? await client.tui("codex", thread: thread) { revision = $0 } }
          t.expect(rig.wait(15) { prepared != nil })
          t.eq(revision?.unavailable, corrupt)
          t.eq(revision?.ids, corrupt ? [] : servers.map(\.id))
          t.eq(prepared?.contains("--shared-mcp"), !corrupt)
        }
        let wire = try SessionWire.delivery(session, returned: [])
        t.expect(!String(decoding: wire, as: UTF8.self).contains("masked-"))
        try SessionWire.replay(SessionWire.legacyDelivery(wire), to: session)
        t.expect(session.mcpLaunch == nil)
      }
    }
    t.expect(!String(decoding: try Data(contentsOf: store.stateURL), as: UTF8.self).contains("masked-"))
    t.expect(!String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains("masked-"))
    let summary = ThreadSession(thread: thread, spec: spec)
    summary.isHandoffSummarizer = true
    summary.mcpServersProvider = { t.fail("handoff requested servers"); return [] }
    defer { summary.terminateNow() }
    summary.connect()
    t.expect(rig.wait { summary.isConnected || summary.status == .error })
    t.eq(try JSON.parse(Data(contentsOf: capture)), [])
  }
}

func mcpHTTPTests(_ t: T) throws {
  for sse in [true, false] {
    var body = MCPBody(id: .int(1))
    let chunk = Data(repeating: 65, count: 1024 * 1024)
    for _ in 0..<16 { _ = try body.append(chunk, sse: sse) { _ in } }
    do {
      _ = try body.append(Data([10]), sse: sse) { _ in }
      t.fail("unbounded response")
    } catch { t.expect(error.localizedDescription.contains("16 MB")) }
  }
  var body = MCPBody(id: .string("1"))
  var reply: JSON?
  for byte in "data: {\"id\":\"1\",\r\ndata: \"result\":{}}\r\n\r\n".utf8 {
    if let value = try body.append(Data([byte]), sse: true, emit: { _ in }) { reply = value }
  }
  t.eq(reply?["result"], [:])
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let script = #"""
    import json
    from http.server import BaseHTTPRequestHandler, HTTPServer
    class MCP(BaseHTTPRequestHandler):
        def do_DELETE(self):
            self.send_response(204)
            self.end_headers()
        def do_POST(self):
            assert self.headers["Authorization"]=="masked-header"
            message=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            method=message["method"]
            if self.path=="/redirect":
                self.send_response(307)
                self.send_header("Location","/ok")
                self.end_headers()
                return
            if method!="initialize":
                assert self.headers["Mcp-Session-Id"]=="test"
                assert self.headers["MCP-Protocol-Version"]=="2025-06-18"
            if method=="notifications/initialized":
                self.server.ready=True
                self.send_response(202)
                self.end_headers()
                return
            listing=method=="tools/list"
            if listing: assert self.server.ready
            result={"tools":[{},{}]} if listing else {"protocolVersion":"2025-06-18"}
            body=json.dumps(dict(jsonrpc="2.0",id=message["id"],result=result))
            self.send_response(200)
            self.send_header("Mcp-Session-Id","test")
            self.send_header("Content-Type","text/event-stream" if listing else "application/json")
            self.end_headers()
            self.wfile.write(("event: message\ndata: "+body+"\n\n" if listing else body).encode())
    server=HTTPServer(("127.0.0.1",0),MCP)
    open("port","w").write(str(server.server_port))
    server.serve_forever()
    """#
    let mock = Process()
    mock.executableURL = URL(fileURLWithPath: rig.python)
    mock.currentDirectoryURL = rig.dir
    mock.arguments = ["-c", script]
    mock.standardError = FileHandle.nullDevice
    try mock.run()
    defer { mock.terminate(); mock.waitUntilExit() }
    let file = rig.dir.appendingPathComponent("port")
    guard rig.wait(10, { (try? String(contentsOf: file, encoding: .utf8).isEmpty) == false })
    else { return t.fail("HTTP fixture failed to start") }
    let port = try String(contentsOf: file, encoding: .utf8)
    var direct = try SharedMCPServer.imported(example, project: UUID())[0]
    direct.url = "http://127.0.0.1:\(port)/ok"
    var accepted: Bool?
    Task { [direct] in
      let http = MCPHTTP(direct, timeout: 10)
      defer { http.close() }
      do {
        _ = try await http.post(["id": 1, "method": "initialize"])
        let reply = try await http.post(["id": .null, "method": "notifications/initialized"])
        accepted = reply == nil
      } catch { accepted = false }
    }
    t.expect(rig.wait(15) { accepted != nil })
    t.eq(accepted, true)
    for path in ["ok", "redirect"] {
      var server = try SharedMCPServer.imported(example, project: UUID())[0]
      server.url = "http://127.0.0.1:\(port)/\(path)"
      var output: String?
      Task { [server] in
        do { output = String(try await server.test(cwd: rig.dir.path, timeout: 4)) }
        catch { output = error.localizedDescription }
      }
      t.expect(rig.wait { output != nil })
      t.eq(output, path == "ok" ? "2" : "Server returned HTTP 307.")
    }
  }
}
