import Foundation
import WalrusCore

func terminalDrawerTests(_ t: T) throws {
  let thread = UUID()
  let owner = TerminalOwner.thread(thread)
  let base = owner.sessionName
  var drawer = TerminalDrawer(owner: owner)
  let second = drawer.add(owner: owner)
  drawer.tabs[1].title = "Tests"
  let data = try JSONEncoder().encode(drawer)
  let live = [base, second.sessionName, base + "-1", base + "-other", Tmux.threadSessionName(UUID())]
  var restores = TerminalDrawer.Restores()
  func finish(_ request: TerminalDrawer.Restores.Request, data: Data?, sessions: [String]?) -> TerminalDrawer? {
    restores.finish(request, drawer: request.restore(data: data, sessions: sessions))
  }
  let lookup = restores.begin(owner, addingTab: true)
  t.expect(finish(lookup, data: data, sessions: nil) == nil, "a failed query must not mount or save even from the palette")
  t.expect(restores.failed.contains(owner), "offer a retry instead of a blank drawer")
  let retry = restores.begin(owner)
  let recovered = finish(retry, data: data, sessions: live)
  t.eq(recovered?.tabs.map(\.title), ["Terminal 1", "Tests", "Terminal 2"])
  t.eq(recovered?.active, second.id)
  t.expect(!restores.failed.contains(owner))
  let empty = restores.begin(owner)
  t.eq(finish(empty, data: data, sessions: [])?.tabs, [drawer.tabs[0]])

  let removed = restores.begin(owner)
  restores.cancel(owner)
  t.expect(finish(removed, data: data, sessions: live) == nil, "removal invalidates even an unloaded drawer")
  let oldCheckout = restores.begin(owner)
  restores.cancel(owner)
  let recreated = restores.begin(owner)
  t.expect(finish(oldCheckout, data: data, sessions: live) == nil, "recreation reuses the thread ID, never the old lookup")
  t.eq(finish(recreated, data: nil, sessions: [])?.tabs, [drawer.tabs[0]])
  let closing = restores.begin(owner, addingTab: true)
  restores.cancel(owner)
  let reopened = restores.begin(owner)
  t.expect(finish(closing, data: data, sessions: live) == nil, "a late palette action cannot add a tab after reopening")
  t.eq(finish(reopened, data: data, sessions: [base, second.sessionName])?.tabs, drawer.tabs)
  let superseded = restores.begin(owner)
  let latest = restores.begin(owner, addingTab: true)
  t.expect(finish(superseded, data: nil, sessions: nil) == nil && !restores.failed.contains(owner))
  t.eq(finish(latest, data: data, sessions: [base, second.sessionName])?.tabs.count, 3)

  // Both a chat and a checkout with no chat may have shells from both app versions.
  let folder = TerminalOwner.folder("/tmp/example-checkout")
  t.eq(owner.fileName, thread.uuidString + ".json")
  t.expect(folder.fileName.hasPrefix("f-") && !folder.fileName.contains("/"))
  for target in [owner, folder] {
    let numbered = target.sessionName + "-2"
    let uuid = target.sessionName + "-" + UUID().uuidString.lowercased()
    let running = [numbered, uuid, Tmux.threadSessionName(UUID()), target.sessionName + "-0"]
    var first = TerminalDrawer.restore(owner: target, data: nil, sessions: running)
    t.eq(Set(first.tabs.map(\.sessionName)), [numbered, uuid])
    first.tabs.sort { $0.sessionName == uuid && $1.sessionName != uuid }
    first.tabs[0].title = "Server"
    first.tabs[1].title = "Build"
    for tab in first.tabs {
      first.active = tab.id
      let file = try JSONEncoder().encode(first)
      let next = TerminalDrawer.restore(owner: target, data: file, sessions: running.reversed())
      t.eq(next.tabs.map(\.sessionName), [uuid, numbered])
      t.eq(next.tabs.map(\.title), ["Server", "Build"])
      t.eq(next.tabs.first { $0.id == next.active }?.sessionName, tab.sessionName)
      t.expect(!next.tabs.contains { $0.sessionName == target.sessionName }, "the closed first tab stays closed")
    }
  }
  let chatRequest = restores.begin(owner)
  let folderRequest = restores.begin(folder)
  restores.cancel(owner)
  t.expect(finish(chatRequest, data: data, sessions: live) == nil)
  t.eq(finish(folderRequest, data: nil, sessions: [folder.sessionName])?.tabs.first?.sessionName, folder.sessionName)

  var restored = TerminalDrawer.restore(owner: owner, data: data, sessions: live)
  t.eq(restored.tabs.map(\.sessionName), Array(live.prefix(3)))
  t.eq(restored.tabs[1].title, "Tests")
  t.eq(restored.active, second.id)
  t.expect(!live.contains(restored.add(owner: owner).sessionName))
  let gone = TerminalDrawer.restore(owner: owner, data: data, sessions: [base])
  t.eq(gone.tabs.count, 1)
  t.eq(gone.active, thread)
  t.eq(TerminalDrawer.restore(owner: owner, data: data, sessions: [second.sessionName]).tabs.map(\.title), ["Tests"])
  t.eq(TerminalDrawer.restore(owner: owner, data: Data(), sessions: []).active, thread)
  let old = TerminalDrawer.restore(owner: owner, data: nil, sessions: [base + "-1", base])
  t.eq(old.tabs.map(\.title), ["Terminal 1", "Terminal 2"])
  let mixed = Data(#"{"tabs":[false,{"id":"\#(second.id)","title":"Kept","sessionName":"\#(second.sessionName)"}]}"#.utf8)
  t.eq(TerminalDrawer.restore(owner: owner, data: mixed, sessions: live).tabs.first?.title, "Kept")

  var limit = ReattachLimit()
  let start = Date(timeIntervalSince1970: 0)
  var allowed: [Bool] = []
  for i in 0..<4 {
    limit.attached("a", at: start + Double(i))
    allowed.append(limit.allow("a", at: start + Double(i) + 5))
  }
  t.eq(allowed, [true, true, true, false])  // a client that keeps failing is left alone
  limit.attached("a", at: start + 100)
  t.eq(limit.allow("a", at: start + 200), true)  // one that lasted starts the count again
}

/// The attach command must not depend on how the shared tmux server was started: another
/// tool on the same socket can start it with a status bar and remain-on-exit.
func tmuxTests(_ t: T) throws {
  let confDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-tmux-conf-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: confDir) }
  let cmd = Tmux.attachCommand(name: "s-abc", cwd: "/tmp/my dir", command: "claude --resume", confDir: confDir)
  func index(_ s: String) -> String.Index? { cmd.range(of: s)?.lowerBound }

  let expectedConf = confDir.appendingPathComponent("tmux.conf").path
  let expectedCopyMode = confDir.appendingPathComponent("tmux-copy-mode.conf").path
  t.expect(cmd.contains("-f \(Shell.quote(expectedConf))"), "uses confDir tmux.conf")
  t.expect(cmd.contains("source-file \(Shell.quote(expectedCopyMode))"), "uses confDir tmux-copy-mode.conf")
  t.expect(FileManager.default.fileExists(atPath: expectedConf), "wrote tmux.conf in confDir")
  t.expect(FileManager.default.fileExists(atPath: expectedCopyMode), "wrote tmux-copy-mode.conf in confDir")

  t.expect(cmd.hasPrefix("cd '/tmp/my dir' && "), "starts in the working directory")
  guard let has = index("has-session -t '=s-abc' "), let create = index("new-session -d -s s-abc "),
    let status = index("set-option -t '=s-abc:' status off"), let attach = index("attach-session")
  else {
    t.expect(false, "command has every step: \(cmd)")
    return
  }
  t.expect(has < create && create < status && status < attach, "check → create detached → options → attach")
  t.expect(cmd.contains("claude --resume'"), "the session command runs on creation")
  t.expect(cmd.contains("cd / && ") && cmd.contains("new-session -d -s s-abc -c '/tmp/my dir'"),
    "the server never starts in a folder that can be removed")
  t.expect(cmd.contains("remain-on-exit off"), "exit ends the session even if the server keeps dead panes")
  t.expect(!cmd[attach...].contains("set-option"), "nothing chained after attaching (it would wait for detach)")
  t.expect(cmd.hasSuffix("attach-session -t '=s-abc' 2>/dev/null || true; }"), "attaches last, exactly that session")
  t.expect(!cmd.contains(" =s-abc"), "targets are quoted (zsh expands a bare =word)")

  // Closing a terminal asks first only when something other than the shell is running.
  for shell in ["zsh", "-zsh", "bash", "fish", "sh", "login", "/bin/zsh"] { t.expect(Tmux.isShell(shell), shell) }
  for busy in ["vim", "npm", "node", "zshdb", "ssh", "claude"] { t.expect(!Tmux.isShell(busy), busy) }

  // Run it for real the way Ghostty does (`zsh -lc`), on a private socket whose server was
  // started by "another tool" with a status bar and remain-on-exit. There's no terminal
  // here, so the attach fails (as at a 0×0 launch, tput reports nothing) — the session
  // must still exist, at tmux's default size, with Walrus's options.
  guard Tmux.available else { return }
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
  let tmux = Shell.which("tmux") ?? "tmux"
  Shell.run([tmux, "-L", socket, "-f", "/dev/null", "start-server", ";", "set", "-g", "status", "on", ";",
             "set", "-g", "remain-on-exit", "on", ";", "new-session", "-d", "-s", "other"])
  let socketPath = Shell.run([tmux, "-L", socket, "display", "-p", "#{socket_path}"]).stdout
    .trimmingCharacters(in: .whitespacesAndNewlines)
  defer {
    Shell.run([tmux, "-L", socket, "kill-server"])
    if !socketPath.isEmpty { try? FileManager.default.removeItem(atPath: socketPath) }
  }
  let run = Shell.run(["/bin/zsh", "-lc", Tmux.attachCommand(name: "tui-1", cwd: "/tmp", socket: socket, confDir: confDir)])
  t.expect(run.ok, "no launch failure: \(run.stderr)")
  let shown = Shell.run([tmux, "-L", socket, "display", "-p", "-t", "=tui-1:", "#{status} #{remain-on-exit} #{mouse}"])
  t.eq(shown.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "off off 1")
  let other = Shell.run([tmux, "-L", socket, "display", "-p", "-t", "=other:", "#{status} #{remain-on-exit}"])
  t.eq(other.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "on on")

  // Use the real shell command on this private socket. Staging a new launch
  // must not overwrite the report of a process that was already running.
  let thread = ThreadInfo(projectID: UUID(), agent: "codex", cwd: "/tmp")
  let server = SharedMCPServer(project: thread.projectID)
  let empty = MCPLaunch(ids: []), enabled = MCPLaunch(ids: [server.id])
  func mount(_ name: String, report: MCPLaunch, attachOnly: Bool = false) {
    let command = Tmux.attachCommand(name: name, cwd: "/tmp", command: "sleep 90",
      socket: socket, confDir: confDir, attachOnly: attachOnly, mcp: report)
    t.expect(Shell.run(["/bin/zsh", "-lc", command]).ok)
  }
  t.eq(Tmux.terminalMCP("missing", socket: socket), nil)
  mount("vanished", report: enabled, attachOnly: true)
  t.expect(!Tmux.hasSession("vanished", socket: socket))
  mount("tui-1", report: enabled, attachOnly: true)
  t.eq(Tmux.terminalMCP("tui-1", socket: socket), .unknown)
  t.expect(Tmux.TerminalMCP.unknown.notice(for: thread, servers: [])?.contains("Restart") == true)
  for (name, first, next) in [("off", empty, enabled), ("on", enabled, empty)] {
    mount(name, report: first)
    t.eq(Tmux.terminalMCP(name, socket: socket), .launched(first))
    mount(name, report: next)
    let restored = Tmux.terminalMCP(name, socket: socket)
    t.eq(restored, .launched(first))
    t.eq(restored?.notice(for: thread, servers: first == empty ? [server] : []), MCPLaunch.pending)
    t.eq(restored?.notice(for: thread, servers: first == empty ? [] : [server]), nil)
  }

  // Copy mode (a scroll up or a drag) must not swallow typing: every key leaves it and
  // reaches the program, and only the mouse keeps tmux's scroll and selection bindings.
  for table in ["copy-mode", "copy-mode-vi"] {
    let keys = Shell.run([tmux, "-L", socket, "list-keys", "-T", table]).stdout
      .split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true) }
      .filter { $0.count > 3 }.map { String($0[3]) }
    t.expect(keys.contains("Any") && keys.contains("WheelUpPane") && keys.contains("MouseDragEnd1Pane"),
      "\(table): pass-through and mouse bindings: \(keys)")
    t.expect(!keys.contains("q") && !keys.contains("g") && !keys.contains("Enter"), "\(table): no keyboard commands")
  }

  // The foreground command of a live session; nil for one that doesn't exist.
  Shell.run([tmux, "-L", socket, "new-session", "-d", "-s", "busy", "sleep 30"])
  var busy: String?
  spin(2) {  // the session's shell needs a moment to exec the command
    busy = Tmux.foregroundCommand("busy", socket: socket, timeout: 5)
    return busy == "sleep"
  }
  t.eq(busy, "sleep")
  t.eq(Tmux.foregroundCommand("missing", socket: socket, timeout: 5), nil)

  // A command that dies at once takes its session along; that ends quietly, not as a failure.
  let gone = Shell.run([
    "/bin/zsh", "-lc", Tmux.attachCommand(name: "tui-2", cwd: "/tmp", command: "true", socket: socket, confDir: confDir),
  ])
  t.expect(gone.ok, "an instantly-exiting command doesn't fail the launch")

  // Session variables (Terminal UI agents' marker and PATH) reach the command but never the
  // server's global environment, which the user's own panes inherit.
  let out = NSTemporaryDirectory() + "walrus-tmux-env-\(UUID().uuidString)"
  defer { try? FileManager.default.removeItem(atPath: out) }
  _ = Shell.run(["/bin/zsh", "-lc", Tmux.attachCommand(
    name: "tui-3", cwd: "/tmp", command: "sh -c 'echo \"$WALRUS_AGENT|$WALRUS_T\" > \(out)'",
    environment: ["WALRUS_AGENT": "1", "WALRUS_T": "a b'c"], socket: socket, confDir: confDir)])
  spin(1) { FileManager.default.fileExists(atPath: out) }
  t.eq((try? String(contentsOfFile: out, encoding: .utf8))?.trimmingCharacters(in: .newlines), "1|a b'c")
  let global = Shell.run([tmux, "-L", socket, "show-environment", "-g"]).stdout
  t.expect(!global.contains("WALRUS_AGENT") && !global.contains("WALRUS_T="), "session-scoped only")
}

/// A tmux 3.8 server whose own folder was deleted starts every later pane in it, `-c` or not, and
/// without `extended-keys` Shift+Return reaches an agent's TUI as Return.
func tmuxOpeningAndKeyTests(_ t: T) throws {
  guard Tmux.available else { return }
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent("walrus-tmux-open-\(UUID().uuidString)", isDirectory: true)
  let doomed = root.appendingPathComponent("doomed"), kept = root.appendingPathComponent("kept #{x} #S;")
  for dir in [doomed, kept] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
  let tmux = Shell.which("tmux") ?? "tmux"
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))", fresh = socket + "-fresh"
  Shell.run([tmux, "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "first"], cwd: doomed.path)
  var socketPaths: [String] = []
  defer {
    for name in [socket, fresh] { Shell.run([tmux, "-L", name, "kill-server"]) }
    for path in socketPaths { try? fm.removeItem(atPath: path) }
    try? fm.removeItem(at: root)
  }
  /// Creates a session as Ghostty does and returns where its command really ran.
  func whereItRuns(_ name: String, socket: String) -> String {
    let out = root.appendingPathComponent(name + ".txt").path
    let command = Tmux.attachCommand(
      name: name, cwd: kept.path, command: "/bin/pwd -P > \(Shell.quote(out)) 2>&1; sleep 30",
      socket: socket, confDir: root)
    t.expect(Shell.run(["/bin/zsh", "-lc", command]).ok, name)
    var text = ""
    spin(5) {
      text = ((try? String(contentsOfFile: out, encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines)
      return !text.isEmpty
    }
    return text
  }
  try fm.removeItem(at: doomed)
  t.expect(whereItRuns("after", socket: socket).hasSuffix(kept.path), "a server that lost its folder")
  t.expect(whereItRuns("new", socket: fresh).hasSuffix(kept.path), "a new server")
  for name in [socket, fresh] {
    socketPaths.append(Shell.run([tmux, "-L", name, "display", "-p", "#{socket_path}"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines))
  }
  let home = Shell.run([tmux, "-L", fresh, "display", "-p", "-t", "=new:", "#{session_path}"]).stdout
  t.eq(home.trimmingCharacters(in: .newlines), kept.path)

  // A program that asks for modified keys, as Claude Code and Codex do.
  let out = root.appendingPathComponent("keys.bin").path
  let reader = "printf '\\033[>4;2m'; stty raw -echo; echo > \(Shell.quote(out + ".ready")); "
    + "dd bs=1 count=7 of=\(Shell.quote(out)) 2>/dev/null; sleep 30"
  t.expect(Shell.run(["/bin/zsh", "-lc", Tmux.attachCommand(
    name: "keys", cwd: kept.path, command: reader, socket: fresh, confDir: root)]).ok)
  spin(5) { fm.fileExists(atPath: out + ".ready") }
  Thread.sleep(forTimeInterval: 0.3)
  Shell.run([tmux, "-L", fresh, "send-keys", "-t", "=keys:", "S-Enter"])
  var got = ""
  spin(5) {
    got = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
    return got.utf8.count == 7
  }
  t.eq(got, "\u{1B}[13;2u")
}

/// `Tmux.isDead` parsing: empty output (no panes reported) is unknown, never dead.
func tmuxDeadParsingTests(_ t: T) throws {
  t.expect(!Tmux.allPanesDead(""), "empty output is not dead")
  t.expect(!Tmux.allPanesDead("\n"), "blank output is not dead")
  t.expect(Tmux.allPanesDead("1\n"), "one dead pane")
  t.expect(Tmux.allPanesDead("1\n1\n"), "all dead")
  t.expect(!Tmux.allPanesDead("1\n0\n"), "a live pane keeps the session alive")
  t.expect(!Tmux.allPanesDead("0\n"), "live")
}

/// A grandchild holding stdout open must not keep the read handlers installed after exit.
func rpcLingeringStdoutTests(_ t: T) throws {
  let c = RPCConnection(
    executable: "/bin/sh", arguments: ["-c", "sleep 8 & exit 0"], environment: ProcessInfo.processInfo.environment,
    cwd: nil, deliveryQueue: DispatchQueue(label: "rpc.lingering"))
  let sem = DispatchSemaphore(value: 0)
  c.onExit = { _, _ in sem.signal() }
  try c.start()
  t.expect(sem.wait(timeout: .now() + 6) == .success, "exit reported despite the grandchild")
  t.expect(!c.hasReadHandlers, "read handlers cleared on finish")
}
