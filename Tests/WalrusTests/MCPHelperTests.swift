import Foundation
import WalrusCore

func mcpHelperTests(_ t: T) throws {
  let helper = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("walrus-mcp").path
  guard FileManager.default.isExecutableFile(atPath: helper) else { return t.fail("Build walrus-mcp first") }
  let isolation = try IsolatedBridgeDir()
  defer { isolation.cleanup() }
  let dir = isolation.directory
  var env = ["HOME": dir.path, "CFFIXED_USER_HOME": dir.path, "PATH": "/usr/bin:/bin"]
  let bridge = SubagentBridgeServer(socketPath: isolation.socketPath, secretKey: SubagentBridgeServer.randomKey())
  bridge.handler = { _, method, _ in
    guard method == "bridge/meta" else { throw MCPProblem("Unexpected call") }
    return ["subagentTools": true]
  }
  try bridge.start()
  defer { bridge.stop() }
  let thread = UUID()
  let token = bridge.register(threadID: thread, depth: 0)
  let flags = try SubagentSkill.codexConfigFlags(threadID: thread, socketPath: isolation.socketPath,
    token: token, helperExecutable: helper, baseDir: isolation.stagingDir, servers: [])
  let file = isolation.stagingDir.appendingPathComponent(thread.uuidString.lowercased() + "/codex-bridge.json")
  t.expect(flags.contains(where: { $0.contains(file.path) }) && !flags.joined().contains(token))
  func runBridge(_ url: URL) -> Shell.Result {
    Shell.runWithInput(helper, ["--codex-bridge", url.path], input: """
      {"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
      {"jsonrpc":"2.0","id":2,"method":"tools/list"}

      """, cwd: dir.path, timeout: 15, env: env)
  }
  let live = runBridge(file)
  t.expect(live.ok && live.stderr.isEmpty && !live.stdout.contains(token))
  let messages = live.stdout.split(separator: "\n").compactMap { try? JSON.parse(String($0)) }
  t.eq(messages.first?["result"]?["serverInfo"]?["name"], "walrus")
  t.expect(messages.last?["result"]?["tools"]?.array?.contains(where: { $0["name"] == "spawn_agent" }) == true)
  let link = dir.appendingPathComponent("link")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
  t.eq(runBridge(link).status, 1)
  chmod(file.path, 0o644)
  t.eq(runBridge(file).status, 1)
  t.eq(runBridge(dir).status, 1)

  #if DEBUG
  let store = SharedMCPStore(directory: dir)
  let servers = try SharedMCPServer.imported(#"""
    {"library":{"command":"library-fixture","args":["a b"],"env":{"EXAMPLE":"fixture"}},
     "remote":{"url":"http://127.0.0.1:1/mcp","headers":{"Authorization":"fixture"}}}
    """#, project: UUID())
  try store.save(servers)
  let directory = dir.appendingPathComponent(".nvm/bin")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  func script(_ file: URL, _ body: String) throws {
    try ("#!/bin/sh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
    chmod(file.path, 0o700)
  }
  try script(directory.appendingPathComponent("library-fixture"), #"""
    echo "$EXAMPLE" >&2
    echo "$EXAMPLE $1 $# $PATH"
    """#)
  let login = dir.appendingPathComponent("login")
  try script(login, #"""
    echo started > login-started
    echo "__WALRUS_PATH__$HOME/.nvm/bin:/usr/bin:/bin__WALRUS_END__"
    """#)
  env["SHELL"] = login.path
  env["PATH"] = ".:relative:\(directory.path):/opt/homebrew/bin:/usr/bin:/bin"
  let args = servers[0].helperArgs(store: store)
  t.eq(args, ["--shared-mcp", servers[0].id.uuidString, "--test-support-dir", dir.path])
  t.eq(Shell.runWithInput(helper, Array(args.prefix(3)) + ["."], input: "", cwd: dir.path,
    timeout: 12, env: env).status, 1)
  let rich = Shell.runWithInput(helper, args, input: "", cwd: dir.path, timeout: 12, env: env)
  t.expect(rich.ok && rich.stderr.isEmpty)
  t.eq(rich.stdout, "fixture a b 1 \(directory.path):/opt/homebrew/bin:/usr/bin:/bin\n")
  t.expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("login-started").path))
  env["PATH"] = "/usr/bin:/bin"
  let minimal = Shell.runWithInput(helper, args, input: "", cwd: dir.path, timeout: 12, env: env)
  t.expect(minimal.ok && minimal.stdout.contains(".nvm/bin") && minimal.stdout.contains("/opt/homebrew/bin")
    && minimal.stdout.contains(".local/bin"))
  guard let python = Shell.which("python3") else { return t.fail("python3 required") }
  let http = Shell.runWithInput(python, ["-c", httpFixture, helper] + servers[1].helperArgs(store: store),
    input: "", cwd: dir.path, timeout: 55, env: env)
  t.expect(http.ok, "HTTP helper: \(http.stderr)")
  t.eq(http.stdout, "ok\n")
  #endif
}

/// Send the handshake in one write. A strict server rejects every out-of-order
/// POST, including a tools/list before notifications/initialized has returned.
private let httpFixture = #"""
import json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
started, cancelled, hanging, deleted = [threading.Event() for _ in range(4)]
state = dict(count=0, ready=False, attempts=0)
class MCP(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def status(self,code):
        self.send_response(code)
        self.end_headers()
    def do_DELETE(self):
        assert self.headers["Mcp-Session-Id"] == str(state["count"])
        deleted.set()
        self.status(204)
    def do_POST(self):
        assert self.headers["Authorization"] == "fixture"
        m=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        method=m["method"]
        if method=="initialize":
            assert not self.headers.get("Mcp-Session-Id")
            time.sleep(.15)
            state["count"]+=1
            state["ready"]=False
            result={"protocolVersion":"2025-06-18"}
        else:
            assert self.headers["Mcp-Session-Id"]==str(state["count"])
            assert self.headers["MCP-Protocol-Version"]=="2025-06-18"
            if method=="notifications/initialized":
                time.sleep(.15)
                state["ready"]=True
                return self.status(202)
            assert state["ready"]
            if method=="notifications/cancelled":
                assert m["params"]["requestId"]==3 and m["id"] is None
                cancelled.set()
                return self.status(202)
            if method=="tools/list" and state["count"]==1: return self.status(404)
            if method=="expire":
                state["attempts"]+=1
                return self.status(404)
            if method=="slow":
                started.set()
                assert cancelled.wait(12)
            if method=="hang":
                hanging.set()
                return time.sleep(30)
            result={"tools":[{}]}
        self.send_response(200)
        if method=="initialize": self.send_header("Mcp-Session-Id",str(state["count"]))
        sse=method=="tools/list"
        self.send_header("Content-Type","text/event-stream" if sse else "application/json")
        self.end_headers()
        if sse:
            self.wfile.write(b': keepalive\r\ndata: {"method":"notifications/progress","params":{}}\r\n\r\n')
            self.wfile.write(b'data: {"jsonrpc":"2.0","id":2,\r\ndata: "result":{"tools":[{}]}}\r\n\r\n')
            self.wfile.flush()
            time.sleep(30)
        else:
            self.wfile.write(json.dumps(dict(jsonrpc="2.0",id=m["id"],result=result)).encode())
server=ThreadingHTTPServer(("127.0.0.1",0),MCP)
threading.Thread(target=server.serve_forever,daemon=True).start()
path="mcp-servers.json"
entries=json.load(open(path))
entries[1]["url"]="http://127.0.0.1:%s/mcp"%server.server_port
entries.insert(0,{"name":"broken"})
with open(path,"w") as f: json.dump(entries,f)
p=subprocess.Popen(sys.argv[1:],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
try:
    def send(*messages):
        p.stdin.write("".join(json.dumps(dict(jsonrpc="2.0",method=m,id=i,params=params))+"\n"
                              for m,i,params in messages))
        p.stdin.flush()
    def read(): return json.loads(p.stdout.readline())
    send(("initialize",1,{}),("notifications/initialized",None,{}),("tools/list",2,{}))
    assert read()["result"]["protocolVersion"]=="2025-06-18"
    assert read()["method"]=="notifications/progress"
    assert read()["result"]["tools"]==[{}] and state["count"]==2
    send(("slow",3,{}))
    assert started.wait(12)
    send(("notifications/cancelled",None,{"requestId":3}))
    assert read()["id"]==3 and cancelled.is_set()
    send(("expire",4,{}))
    assert read()["error"]["code"]==-32603 and state["count"]==3 and state["attempts"]==2
    send(("hang",5,{}))
    assert hanging.wait(12)
    p.stdin.close()
    assert p.wait(timeout=10)==0 and deleted.is_set()
    assert not p.stderr.read()
    print("ok")
finally:
    if p.poll() is None: p.kill()
    p.wait()
    server.shutdown()
"""#
