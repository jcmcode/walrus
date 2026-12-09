import Foundation
import WalrusCore

private func scratchDir(_ label: String) -> String {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-\(label)-\(UUID().uuidString)")
  try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url.resolvingSymlinksInPath().path
}

private func write(_ text: String, _ path: String) {
  let dir = (path as NSString).deletingLastPathComponent
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

/// The copy only ever moves files from inside the main checkout to inside the new worktree,
/// and never replaces what the checkout already has.
func worktreeSetupCopyTests(_ t: T) throws {
  let fm = FileManager.default
  let outside = scratchDir("setup-outside")
  let src = scratchDir("setup-src")
  let dst = scratchDir("setup-dst")
  defer { for d in [outside, src, dst] { try? fm.removeItem(atPath: d) } }

  write("SECRET=1\n", src + "/.env")
  write("LOCAL=1\n", src + "/.env.local")
  write("main\n", src + "/config/app.local.json")
  write("other\n", src + "/config/other.txt")
  write("a\n", src + "/vendor/pkg/a.txt")
  write("b\n", src + "/vendor/pkg/deep/b.txt")
  write("[core]\n", src + "/.git/config")
  write("stolen\n", outside + "/secret.txt")
  write("tracked\n", dst + "/config/other.txt")

  // Plain files, a glob, a missing file, a folder.
  let setup = WorktreeSetup(copy: [".env*", "config/app.local.json", "nope.txt", "  ", "vendor", "config/other.txt"])
  let report = setup.apply(from: src, to: dst)
  t.eq(read(dst + "/.env"), "SECRET=1\n")
  t.eq(read(dst + "/.env.local"), "LOCAL=1\n")
  t.eq(read(dst + "/config/app.local.json"), "main\n")
  t.eq(read(dst + "/vendor/pkg/deep/b.txt"), "b\n")
  t.eq(read(dst + "/config/other.txt"), "tracked\n")  // never overwritten
  t.eq(report.kept, ["config/other.txt"])
  t.eq(Set(report.copied), [".env", ".env.local", "config/app.local.json", "vendor/pkg/a.txt", "vendor/pkg/deep/b.txt"])
  t.expect(report.problems.isEmpty, "a missing source is skipped quietly: \(report.problems)")
  t.expect(report.summary().contains("Copied"), "the summary says what arrived")

  // Running it again changes nothing and overwrites nothing.
  write("edited\n", dst + "/.env")
  let again = setup.apply(from: src, to: dst)
  t.eq(read(dst + "/.env"), "edited\n")
  t.expect(again.copied.isEmpty, "second run copies nothing: \(again.copied)")

  // Entries that could leave the project are refused before the disk is touched.
  let other = scratchDir("setup-dst2")
  defer { try? fm.removeItem(atPath: other) }
  let escapes = WorktreeSetup(copy: [
    "../" + (outside as NSString).lastPathComponent + "/secret.txt", outside + "/secret.txt", "~/.ssh/id_rsa",
    "config/../../x", ".git/config", ".g*/config", ".", "/",
  ])
  let refused = escapes.apply(from: src, to: other)
  t.expect(refused.copied.isEmpty, "nothing copied: \(refused.copied)")
  t.eq((try? fm.contentsOfDirectory(atPath: other)) ?? ["?"], [])
  // `.g*/config` matches nothing copyable and says nothing; the seven literal ones are named.
  t.eq(refused.problems.count, 7)
  t.expect(WorktreeSetup.refusal(for: "a/../b") != nil && WorktreeSetup.refusal(for: "a/b.txt") == nil, "refusal rules")
  t.expect(WorktreeSetup.refusal(for: "sub/.GIT/hooks") != nil, ".git is refused at any depth and case")

  // Symlinks in the source: one inside the project is followed, one leading out is refused,
  // whether named directly or reached through a linked folder.
  try fm.createSymbolicLink(atPath: src + "/shared.env", withDestinationPath: ".env")
  try fm.createSymbolicLink(atPath: src + "/leak.txt", withDestinationPath: outside + "/secret.txt")
  try fm.createSymbolicLink(atPath: src + "/leakdir", withDestinationPath: outside)
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/abs", withDestinationPath: src + "/.env")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/rel", withDestinationPath: "a.txt")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/out", withDestinationPath: "../../../" + (outside as NSString).lastPathComponent + "/secret.txt")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/gone", withDestinationPath: "missing.txt")
  let links = WorktreeSetup(copy: ["shared.env", "leak.txt", "leakdir/secret.txt", "leakdir", "vendor"])
    .apply(from: src, to: other)
  t.eq(read(other + "/shared.env"), "SECRET=1\n")
  t.expect(!fm.fileExists(atPath: other + "/leak.txt") && !fm.fileExists(atPath: other + "/leakdir"), "links out of the project aren't copied")
  t.eq(try? fm.destinationOfSymbolicLink(atPath: other + "/vendor/pkg/rel"), "a.txt")
  t.eq(read(other + "/vendor/pkg/rel"), "a\n")
  for name in ["abs", "out", "gone"] {
    var st = stat()
    t.expect(lstat(other + "/vendor/pkg/" + name, &st) != 0, "link '\(name)' isn't recreated")
  }
  // leak.txt, leakdir/secret.txt, leakdir, vendor/pkg/abs, vendor/pkg/out (the dangling one is quiet).
  t.eq(links.problems.count, 5)
  t.eq(read(outside + "/secret.txt"), "stolen\n")

  // Symlinks in the destination: a tracked link to elsewhere must not be written through.
  let third = scratchDir("setup-dst3")
  defer { try? fm.removeItem(atPath: third) }
  try fm.createSymbolicLink(atPath: third + "/config", withDestinationPath: outside)
  try fm.createSymbolicLink(atPath: third + "/.env", withDestinationPath: outside + "/not-yet")
  let through = WorktreeSetup(copy: ["config/app.local.json", ".env"]).apply(from: src, to: third)
  t.expect(through.copied.isEmpty, "nothing written through a link: \(through.copied)")
  t.expect(!fm.fileExists(atPath: outside + "/app.local.json") && !fm.fileExists(atPath: outside + "/not-yet"), "outside untouched")
  t.eq(through.kept, [".env"])  // a dangling link is still something already there
  t.eq(through.problems.count, 1)

  // Missing trees report instead of trapping.
  t.eq(setup.apply(from: src + "/nope", to: dst).problems.count, 1)
  t.expect(WorktreeSetup().apply(from: src, to: dst) == WorktreeSetup.Report(), "an empty setup does nothing")
}

/// The setting lives in the user's state and must survive whatever is in it.
func worktreeSetupDecodeTests(_ t: T) throws {
  func project(_ setup: String) throws -> Project {
    let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"demo","path":"/tmp/demo"\#(setup)}"#
    return try JSONDecoder().decode(Project.self, from: Data(json.utf8))
  }
  t.expect(try project("").worktreeSetup == nil, "older indexes omit it")
  t.eq(try project(#","worktreeSetup":{"copy":[".env"],"command":"npm install"}"#).worktreeSetup,
    WorktreeSetup(copy: [".env"], command: "npm install"))
  t.eq(try project(#","worktreeSetup":{"copy":".env","command":7}"#).worktreeSetup, WorktreeSetup())
  t.eq(try project(#","worktreeSetup":{}"#).worktreeSetup, WorktreeSetup())
  // A garbled value costs the setting, not the project.
  t.eq(try project(#","worktreeSetup":"npm install""#).name, "demo")
  t.expect(try project(#","worktreeSetup":[1,2]"#).worktreeSetup == nil, "garbled reads as unset")

  var p = Project(name: "demo", path: "/tmp/demo")
  p.worktreeSetup = WorktreeSetup(copy: [".env"], command: "make deps")
  let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
  t.eq(back.worktreeSetup, p.worktreeSetup)

  let messy = WorktreeSetup(copy: ["  .env ", "", "\t"], command: "  \n")
  t.eq(messy.normalized, WorktreeSetup(copy: [".env"], command: nil))
  t.expect(WorktreeSetup(copy: [" "], command: " ").isEmpty && !messy.isEmpty, "blank entries don't count")
}

/// Git notes each worktree it creates, and a thread claims it exactly once: that is how
/// setup runs for new checkouts and never for reused ones.
func worktreeSetupFreshTests(_ t: T) throws {
  let repo = makeRepo()
  let root = scratchDir("setup-root")
  defer {
    try? FileManager.default.removeItem(atPath: repo)
    try? FileManager.default.removeItem(atPath: root)
  }
  try "x\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
  try git(repo, ["add", "-A"])
  try git(repo, ["commit", "-q", "-m", "init"])

  let made = try Git.addWorktree(repo: repo, branch: "feature/one", root: root).get()
  t.expect(FreshWorktrees.claim(made), "a worktree Walrus just made is fresh")
  t.expect(!FreshWorktrees.claim(made), "only once")
  t.expect(!FreshWorktrees.claim(repo), "the main checkout never is")

  let first = try Git.addOrReuseWorktree(from: repo, newBranch: "task-two", root: root).get()
  t.expect(!first.reused && FreshWorktrees.claim(first.worktree.path), "a Ramble checkout is fresh when created")
  let second = try Git.addOrReuseWorktree(from: repo, newBranch: "task-two", root: root).get()
  t.expect(second.reused && !FreshWorktrees.claim(second.worktree.path), "and not when reused")

  // An abandoned launch must still be able to discard its checkout: nothing is copied
  // before a thread claims it.
  let third = try Git.addOrReuseWorktree(from: repo, newBranch: "task-three", root: root).get()
  if case .failure(let e) = Git.discardUnusedWorktree(third.worktree) { t.fail("unclaimed checkout stays pristine: \(e.message)") }
}

/// The command runs in the thread's tmux session where the user can watch it, and leaves a
/// shell behind; its exit status comes back for the failure notice.
func worktreeSetupCommandTests(_ t: T) throws {
  t.eq(WorktreeSetup(copy: [".env"]).startCommand(session: "unused", cwd: "/tmp"), .none)
  guard Tmux.available else { return }
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
  let tmux = Shell.which("tmux") ?? "tmux"
  let src = scratchDir("setup-cmd-src")
  let dst = scratchDir("setup-cmd-dst")
  defer {
    let socketPath = Shell.run([tmux, "-L", socket, "display", "-p", "#{socket_path}"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
    Shell.run([tmux, "-L", socket, "kill-server"])
    if !socketPath.isEmpty { try? FileManager.default.removeItem(atPath: socketPath) }
    try? FileManager.default.removeItem(atPath: src)
    try? FileManager.default.removeItem(atPath: dst)
  }
  write("SECRET=1\n", src + "/.env")

  let session = Tmux.threadSessionName(UUID())
  let setup = WorktreeSetup(copy: [".env"], command: #"pwd > where.txt; echo "it's-setup-output"; exit 3"#)
  let run = setup.run(from: src, to: dst, session: session, socket: socket)
  t.eq(run.report.copied, [".env"])
  guard case .started(let statusFile) = run.command else {
    t.fail("command started in a new session: \(run.command)")
    return
  }
  t.eq(WorktreeSetup.waitForExit(statusFile: statusFile, session: session, timeout: 30, socket: socket), 3)
  t.expect(!FileManager.default.fileExists(atPath: statusFile), "status file cleaned up")
  // The shell reports the real path (/private/var/… for /var/…).
  t.expect(read(dst + "/where.txt")?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(dst) == true, "runs in the worktree")
  let shown = ComposerSnippet.cleanTerminal(Tmux.capture(session, socket: socket) ?? "")
  t.expect(shown.contains("Copied .env.") && shown.contains("it's-setup-output") && shown.contains("exit status 3"),
    "the terminal shows the copy, the output and the status: \(shown)")
  t.expect(Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + session]).ok, "a shell stays behind")

  // The terminal already exists (the user opened it first): the command is typed into it.
  let typed = WorktreeSetup(command: "touch typed-marker").startCommand(session: session, cwd: dst, socket: socket)
  t.eq(typed, .typed)
  let deadline = Date().addingTimeInterval(20)
  while !FileManager.default.fileExists(atPath: dst + "/typed-marker"), Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
  t.expect(FileManager.default.fileExists(atPath: dst + "/typed-marker"), "typed command ran in the existing shell")

  // A session that goes away ends the wait.
  let gone = WorktreeSetup(command: "sleep 60").startCommand(session: "t-gone", cwd: dst, socket: socket)
  guard case .started(let goneFile) = gone else { return t.fail("second session started: \(gone)") }
  Shell.run([tmux, "-L", socket, "kill-session", "-t", "=t-gone"])
  t.expect(WorktreeSetup.waitForExit(statusFile: goneFile, session: "t-gone", timeout: 10, socket: socket) == nil, "nil when the terminal closed")

  t.expect(Tmux.capture("no-such-session", socket: socket) == nil, "capturing a missing session is nil")
}

/// What the user sends to the composer from a terminal or the browser console.
func composerSnippetTests(_ t: T) throws {
  let esc = "\u{1B}"
  let raw = "\n\(esc)[1;32m$ swift build\(esc)[0m   \n\(esc)]0;title\u{07}error: \(esc)[31mboom\(esc)[m\u{07}\r\n  at line 3\t\n\n\n   \n"
  t.eq(ComposerSnippet.cleanTerminal(raw), "$ swift build\nerror: boom\n  at line 3")
  t.eq(ComposerSnippet.stripANSI("\(esc)]8;;https://example.com\(esc)\\link\(esc)]8;;\(esc)\\ \(esc)(Bx\u{08}"), "link x")

  let many = (1...500).map { "line \($0)" }.joined(separator: "\n") + "\n\n"
  let tail = ComposerSnippet.cleanTerminal(many, maxLines: 200)
  t.eq(tail.split(separator: "\n").count, 200)
  t.expect(tail.hasPrefix("line 301\n") && tail.hasSuffix("line 500"), "keeps the newest lines")

  let capped = ComposerSnippet.cleanTerminal(many, maxLines: 500, maxBytes: 100)
  t.expect(capped.utf8.count <= 100 + 40 && capped.hasPrefix("… (earlier output trimmed)\n") && capped.hasSuffix("line 500"), "byte cap trims from the top: \(capped)")
  let one = ComposerSnippet.cleanTerminal(String(repeating: "x", count: 5_000), maxBytes: 400)
  t.expect(one.utf8.count < 400 && one.hasSuffix("xxx"), "a single huge line is cut too")

  t.expect(ComposerSnippet.terminal(" \n\n") == nil, "nothing to send from an empty terminal")
  t.eq(ComposerSnippet.terminal("a\nb\n", name: "Terminal 2"), "Terminal 2 output (last 2 lines):\n```\na\nb\n```\n\n")
  // Output containing a fence can't close the block.
  t.eq(ComposerSnippet.fenced("x\n````\ny", title: "T:"), "T:\n`````\nx\n````\ny\n`````\n\n")

  t.expect(ComposerSnippet.consoleErrors([], url: "http://localhost:3000/") == nil, "no errors, no snippet")
  t.expect(ComposerSnippet.consoleErrors(["  "], url: nil) == nil, "blank errors don't count")
  t.eq(ComposerSnippet.consoleErrors(["TypeError: x is undefined\n  at app.js:3"], url: "http://localhost:3000/a"),
    "1 browser console error on http://localhost:3000/a:\n```\nTypeError: x is undefined\n  at app.js:3\n```\n\n")
  let flood = (1...30).map { "error \($0)" } + [String(repeating: "y", count: 5_000)]
  let text = ComposerSnippet.consoleErrors(flood, url: nil) ?? ""
  t.expect(text.hasPrefix("31 browser console errors:\n```\n… (11 earlier errors not shown)\nerror 12\n"), "keeps the newest: \(text.prefix(120))")
  t.expect(text.utf8.count < 2_000 && text.contains("… (cut)"), "long errors are cut")
}
