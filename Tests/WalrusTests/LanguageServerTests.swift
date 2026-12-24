import Foundation
import WalrusCore

func editorLSPParsingTests(_ t: T) throws {
  // Framing: split anywhere, several at once, noise before a header.
  func frame(_ s: String) -> Data { Data("Content-Length: \(s.utf8.count)\r\n\r\n\(s)".utf8) }
  let wire = Data("starting up\n".utf8) + frame("{\"a\":\"é\"}") + Data("content-length: 2\r\nContent-Type: x\r\n\r\n{}".utf8) + frame("")
  for size in [1, 3, 7, wire.count] {
    var buffer = HeaderBuffer()
    var out: [String] = []
    var at = 0
    while at < wire.count {
      out += buffer.feed(wire[at..<min(at + size, wire.count)]).map { String(decoding: $0, as: UTF8.self) }
      at += size
    }
    t.eq(out, ["{\"a\":\"é\"}", "{}", ""])
  }

  let text = "let a = 1\r\nlet 👍🏽 = 2\nend"
  let index = LineIndex(text)
  // Every place but the middle of a \r\n, which is the end of its line.
  for offset in 0...index.length where offset != 10 { t.eq(index.offset(of: index.position(at: offset)), offset) }
  t.eq(index.offset(of: LSPPosition(line: 99, character: 0)), index.length)
  t.eq(index.offset(of: LSPPosition(line: 2, character: 99)), index.length)
  t.eq(index.offset(of: LSPPosition(line: 0, character: .max)), 9)
  t.eq(index.offset(of: LSPPosition(line: 1, character: .max)), index.starts[2] - 1)

  func edit(_ l: Int, _ c: Int, _ l2: Int, _ c2: Int, _ s: String) -> LSPTextEdit {
    LSPTextEdit(range: LSPRange(start: LSPPosition(line: l, character: c), end: LSPPosition(line: l2, character: c2)), newText: s)
  }
  t.eq(LSPTextEdit.apply([edit(1, 0, 1, 1, "B"), edit(0, 0, 0, 1, "A")], to: "a\nb\n"), "A\nB\n")
  t.eq(LSPTextEdit.apply([edit(0, 0, 0, 0, "1"), edit(0, 0, 0, 0, "2")], to: "x"), "12x")
  t.eq(LSPTextEdit.apply([edit(0, 0, 0, 2, "z"), edit(0, 1, 0, 3, "y")], to: "abc"), nil)
  t.eq(LSPTextEdit.apply([edit(0, 0, 0, 999_999, "A")], to: "a\r\nb"), "A\r\nb")  // a whole line, not its ending
  t.eq(LSPTextEdit.apply([], to: "abc"), "abc")

  let items = LSPCompletion.ordered([
    LSPCompletion(id: 0, label: "print(_:)", filter: "print", sort: "b"), LSPCompletion(id: 1, label: "Printer", sort: "a"),
    LSPCompletion(id: 2, label: "sprint", sort: "0"),
  ])
  t.eq(LSPCompletion.matching("pr", in: items).map(\.id), [0, 1])
  t.eq(LSPCompletion.matching("Pr", in: items).map(\.id), [1, 0])
  t.eq(LSPCompletion.matching("", in: items).map(\.id), [2, 1, 0])

  try withDirectory("lsp-root") { dir in
    let fm = FileManager.default
    let swift = LanguageServerSpec.spec(for: .swift)!
    let file = dir.appendingPathComponent("repo/pkg/Sources/a.swift")
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    t.expect(swift.root(for: file) == nil, "a loose file starts nothing")
    try fm.createDirectory(at: dir.appendingPathComponent("repo/.git"), withIntermediateDirectories: true)
    t.eq(swift.root(for: file)?.lastPathComponent, "repo")
    try "".write(to: dir.appendingPathComponent("repo/pkg/Package.swift"), atomically: true, encoding: .utf8)
    t.eq(swift.root(for: file)?.lastPathComponent, "pkg")
    t.expect(swift.root(for: dir.appendingPathComponent("repo/pkg/.build/x/a.swift")) == nil, "not inside dependencies")
  }
  t.expect(LanguageServerSpec.spec(for: .plain) == nil)
  t.eq(Language.typescript.languageServerID(path: "a.tsx"), "typescriptreact")

  let id = UUID()
  let tabs = EditorTabs(tabs: [.init(path: "/a", line: 3, thread: id), .init(path: "/b")], selected: "/b", visible: true, width: 0.5)
  t.eq(EditorTabs.decode(EditorTabs.encode([id: tabs])!), [id: tabs])
  let odd = "{\"\(id)\":{\"tabs\":[{\"line\":1},{\"path\":\"/a\"},7],\"visible\":\"yes\",\"width\":7,\"new\":1},\"nope\":{}}"
  t.eq(EditorTabs.decode(Data(odd.utf8)), [id: EditorTabs(tabs: [.init(path: "/a")])])
  t.eq(EditorTabs.decode(Data("junk".utf8)), [:])
  // The closed chat, whole, in part, and as another build might write it.
  var closed = tabs
  closed.closed = .init(chat: id, checkout: "/tree")
  t.eq(EditorTabs.decode(EditorTabs.encode([id: closed])!), [id: closed])
  func reading(_ json: String) -> EditorTabs.Closed? {
    EditorTabs.decode(Data(#"{"\#(id)":{"tabs":[],"closed":\#(json)}}"#.utf8))[id]?.closed
  }
  t.eq(reading(#"{"chat":7,"checkout":"/tree"}"#), .init(checkout: "/tree"))
  t.eq(reading("{}"), .init())
  t.eq(reading("true"), nil)
}

/// A small server in Python: it reports a problem on each line holding "bad", and echoes
/// what it was told, so the tests see exactly what a server would.
private let fakeServer = #"""
import json, sys
docs = {}
def send(m):
    b = json.dumps({"jsonrpc": "2.0", **m}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); sys.stdout.buffer.flush()
def read():
    n = 0
    while True:
        l = sys.stdin.buffer.readline()
        if not l: sys.exit(0)
        if l == b"\r\n": break
        if l.lower().startswith(b"content-length"): n = int(l.split(b":")[1])
    return json.loads(sys.stdin.buffer.read(n))
def publish(uri):
    text, version = docs[uri]
    send({"method": "textDocument/publishDiagnostics", "params": {"uri": uri, "version": version, "diagnostics": [
        {"range": {"start": {"line": i, "character": l.index("bad")}, "end": {"line": i, "character": l.index("bad") + 3}},
         "severity": 1, "message": "bad on %d" % i} for i, l in enumerate(text.split("\n")) if "bad" in l]}})
while True:
    m = read(); method = m.get("method"); p = m.get("params", {})
    if method == "initialize":
        send({"id": 900, "method": "workspace/configuration", "params": {"items": [{}, {}]}})
        assert read() == {"jsonrpc": "2.0", "id": 900, "result": [None, None]}
        send({"id": m["id"], "result": {"capabilities": {"definitionProvider": True, "hoverProvider": True,
            "documentFormattingProvider": True, "completionProvider": {"triggerCharacters": ["."]}}}})
    elif method == "textDocument/didOpen":
        d = p["textDocument"]; docs[d["uri"]] = (d["text"], d["version"]); publish(d["uri"])
    elif method == "textDocument/didChange":
        d = p["textDocument"]; docs[d["uri"]] = (p["contentChanges"][0]["text"], d["version"]); publish(d["uri"])
    elif method == "textDocument/hover":
        send({"id": m["id"], "result": {"contents": {"kind": "markdown", "value": docs[p["textDocument"]["uri"]][0]}}})
    elif method == "textDocument/definition":
        r = {"start": {"line": 2, "character": 0}, "end": {"line": 2, "character": 1}}
        send({"id": m["id"], "result": [{"targetUri": p["textDocument"]["uri"], "targetRange": r, "targetSelectionRange": r}]})
    elif method == "textDocument/completion":
        send({"id": m["id"], "result": {"isIncomplete": False, "items": [{"label": "count"}, {"label": "x", "insertTextFormat": 2}]}})
    elif method == "textDocument/formatting":
        send({"id": m["id"], "result": []})
    elif method == "textDocument/didSave": sys.stderr.write("boom\n"); sys.stderr.flush(); sys.exit(3)
    elif "id" in m and method: send({"id": m["id"], "result": None})
"""#

func editorLSPClientTests(_ t: T) throws {
  guard let python = Shell.which("python3") else { return print("  (skipped: no python3)") }
  try withDirectory("lsp client") { dir in
    let script = dir.appendingPathComponent("server.py")
    try fakeServer.write(to: script, atomically: true, encoding: .utf8)
    func wait(_ what: String, _ done: () -> Bool) {
      let limit = Date().addingTimeInterval(10)
      while !done(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
      t.expect(done(), what)
    }
    MainActor.assumeIsolated {
      let client = LanguageServerClient(command: [python, script.path], root: dir, cwd: "/")
      let file = dir.appendingPathComponent("a file.swift")  // a name that is escaped in a URI
      var problems: [String: [LSPDiagnostic]] = [:]
      client.onDiagnostics = { problems[$0] = $1 }
      client.start()
      client.open(file, language: "swift", text: "one\nbad\n")  // before it is ready
      let key = LanguageServerClient.key(file)
      wait("problems arrive") { problems[key]?.first?.message == "bad on 1" }
      t.eq(client.state, .ready)
      t.eq(client.completionTriggers, ["."])

      // A question carries the newest text, without waiting out the typing pause.
      var hover: String?, place: LSPLocation?, found: [String]?, edits: [LSPTextEdit]?
      client.change(file, text: "fixed")
      Task {
        hover = await client.hover(file, at: LSPPosition(line: 0, character: 0))
        place = await client.definition(file, at: LSPPosition(line: 0, character: 0))
        found = await client.completions(file, at: LSPPosition(line: 0, character: 0))?.items.map(\.label)
        edits = await client.format(file, tabSize: 2, spaces: true)
      }
      wait("answers") { edits != nil }
      t.eq(hover, "fixed")
      t.eq(place, LSPLocation(file: URL(fileURLWithPath: key), position: LSPPosition(line: 2, character: 0)))
      t.eq(found, ["count"])  // the snippet is left out
      t.eq(edits, [])
      wait("problems clear") { problems[key] == [] }

      // It dies: said once, and questions answer nil rather than hang.
      client.saved(file)
      wait("failure is reported") { client.state == .failed("boom") }

      // Closed and opened again: versions go on, so a late report can't pass for a new one.
      let again = LanguageServerClient(command: [python, script.path], root: dir, cwd: "/")
      var reports = 0
      again.onDiagnostics = { _, _ in reports += 1 }
      again.start()
      again.open(file, language: "swift", text: "bad")
      wait("first report") { reports == 1 }
      again.close(file)
      again.open(file, language: "swift", text: "bad bad")
      wait("second report") { reports == 2 }
      let gone = again.stop()
      var over = false
      Task {
        await gone.value
        over = true
      }
      wait("it ends when asked") { over }
      var answered = false
      Task {
        let late = await client.hover(file, at: LSPPosition(line: 0, character: 0))
        answered = late == nil
      }
      wait("no answer from a dead server") { answered }

      let missing = LanguageServerClient(command: ["/nonexistent/server"], root: dir, cwd: "/")
      missing.start()
      if case .failed = missing.state {} else { t.fail("a missing program fails: \(missing.state)") }
      let stopped = LanguageServerClient(command: [python, script.path], root: dir, cwd: "/")
      stopped.start()
      stopped.stop(now: true)
      wait("stopped") { stopped.state == .stopped }
    }
  }
}
