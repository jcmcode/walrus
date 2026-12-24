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
  try withDirectory("mcp-store") { dir in
    let store = SharedMCPStore(directory: dir)
    try example.write(to: dir.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    t.eq(try store.load(), [])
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
    let kept = try store.forgetting(project, in: list)
    t.eq(kept, [global[1]])
    t.eq(try store.replacing(global[1], with: nil, in: kept), [])
    try store.save([s])
    t.eq(try store.load(), [s])
    t.eq(try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int, 0o600)
    chmod(store.file.path, 0o644)
    t.expect((try? store.load()) == nil)
    chmod(store.file.path, 0o600)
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
    t.eq(plain.map { $0["name"]?.string }, ["local"])
    t.eq(launch?.unsupported, ["docs"])
    t.eq(launch?.ids, servers.map(\.id))
    t.expect(launch?.notice(for: thread, agent: "Example", servers: servers)?.contains("Skipped docs") == true)
    t.eq(launch?.notice(for: thread, agent: "Example", servers: []), MCPLaunch.pending)
    thread.parentThreadID = UUID()
    let all = coordinator.mcpServers(for: thread, capabilities: ["http": true]) { launch = $0 }
    t.eq(all.count, 2)
    t.eq(launch?.unsupported, [])
    t.eq(launch?.notice(for: thread, agent: "Example", servers: servers), nil)
    t.expect(!JSON.array(all).compact.contains("masked-"))
    t.expect(all.allSatisfy { $0["args"]?[0] == "--shared-mcp" })
    let codex = AgentSpec.defaults.first { $0.id == "codex" }!
    let command = coordinator.tuiLaunchCommand(baseCommand: "codex resume demo", spec: codex, thread: thread)
    t.expect(command.contains("mcp_servers.docs.command") && command.contains("mcp_servers.local.args"))
    t.expect(!command.contains("masked-") && !command.contains("mcp_servers.walrus"))
    let flags = try SubagentSkill.codexConfigFlags(threadID: thread.id, socketPath: isolation.socketPath,
      token: "masked-token", helperExecutable: "/bin/echo", baseDir: isolation.stagingDir, servers: servers)
    t.expect(!flags.joined().contains("masked-"))
    let base = isolation.stagingDir.appendingPathComponent(thread.id.uuidString.lowercased())
    for (cli, path) in [("claude", "claude-plugin/.mcp.json"), ("agy", "agy-workspace/.agents/plugins/walrus/mcp_config.json")] {
      let result = coordinator.tuiLaunchCommand(baseCommand: cli, spec: codex, thread: thread)
      t.expect(result != cli && !result.contains("masked-"))
      let data = try Data(contentsOf: base.appendingPathComponent(path))
      t.expect(!String(decoding: data, as: UTF8.self).contains("masked-"))
      t.eq(try JSON.parse(data)["mcpServers"]?.object?.count, 2)
    }
    let custom = AgentSpec(id: "custom", name: "Custom", command: ["custom"])
    t.expect(!SubagentCoordinator.supportsTerminalMCP(custom))
    t.eq(coordinator.tuiLaunchCommand(baseCommand: "custom", spec: custom, thread: thread), "custom")
    servers[0].fields = []
    try store.save(servers)
    t.eq(coordinator.mcpServers(for: thread, capabilities: ["http": true]) { _ in }.first?["type"], "http")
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
    open("pid","w").write(str(os.getpid()))
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    assert os.environ["KEY"]=="masked-env"
    for expected in ["initialize","notifications/initialized","tools/list","tools/list"]:
        request=json.loads(input())
        assert request["method"]==expected
        if sys.argv[1]=="hang": time.sleep(60)
        if sys.argv[1]=="error":
            print(json.dumps(dict(id=request["id"],error=dict(code=-32123,message=os.environ["KEY"]))),flush=True)
            break
        if "id" not in request: continue
        result={"protocolVersion":"2025-06-18"} if expected=="initialize" else (
            {"tools":[{},{}]} if request["params"].get("cursor")=="next" else {"tools":[{}],"nextCursor":"next"})
        print(json.dumps(dict(id=request["id"],result=result)),flush=True)
    time.sleep(60)
    """#
    for mode in ["ok", "error", "hang"] {
      server.arguments = ["-c", script, mode]
      var result: String?
      Task { [server] in
        do { result = String(try await server.test(cwd: rig.dir.path, timeout: mode == "hang" ? 1 : 5)) }
        catch { result = error.localizedDescription }
      }
      t.expect(rig.wait { result != nil })
      t.eq(result, mode == "ok" ? "3" : mode == "error" ? "initialize failed (MCP -32123)." : "Test timed out during initialize.")
      let pid = Int32(try String(contentsOf: rig.dir.appendingPathComponent("pid"), encoding: .utf8))
      t.expect(pid != nil && !FakeAgentRig.alive(pid))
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
        t.eq(session.mcpLaunch?.unsupported, ["docs"])
        if SubagentCoordinator.resolveHelperExecutable() != nil {
          t.eq(message.array?.map { $0["name"]?.string }, ["local"])
        } else { t.expect(session.mcpLaunch?.unavailable == true) }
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
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let script = #"""
    import json
    from http.server import BaseHTTPRequestHandler, HTTPServer
    class MCP(BaseHTTPRequestHandler):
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
