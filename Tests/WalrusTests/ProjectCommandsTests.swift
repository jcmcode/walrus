import Foundation
@testable import WalrusCore

private func folder(_ files: [String: String], _ check: (String) throws -> Void) rethrows {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-commands-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: dir) }
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  for (name, text) in files {
    let url = dir.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? text.write(to: url, atomically: true, encoding: .utf8)
  }
  try check(dir.path)
}

private func lines(_ files: [String: String]) -> [String] {
  var found: [String] = []
  folder(files) { found = ProjectCommands.find(in: $0).map(\.line) }
  return found
}

func projectCommandsTests(_ t: T) throws {
  t.eq(lines([:]), [])
  t.eq(ProjectCommands.find(in: "/nonexistent/walrus"), [])

  // Package scripts, everyday ones first, through the manager the lockfile names.
  let package = #"{"scripts":{"zeta":"z","test:unit":"t","lint":"l","build":"b","prebuild":"p","preview":"v","dev":"d","test":"t","bad":3}}"#
  t.eq(lines(["package.json": package]), [
    "npm run dev", "npm run build", "npm run test", "npm run test:unit", "npm run lint", "npm run preview", "npm run zeta",
  ])
  t.eq(lines(["package.json": package, "pnpm-lock.yaml": ""]).first, "pnpm run dev")
  t.eq(lines(["package.json": package, "yarn.lock": ""]).first, "yarn run dev")
  t.eq(lines(["package.json": package, "bun.lock": ""]).first, "bun run dev")
  t.eq(lines(["package.json": #"{"packageManager":"pnpm@9.1.0","scripts":{"dev":"d"}}"#]), ["pnpm run dev"])
  t.eq(lines(["package.json": #"{"packageManager":"rm -rf@1","scripts":{"dev":"d"}}"#]), ["npm run dev"])
  for broken in ["", "{", "[]", #"{"scripts":[]}"#, #"{"scripts":{"a":1}}"#] { t.eq(lines(["package.json": broken]), []) }

  // Names are the repository's: one quoted word each, or not offered at all.
  let hostile = #"""
    {"scripts":{"a; rm -rf ~":"x","$(touch pwned)":"x","it's":"x","-g":"x","two words":"x",
    "line\nbreak":"x","esc\u001b[2K":"x","rtl\u202Etset":"x","zero\u200Bwidth":"x","tab\tbed":"x","=ls":"x","`id`":"x"}}
    """#
  t.eq(Set(lines(["package.json": hostile])), [
    "npm run 'a; rm -rf ~'", "npm run '$(touch pwned)'", "npm run 'it'\\''s'", "npm run 'two words'", "npm run '`id`'",
  ])
  t.eq(lines(["package.json": "{\"scripts\":{\"\(String(repeating: "x", count: 81))\":\"x\"}}"]), [])
  let many = (0..<500).map { "\"s\($0)\":\"x\"" }.joined(separator: ",")
  t.eq(lines(["package.json": "{\"scripts\":{\(many)}}"]).count, ProjectCommands.maximumCommands)
  t.eq(lines(["package.json": package + String(repeating: " ", count: ProjectCommands.maximumBytes)]), [])

  // The other kinds of project.
  t.eq(lines(["Package.swift": ".executableTarget(name: \"a\"), .testTarget(name: \"b\")"]), ["swift run", "swift build", "swift test"])
  t.eq(lines(["Package.swift": ".target(name: \"a\")"]), ["swift build"])
  t.eq(lines(["Cargo.toml": "[package]\n[[bin]]\n"]), ["cargo run", "cargo build", "cargo test"])
  t.eq(lines(["Cargo.toml": "[package]\n"]), ["cargo build", "cargo test"])
  t.eq(lines(["go.mod": "module x\n", "main.go": ""]), ["go run .", "go build ./...", "go test ./..."])
  t.eq(lines(["pyproject.toml": "[project]\nname = \"x\"\n"]), [])
  t.eq(lines(["pyproject.toml": "[project]\ndependencies = [\"pytest-cov\"]\n"]), [])
  t.eq(lines(["pyproject.toml": "[tool.pytest.ini_options]\n"]), ["pytest"])
  t.eq(lines(["pyproject.toml": "[dependency-groups]\ndev = [\"pytest>=8\"]\n", "uv.lock": ""]), ["uv run pytest", "uv sync"])
  t.eq(lines(["pyproject.toml": "[tool.poetry]\n[tool.poetry.dependencies]\npytest = \"^8\"\n"]), ["poetry run pytest", "poetry install"])
  t.eq(lines(["compose.yaml": ""]), ["docker compose up", "docker compose ps"])
  t.eq(lines(["gradlew": "", "mvnw": ""]), ["./gradlew build", "./mvnw package", "./gradlew test", "./mvnw test"])
  t.eq(lines(["deno.jsonc": "{ // tasks\n \"tasks\": { \"dev\": \"deno run a.ts // x\", /* \"no\": \"x\", */ \"url\": \"http://a\", } }"]),
    ["deno task dev", "deno task url"])
  t.eq(ProjectCommands.withoutComments(#"{"a":"x // \" /* y"} // z"#), #"{"a":"x // \" /* y"} "#)

  t.eq(lines(["Makefile": """
    CC := gcc
    FLAGS = -O2
    .PHONY: build test
    build: main.o
    \t$(CC) x: y
    main.o: main.c
    %.o: %.c
    $(OUT): x
    test lint: build
    a::=b
    """]), ["make build", "make test", "make lint"])
  t.eq(lines(["justfile": """
    set shell := ["zsh", "-c"]
    version := "1"
    alias b := build
    # comment: here
    @build:
      echo hi
    test *args: build
      x
    deploy target:
      x
    serve port="80":
      x
    _hidden:
      x
    [private]
    secret:
      x
    """]), ["just serve", "just build", "just test"])

  // A pipe where a file should be must not be opened: reading it would never return.
  folder([:]) { dir in
    mkfifo(dir + "/package.json", 0o600)
    t.eq(ProjectCommands.find(in: dir), [])
  }
  t.expect(ProjectCommands.git.allSatisfy { $0.line.hasPrefix("git ") && ProjectCommands.singleLine($0.line) == $0.line })
}

func terminalCommandsTests(_ t: T) throws {
  t.eq(ProjectCommands.singleLine("  npm test \n"), "npm test")
  for bad in ["", "  ", "a\nb", "a\rb", "a\u{1B}[31m", "a\u{202E}b", "a\u{2028}b", String(repeating: "x", count: 5_000)] {
    t.eq(ProjectCommands.singleLine(bad), nil)
  }
  t.eq(ProjectCommands.singleLine("echo 👩‍💻"), "echo 👩‍💻")

  var kept = TerminalCommands()
  kept.save([.init(name: " Dev ", line: " npm run dev "), .init(name: "", line: "x"), .init(line: "a\nb")])
  t.eq(kept.saved.map(\.line), ["npm run dev", "x"])
  t.eq(kept.saved.map(\.name), ["Dev", nil])
  for n in 0..<10 { kept.note("c\(n)") }
  kept.note("c7")
  t.eq(kept.recent, ["c7", "c9", "c8", "c6", "c5", "c4"])

  var project = Project(name: "p", path: "/tmp/p")
  project.terminalCommands = kept
  let data = try JSONEncoder().encode(project)
  t.eq(try JSONDecoder().decode(Project.self, from: data), project)

  // Unreadable pieces go alone, and an unsafe line isn't let back in.
  func load(_ json: String) throws -> TerminalCommands? {
    try JSONDecoder().decode(
      Project.self, from: Data("{\"id\":\"\(UUID())\",\"name\":\"p\",\"path\":\"/tmp\",\"terminalCommands\":\(json)}".utf8)
    ).terminalCommands
  }
  let mixed = try load("{\"saved\":[{\"id\":\"\(UUID())\",\"line\":\"ls\"},{\"line\":3},{\"id\":\"\(UUID())\",\"line\":\"a\\nb\"}],\"recent\":[\"x\",2,\"a\\u001bb\"]}")
  t.eq(mixed?.saved.map(\.line), ["ls"])
  t.eq(mixed?.recent, ["x"])
  t.eq(try load("7"), nil)
  t.eq(try load("{}")?.isEmpty, true)
}

func terminalPanelGeometryTests(_ t: T) throws {
  typealias G = TerminalPanelGeometry
  t.eq(G.height(0, viewport: 800), G.defaultHeight)
  t.eq(G.height(.nan, viewport: 800), G.defaultHeight)
  t.eq(G.height(300.4, viewport: 800), 300)
  t.eq(G.height(700, viewport: 800), 800 - G.minimumContent)
  t.eq(G.height(10, viewport: 800), G.minimumHeight)
  t.eq(G.height(300, viewport: 200), G.minimumHeight)
  // The smallest window (640 high, 574 between the bars) keeps its content with the default panel.
  t.expect(574 - G.height(0, viewport: 574) >= G.minimumContent)
}

/// Typing a command into a real shell, on a private tmux server.
func tmuxPromptTests(_ t: T) throws {
  t.eq(Tmux.folderSessionName("/a"), Tmux.folderSessionName("/a"))
  t.expect(Tmux.folderSessionName("/a") != Tmux.folderSessionName("/b"))
  t.eq(Tmux.sessionName(Tmux.folderSessionName("/a.b:c")), Tmux.folderSessionName("/a.b:c"))

  guard Tmux.available else { return }
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
  let base = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-prompt-\(UUID().uuidString)").path
  let inside = base + "/a dír/sub", outside = base + "-other"
  for path in [inside, outside] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
  let name = Tmux.folderSessionName(inside)
  func tmux(_ args: String...) { Shell.run(["tmux", "-L", socket] + args) }
  Shell.run(["tmux", "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", name, "/usr/bin/env LC_ALL=en_US.UTF-8 /bin/sh"], cwd: inside)
  Shell.run(["tmux", "-L", socket, "new-session", "-d", "-s", Tmux.folderSessionName(outside), "/bin/sh"], cwd: outside)
  Shell.run(["tmux", "-L", socket, "new-session", "-d", "-s", "t-other", "/bin/sh"], cwd: inside)
  let socketPath = Shell.run(["tmux", "-L", socket, "display", "-p", "#{socket_path}"]).stdout
    .trimmingCharacters(in: .whitespacesAndNewlines)
  defer {
    tmux("kill-server")
    for path in [base, outside] + (socketPath.isEmpty ? [] : [socketPath]) { try? FileManager.default.removeItem(atPath: path) }
  }
  func prompt() -> Tmux.Prompt { Tmux.prompt(name, in: inside, socket: socket) }
  func settles(_ done: (Tmux.Prompt) -> Bool) -> Bool {
    for _ in 0..<100 {
      if done(prompt()) { return true }
      usleep(50_000)
    }
    return false
  }
  func exists(_ file: String) -> Bool {
    for _ in 0..<60 where !FileManager.default.fileExists(atPath: inside + "/" + file) { usleep(50_000) }
    return FileManager.default.fileExists(atPath: inside + "/" + file)
  }
  t.eq(Tmux.prompt("nope", in: inside, socket: socket), .missing)
  var found: Tmux.InputLine?
  t.expect(settles { if case .editing(let line) = $0, !line.isBlank { found = line }; return found != nil }, "a shell at its prompt")
  guard let empty = found else { return }
  func type(_ line: String, execute: Bool = true) -> Bool {
    Tmux.type(line, into: name, in: inside, empty: empty, execute: execute, socket: socket)
  }
  t.eq(Tmux.prompt(name, in: outside, socket: socket), .busy)
  t.eq(Tmux.folderSessions(in: base, socket: socket), [name])
  t.eq(Tmux.folderSessions(in: outside, socket: socket), [Tmux.folderSessionName(outside)])

  // Exactly the text, whatever tmux or its key names would make of it, and only once.
  t.expect(type("printf '%s|' \"Enter\" '#{pane_id}' \"-l\" 'é' > out; echo done;", execute: false))
  usleep(300_000)
  t.expect(!FileManager.default.fileExists(atPath: inside + "/out"), "nothing runs without Return")
  t.expect(!type("touch joined"), "nothing is added to it")
  tmux("send-keys", "-t", "=\(name):", "Enter")
  t.expect(exists("out") && settles { $0 == .editing(empty) })
  t.eq(try? String(contentsOfFile: inside + "/out", encoding: .utf8), "Enter|#{pane_id}|-l|é|")
  t.expect(!type("a\nb"), "never two lines")

  // A script runs under a shell's name; that is not a prompt. Nor is an unfinished line.
  try "#!/bin/sh\nread x\n".write(toFile: inside + "/wait.sh", atomically: true, encoding: .utf8)
  t.expect(type("/bin/sh wait.sh"))
  t.expect(settles { $0 == .busy }, "a script waiting for input")
  tmux("send-keys", "-t", "=\(name):", "Enter")
  t.expect(settles { $0 == .editing(empty) }, "back at the prompt")
  t.expect(type("echo 'open"))
  t.expect(settles { if case .editing(let line) = $0 { line.text.hasPrefix(">") } else { false } }, "an open quote")
  t.expect(!type("touch joined"), "not into an open quote")
  tmux("send-keys", "-t", "=\(name):", "C-c")
  t.expect(settles { $0 == .editing(empty) }, "given up")

  // Scrolled back, the pane is in copy mode, which must not swallow the line.
  tmux("copy-mode", "-t", "=\(name):")
  t.expect(type("echo scrolled > back"))
  t.expect(exists("back"), "typed out of copy mode")
  t.expect(!FileManager.default.fileExists(atPath: inside + "/joined"))
}

/// The ways zsh holds a half-typed line after Return, or takes input that isn't a command: a
/// command run there would be joined to it.
func tmuxHalfTypedTests(_ t: T) throws {
  guard Tmux.available else { return }
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-zsh-\(UUID().uuidString)").path
  for folder in ["build", "bundle", "zdot"] {
    try FileManager.default.createDirectory(atPath: dir + "/" + folder, withIntermediateDirectories: true)
  }
  try """
    PS1='%1~ %# '
    setopt hist_verify auto_menu
    autoload -Uz compinit && compinit -u -d \(Shell.quote(dir))/zdot/dump
    zstyle ':completion:*' menu select
    zmodload zsh/complist
    """.write(toFile: dir + "/zdot/.zshrc", atomically: true, encoding: .utf8)
  let name = "z"
  func tmux(_ args: String...) { Shell.run(["tmux", "-L", socket] + args) }
  Shell.run(
    ["tmux", "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", name,
     "/usr/bin/env ZDOTDIR=\(Shell.quote(dir + "/zdot")) /bin/zsh -d -i"], cwd: dir)
  let socketPath = Shell.run(["tmux", "-L", socket, "display", "-p", "#{socket_path}"]).stdout
    .trimmingCharacters(in: .whitespacesAndNewlines)
  defer {
    tmux("kill-server")
    for path in [dir] + (socketPath.isEmpty ? [] : [socketPath]) { try? FileManager.default.removeItem(atPath: path) }
  }
  func prompt() -> Tmux.Prompt { Tmux.prompt(name, in: dir, socket: socket) }
  func settles(_ done: (Tmux.Prompt) -> Bool) -> Bool {
    for _ in 0..<120 {
      if done(prompt()) { return true }
      usleep(50_000)
    }
    return false
  }
  func keys(_ keys: String...) {
    for key in keys {
      tmux("send-keys", "-t", "=\(name):", key)
      usleep(250_000)
    }
  }
  var found: Tmux.InputLine?
  t.expect(settles { if case .editing(let line) = $0, line.text.hasSuffix("%") { found = line }; return found != nil }, "zsh is up")
  guard let empty = found else { return }
  func refused(_ what: String) {
    t.expect(!Tmux.type("touch joined", into: name, in: dir, empty: empty, execute: true, socket: socket), what)
  }
  /// The line holds `text`, so the case is really the one meant.
  func holds(_ text: String) -> Bool {
    settles { if case .editing(let line) = $0 { line.text.contains(text) } else { false } }
  }

  keys("echo rm -rf bu", "Tab", "Tab", "Enter")
  t.expect(holds("rm -rf bu"), "Return took the completion and left the line: \(prompt())")
  refused("behind a completion taken with Return")
  keys("C-u")
  t.expect(settles { $0 == .editing(empty) }, "cleared, it is the empty prompt again: \(prompt())")

  keys("echo one", "Enter", "!!", "Enter")
  t.expect(holds("% echo one"), "Return only expanded the history: \(prompt())")
  refused("behind an expanded history line")
  keys("C-u", "   ")
  refused("behind spaces")
  keys("C-u", "echo later", "C-a")
  refused("before text the cursor was moved back from")
  keys("C-u", "read line", "Enter")
  t.expect(settles { $0 == .busy }, "zsh's own read isn't a prompt")
  refused("into read")
  keys("x", "Enter", "read -k 1 key", "Enter")
  refused("into a read of one key")
  keys("x")
  t.expect(settles { $0 == .editing(empty) }, "back: \(prompt())")
  t.expect(Tmux.type("touch ran", into: name, in: dir, empty: empty, execute: true, socket: socket), "then it runs")
  for _ in 0..<60 where !FileManager.default.fileExists(atPath: dir + "/ran") { usleep(50_000) }
  t.expect(FileManager.default.fileExists(atPath: dir + "/ran") && !FileManager.default.fileExists(atPath: dir + "/joined"))
}
