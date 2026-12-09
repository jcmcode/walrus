import Foundation
import WalrusCore

private func withDirectory(_ body: (URL) throws -> Void) throws {
  let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    .appendingPathComponent("walrus-grep-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  try body(dir)
}

private func git(_ dir: URL, _ args: String...) throws {
  let r = Shell.run(["git", "--literal-pathspecs", "-C", dir.path,
    "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false"] + args)
  guard r.ok else { throw GitError(r.stderr) }
}

func fileContentSearchTests(_ t: T) throws {
  typealias Hit = FileContentSearch.Hit

  // MARK: argv
  let args = FileContentSearch.gitArguments(query: "-rf --no-index")
  t.eq(args.first, "git")
  t.expect(args.contains("-F") && !args.contains("-E"))
  t.expect(args.contains("-I") && args.contains("-n") && args.contains("-z") && args.contains("--untracked"))
  // The query is only ever the value of -e, and nothing follows it but the end of options.
  t.eq(Array(args.suffix(3)), ["-e", "-rf --no-index", "--"])
  t.eq(args.filter { $0 == "-rf --no-index" }.count, 1)
  t.expect(args.contains("--no-recurse-submodules"), "the user's submodule.recurse can't change the search")
  t.expect(args.contains("-i"), "lowercase query ignores case")
  t.expect(!FileContentSearch.gitArguments(query: "Hello").contains("-i"), "an uppercase letter makes it exact")
  let regex = FileContentSearch.gitArguments(query: "a.*b", regex: true)
  t.expect(regex.contains("-E") && !regex.contains("-F"))
  let grep = FileContentSearch.grepArguments(query: "-e")
  t.eq(Array(grep.suffix(3)), ["-e", "-e", "."])
  t.expect(grep.contains("--exclude-dir=node_modules") && grep.contains("--exclude-dir=.git"))
  t.eq(FileContentSearch.normalized("  two words \nsecond line"), "two words")
  t.eq(FileContentSearch.normalized(" \t "), nil)

  // MARK: parser
  t.eq(
    FileContentSearch.parse("a/b.swift\u{0}12\u{0}  let x = 1\nc d.txt\u{0}3\u{0}x: y\n"),
    [Hit(path: "a/b.swift", line: 12, text: "let x = 1"), Hit(path: "c d.txt", line: 3, text: "x: y")])
  // grep's shape: NUL after the path only, a colon after the line, "./" in front.
  t.eq(
    FileContentSearch.parse("./sub/f.txt\u{0}2:hello: there\n"),
    [Hit(path: "sub/f.txt", line: 2, text: "hello: there")])
  // A newline or colon in a file name belongs to the path.
  t.eq(
    FileContentSearch.parse("odd\nna:me.txt\u{0}7\u{0}\tmatch\there\r\n"),
    [Hit(path: "odd\nna:me.txt", line: 7, text: "match here")])
  // Last line without a newline, empty text, and junk lines that are skipped.
  t.eq(
    FileContentSearch.parse("a\u{0}1\u{0}\nwarning\u{0}no number\nb\u{0}2\u{0}end"),
    [Hit(path: "a", line: 1, text: ""), Hit(path: "b", line: 2, text: "end")])
  t.eq(FileContentSearch.parse(""), [])
  t.eq(FileContentSearch.parse("no separators at all\n"), [])

  // Streaming: an unfinished record is left for the next chunk.
  let stream = Array("a\u{0}1\u{0}one\nb\u{0}22\u{0}tw".utf8)
  let part = FileContentSearch.parse(stream, complete: false)
  t.eq(part.hits, [Hit(path: "a", line: 1, text: "one")])
  t.eq(part.consumed, Array("a\u{0}1\u{0}one\n".utf8).count)
  for cut in 0..<stream.count {
    let head = FileContentSearch.parse(Array(stream[..<cut]), complete: false)
    let tail = FileContentSearch.parse(Array(stream[head.consumed...]), complete: true)
    t.eq(head.hits + tail.hits, [Hit(path: "a", line: 1, text: "one"), Hit(path: "b", line: 22, text: "tw")])
  }
  t.eq(FileContentSearch.parse(stream, complete: true, limit: 1).hits.count, 1)

  // Long lines are cut for display.
  let long = FileContentSearch.parse("min.js\u{0}1\u{0}" + String(repeating: "é", count: 5000) + "\n")
  t.eq(long.first?.text.count, FileContentSearch.maxTextLength + 1)
  t.expect(long.first?.text.hasSuffix("…") == true)

  // MARK: a real checkout
  try withDirectory { dir in
    func write(_ name: String, _ contents: String) throws {
      let url = dir.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try contents.write(to: url, atomically: false, encoding: .utf8)
    }
    try write("src/main.swift", "import Foundation\nlet needle = 1\nprint(needle)\n")
    try write("notes with space.txt", "nothing\n  a Needle in a haystack\n")
    try write("-dash.txt", "needle --untracked -e\n")
    try write("ignored/secret.txt", "needle\n")
    try write("node_modules/pkg/index.js", "needle\n")
    try Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x00, 0x01]).write(to: dir.appendingPathComponent("blob.bin"))

    // Not a repository yet: the grep fallback, which has its own skip list.
    let plain = FileContentSearch.searchBlocking("needle", cwd: dir.path)
    t.eq(plain.error, nil)
    t.eq(
      Set(plain.hits.map { "\($0.path):\($0.line)" }),
      ["src/main.swift:2", "src/main.swift:3", "notes with space.txt:2", "-dash.txt:1", "ignored/secret.txt:1"])

    t.expect(!FileContentSearch.isRepository(dir.path), "known not to be a repository")
    try git(dir, "init", "-q")
    t.expect(FileContentSearch.isRepository(dir.path) && FileContentSearch.isRepository(dir.appendingPathComponent("src").path))
    try write(".gitignore", "ignored/\nnode_modules/\n")
    try git(dir, "add", "--", "src/main.swift", ".gitignore")
    try git(dir, "commit", "-qm", "baseline")

    let found = FileContentSearch.searchBlocking("needle", cwd: dir.path)
    t.eq(found.error, nil)
    t.expect(!found.truncated && !found.timedOut)
    // Tracked and untracked files, not ignored ones, not binaries.
    t.eq(
      Set(found.hits.map { "\($0.path):\($0.line)" }),
      ["src/main.swift:2", "src/main.swift:3", "notes with space.txt:2", "-dash.txt:1"])
    t.eq(found.hits.first { $0.path == "notes with space.txt" }?.text, "a Needle in a haystack")

    // Smart case, and a fixed string that looks like a pattern or an option.
    t.eq(FileContentSearch.searchBlocking("Needle", cwd: dir.path).hits.map(\.path), ["notes with space.txt"])
    t.eq(FileContentSearch.searchBlocking("--untracked -e", cwd: dir.path).hits.map(\.path), ["-dash.txt"])
    t.eq(FileContentSearch.searchBlocking("print(needle)", cwd: dir.path).hits.map(\.line), [3])
    t.eq(FileContentSearch.searchBlocking("n.*e", cwd: dir.path).hits, [])
    t.eq(FileContentSearch.searchBlocking("le[t] ne+dle", cwd: dir.path, regex: true).hits.map(\.line), [2])
    let bad = FileContentSearch.searchBlocking("(unclosed", cwd: dir.path, regex: true)
    t.expect(bad.hits.isEmpty && bad.error != nil)
    t.eq(FileContentSearch.searchBlocking("no such text anywhere", cwd: dir.path), FileContentSearch.Results())
    t.eq(FileContentSearch.searchBlocking("   ", cwd: dir.path), FileContentSearch.Results())

    // Searching from a subdirectory stays inside it, with paths relative to it.
    t.eq(
      FileContentSearch.searchBlocking("needle", cwd: dir.appendingPathComponent("src").path).hits.map(\.path),
      ["main.swift", "main.swift"])

    // The cap, and the note that more exist.
    try write("many.txt", (1...40).map { "needle \($0)" }.joined(separator: "\n") + "\n")
    let capped = FileContentSearch.searchBlocking("needle", cwd: dir.path, limit: 10)
    t.eq(capped.hits.count, 10)
    t.expect(capped.truncated)
    let exact = FileContentSearch.searchBlocking("needle 4", cwd: dir.path, limit: 2)
    t.eq(exact.hits.map(\.line), [4, 40])
    t.expect(!exact.truncated, "exactly the cap is not truncated")

    // A config that would make git refuse the search: still git, still honouring .gitignore.
    try git(dir, "config", "submodule.recurse", "true")
    let recursing = FileContentSearch.searchBlocking("needle", cwd: dir.path)
    t.eq(recursing.error, nil)
    t.expect(!recursing.hits.contains { $0.path.hasPrefix("ignored/") } && recursing.hits.contains { $0.path == "src/main.swift" },
      "submodule.recurse changes nothing: \(recursing.hits.map(\.path))")
    // A repository git can't search (a broken config: exit 128) is an error, never a plain
    // grep that would show ignored files.
    let config = dir.appendingPathComponent(".git/config")
    let good = try String(contentsOf: config, encoding: .utf8)
    try (good + "\n[broken\n").write(to: config, atomically: true, encoding: .utf8)
    t.expect(FileContentSearch.isRepository(dir.path), "in doubt, a repository")
    let broken = FileContentSearch.searchBlocking("needle", cwd: dir.path)
    t.expect(broken.hits.isEmpty && broken.error != nil, "no fallback inside a repository: \(broken.hits.map(\.path))")
    try good.write(to: config, atomically: true, encoding: .utf8)

    // A linked checkout whose metadata is gone: git itself says "not a git repository", and
    // it is still not a folder to grep blind, ignored files and all.
    let linked = dir.appendingPathComponent("linked")
    try FileManager.default.createDirectory(at: linked.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try "gitdir: /nonexistent/walrus-test/.git/worktrees/gone\n".write(to: linked.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    try "needle\n".write(to: linked.appendingPathComponent("sub/.env"), atomically: true, encoding: .utf8)
    for folder in [linked, linked.appendingPathComponent("sub")] {
      t.expect(FileContentSearch.isRepository(folder.path), "a .git entry settles it")
      let orphaned = FileContentSearch.searchBlocking("needle", cwd: folder.path)
      t.expect(orphaned.hits.isEmpty && orphaned.error == "Search failed", "no fallback in a broken checkout: \(orphaned.hits.map(\.path))")
    }
    try FileManager.default.removeItem(at: linked)

    // A search that ignores SIGTERM and keeps its pipe open is killed; nothing waits on it.
    let stubborn = ["/bin/sh", "-c", "trap '' TERM; printf 'a\\0001\\000one\\n'; while :; do sleep 1; done"]
    var began = Date()
    let killed = FileContentSearch.run(stubborn, cwd: dir.path, limit: 10, timeout: 0.3)
    t.expect(killed.results.timedOut && Date().timeIntervalSince(began) < 5, "a timeout is a hard deadline: \(Date().timeIntervalSince(began))")
    t.eq(killed.results.hits.map(\.path), ["a"])
    // The process exits but a child it started keeps the pipe open.
    began = Date()
    let orphan = FileContentSearch.run(["/bin/sh", "-c", "sleep 30 & exit 0"], cwd: dir.path, limit: 10, timeout: 0.3)
    t.expect(Date().timeIntervalSince(began) < 5 && orphan.results.hits.isEmpty, "an inherited pipe can't hold the search: \(Date().timeIntervalSince(began))")
    // Cancelled while running.
    let midway = FileContentSearch.Cancellation()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { midway.cancel() }
    began = Date()
    _ = FileContentSearch.run(stubborn, cwd: dir.path, limit: 10, timeout: 30, cancel: midway)
    t.expect(Date().timeIntervalSince(began) < 5, "a cancel is a hard deadline too: \(Date().timeIntervalSince(began))")

    // A cancelled search never reports.
    let cancel = FileContentSearch.Cancellation()
    cancel.cancel()
    t.eq(FileContentSearch.searchBlocking("needle", cwd: dir.path, cancel: cancel).hits, [])

    // Process-group signalling: a wrapper script that spawns a long-running grandchild must
    // take the grandchild down with it on cancel and on timeout (even if it ignores SIGTERM).
    func waitForPID(_ url: URL) -> pid_t? {
      let until = Date().addingTimeInterval(3)
      while Date() < until {
        if let raw = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
          let pid = pid_t(raw), pid > 0
        {
          return pid
        }
        usleep(10_000)
      }
      return nil
    }
    func isGone(_ pid: pid_t) -> Bool {
      kill(pid, 0) == -1 && errno == ESRCH
    }

    let wrapper = dir.appendingPathComponent("wrap-search.sh")
    let childPIDFile = dir.appendingPathComponent("child.pid")
    try """
      #!/bin/sh
      /bin/sleep 60 &
      echo $! > '\(childPIDFile.path)'
      wait
      """.write(to: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)

    let cancelGroup = FileContentSearch.Cancellation()
    var recordedPID: pid_t?
    DispatchQueue.global().async {
      recordedPID = waitForPID(childPIDFile)
      cancelGroup.cancel()
    }
    began = Date()
    _ = FileContentSearch.run([wrapper.path], cwd: dir.path, limit: 10, timeout: 30, cancel: cancelGroup)
    t.expect(Date().timeIntervalSince(began) < 5, "wrapper cancel finishes promptly")
    if let pid = recordedPID {
      defer { if !isGone(pid) { kill(pid, SIGKILL) } }
      t.expect(isGone(pid), "grandchild \(pid) is gone after cancel")
    } else {
      t.expect(false, "wrapper never wrote grandchild pid")
    }

    // Grandchild that ignores SIGTERM is killed by SIGKILL on the process group.
    let stubbornPIDFile = dir.appendingPathComponent("stubborn-child.pid")
    let stubbornWrapper = dir.appendingPathComponent("wrap-stubborn.sh")
    try """
      #!/bin/sh
      /bin/sh -c 'trap "" TERM; while :; do /bin/sleep 1; done' &
      echo $! > '\(stubbornPIDFile.path)'
      wait
      """.write(to: stubbornWrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubbornWrapper.path)

    let cancelStubborn = FileContentSearch.Cancellation()
    var stubbornPID: pid_t?
    DispatchQueue.global().async {
      stubbornPID = waitForPID(stubbornPIDFile)
      cancelStubborn.cancel()
    }
    began = Date()
    _ = FileContentSearch.run([stubbornWrapper.path], cwd: dir.path, limit: 10, timeout: 30, cancel: cancelStubborn)
    t.expect(Date().timeIntervalSince(began) < 5, "stubborn wrapper cancel finishes promptly")
    if let pid = stubbornPID {
      defer { if !isGone(pid) { kill(pid, SIGKILL) } }
      t.expect(isGone(pid), "SIGTERM-ignoring grandchild \(pid) is gone after cancel")
    } else {
      t.expect(false, "stubborn wrapper never wrote grandchild pid")
    }

    // The leader exits at once and leaves a SIGTERM-ignoring grandchild holding the output
    // open. The leader stays unreaped (keeping the group id ours) while the group is told to
    // stop, the grandchild is killed, and the leader is then reaped, not left a zombie.
    let orphanPIDFile = dir.appendingPathComponent("orphan-child.pid")
    let leaderPIDFile = dir.appendingPathComponent("leader.pid")
    let leaving = dir.appendingPathComponent("wrap-leaving.sh")
    try """
      #!/bin/sh
      echo $$ > '\(leaderPIDFile.path)'
      /bin/sh -c 'trap "" TERM; while :; do /bin/sleep 1; done' &
      echo $! > '\(orphanPIDFile.path)'
      exit 0
      """.write(to: leaving, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leaving.path)
    began = Date()
    let left = FileContentSearch.run([leaving.path], cwd: dir.path, limit: 10, timeout: 1)
    t.expect(left.results.timedOut, "the grandchild kept the output open until the deadline")
    t.expect(Date().timeIntervalSince(began) < 6, "a leaderless group is stopped promptly")
    if let orphan = waitForPID(orphanPIDFile), let leader = waitForPID(leaderPIDFile) {
      defer { if !isGone(orphan) { kill(orphan, SIGKILL) } }
      t.expect(isGone(orphan), "the grandchild \(orphan) was killed after its leader exited")
      var status: Int32 = 0
      t.expect(waitpid(leader, &status, WNOHANG) == -1 && errno == ECHILD, "the leader \(leader) was reaped")
    } else {
      t.expect(false, "the leaving wrapper never wrote its pids")
    }

    // The `isRepository` probe shares the search's cancellation, deadline and process group.
    try withDirectory { nonRepo in
      let binDir = nonRepo.appendingPathComponent("bin")
      try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
      let probePIDFile = nonRepo.appendingPathComponent("probe.pid")
      let fakeGit = binDir.appendingPathComponent("git")
      try """
        #!/bin/sh
        if [ "$1" = "rev-parse" ]; then
          /bin/sleep 60 &
          echo $! > '\(probePIDFile.path)'
          wait
          exit 128
        fi
        exit 128
        """.write(to: fakeGit, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGit.path)
      let fakePath = "\(binDir.path):/usr/bin:/bin"

      // Cancel during the `isRepository` probe stops it and kills its grandchild.
      let cancelProbe = FileContentSearch.Cancellation()
      var probePID: pid_t?
      DispatchQueue.global().async {
        probePID = waitForPID(probePIDFile)
        cancelProbe.cancel()
      }
      began = Date()
      let cancelledProbe = FileContentSearch.searchBlocking(
        "needle", cwd: nonRepo.path, timeout: 30, cancel: cancelProbe, path: fakePath)
      t.expect(Date().timeIntervalSince(began) < 5, "cancelling during isRepository stops promptly")
      t.expect(cancelledProbe.hits.isEmpty && cancelledProbe.error == nil)
      if let pid = probePID {
        defer { if !isGone(pid) { kill(pid, SIGKILL) } }
        t.expect(isGone(pid), "isRepository grandchild \(pid) is gone after cancel")
      } else {
        t.expect(false, "isRepository probe never wrote grandchild pid")
      }

      // Deadline expires during the `isRepository` probe: shares the search's timeout.
      try? FileManager.default.removeItem(at: probePIDFile)
      began = Date()
      let timedOutProbe = FileContentSearch.searchBlocking(
        "needle", cwd: nonRepo.path, timeout: 0.4, path: fakePath)
      t.expect(timedOutProbe.timedOut && Date().timeIntervalSince(began) < 5, "isRepository shares the search deadline")
      if let raw = try? String(contentsOf: probePIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
        let pid = pid_t(raw), pid > 0
      {
        defer { if !isGone(pid) { kill(pid, SIGKILL) } }
        t.expect(isGone(pid), "isRepository grandchild \(pid) is gone after timeout")
      }
    }
  }
}

func externalEditorTests(_ t: T) throws {
  typealias Launch = ExternalEditor.Launch
  let path = "/tmp/pro ject/Foo.swift"

  // Unset: the caller keeps the default app.
  t.eq(ExternalEditor.launch(setting: nil, path: path), nil)
  t.eq(ExternalEditor.launch(setting: "  \n", path: path, line: 3), nil)

  // No placeholder: an application, kept whole even with spaces.
  t.eq(ExternalEditor.launch(setting: " Visual Studio Code ", path: path, line: 3), .application("Visual Studio Code"))
  t.eq(ExternalEditor.launch(setting: "dev.zed.Zed", path: path), .application("dev.zed.Zed"))
  // …which can still run as a command when no such app exists.
  t.eq(ExternalEditor.commandFallback(setting: "code -g", path: path, line: 3), ["code", "-g", path])
  t.eq(ExternalEditor.commandFallback(setting: "", path: path), nil)

  // Templates.
  t.eq(ExternalEditor.launch(setting: "zed {path}:{line}", path: path, line: 120), .command(["zed", path + ":120"]))
  t.eq(ExternalEditor.launch(setting: "zed {path}:{line}", path: path), .command(["zed", path]))
  t.eq(
    ExternalEditor.launch(setting: "code -g {path}:{line}:{column}", path: path, line: 7),
    .command(["code", "-g", path + ":7:1"]))
  t.eq(
    ExternalEditor.launch(setting: "code -g {path}:{line}:{column}", path: path),
    .command(["code", "-g", path]))
  t.eq(
    ExternalEditor.launch(setting: "idea --line {line} {path}", path: path),
    .command(["idea", "--line", "1", path]))
  t.eq(
    ExternalEditor.launch(setting: "xed --line {line} {path}", path: path, line: 9),
    .command(["xed", "--line", "9", path]))
  t.eq(
    ExternalEditor.launch(setting: "'/Applications/My Editor.app/Contents/MacOS/edit' \"--goto={path}\"", path: path, line: 2),
    .command(["/Applications/My Editor.app/Contents/MacOS/edit", "--goto=" + path]))
  t.eq(
    ExternalEditor.launch(setting: #"/opt/my\ tools/ed "a \"b\" c" '' {path}"#, path: path),
    .command(["/opt/my tools/ed", #"a "b" c"#, "", path]))

  // No shell: whatever the file is called, it is exactly one argument, and the program and
  // argument count never change.
  let hostile = [
    "/tmp/a b; rm -rf ~.txt", "/tmp/$(touch pwned).txt", "/tmp/`id`.txt", "/tmp/x' 'y\" \"z.txt",
    "/tmp/-rf", "/tmp/new\nline.txt", "/tmp/{line}{path}{column}.txt", "/tmp/a:{line}.txt",
    "/tmp/&& open -a Calculator",
  ]
  for name in hostile {
    t.eq(
      ExternalEditor.launch(setting: "edit --wait {path}:{line}", path: name, line: 4),
      .command(["edit", "--wait", name + ":4"]))
    t.eq(ExternalEditor.launch(setting: "edit {path}", path: name), .command(["edit", name]))
    t.eq(ExternalEditor.commandFallback(setting: "edit", path: name), ["edit", name])
  }
  // A placeholder in the program position is not expanded: a file can't choose what runs.
  t.eq(ExternalEditor.launch(setting: "{path} {path}", path: path), .command(["{path}", path]))

  t.eq(ExternalEditor.split("  a   b\tc  "), ["a", "b", "c"])
  t.eq(ExternalEditor.split("a 'b c' d\"e f\"g"), ["a", "b c", "de fg"])
  t.eq(ExternalEditor.split(""), [])
  // Malformed: nothing is guessed, so nothing wrong can run.
  t.eq(ExternalEditor.split("'unterminated quote"), nil)
  t.eq(ExternalEditor.split(#"a "b c"#), nil)
  t.eq(ExternalEditor.split(#"a b\"#), nil)
  t.eq(ExternalEditor.split(#"a "b\"#), nil)
  t.eq(ExternalEditor.split(#"a b\\"#), ["a", #"b\"#])
  t.eq(ExternalEditor.launch(setting: "zed '{path}", path: path), .invalid)
  t.eq(ExternalEditor.launch(setting: #"zed {path} --flag\"#, path: path, line: 2), .invalid)
  t.eq(ExternalEditor.commandFallback(setting: "code 'oops", path: path), nil)
  // An app's name is not a command: an apostrophe in it is fine.
  t.eq(ExternalEditor.launch(setting: "Bob's Editor", path: path), .application("Bob's Editor"))

  // With no editor to take a file, only a document goes to its default app.
  try withDirectory { dir in
    func make(_ name: String, _ data: Data = Data("echo hi\n".utf8), mode: Int = 0o644) throws -> String {
      let url = dir.appendingPathComponent(name)
      try data.write(to: url)
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
      return url.path
    }
    typealias Open = ExternalEditor.DefaultOpen
    t.eq(ExternalEditor.defaultOpen(path: try make("notes.md")), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: try make("Foo.swift")), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: try make("data.json", mode: 0o755)), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: try make("picture.png", Data([0x89, 0x50, 0, 0]))), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: try make("Makefile")), Open.defaultApp)
    // Terminal would run these: shown as text instead.
    t.eq(ExternalEditor.defaultOpen(path: try make("deploy.command", mode: 0o755)), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try make("deploy.COMMAND")), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try make("build.sh")), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try make("tool.py", mode: 0o755)), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try make("gradlew", mode: 0o755)), Open.textEditor)
    // Not text: nothing safe to show.
    // Nothing is read to tell a bare executable script from a binary: both are only shown.
    t.eq(ExternalEditor.defaultOpen(path: try make("binary", Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 1]), mode: 0o755)), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try make("archive.jar", Data([0x50, 0x4B, 3, 4]))), Open.refuse)
    // A pipe named like a script is not a document, and deciding that doesn't wait on it.
    for name in ["live.sh", "live.command", "live.txt", "live"] {
      let pipe = dir.appendingPathComponent(name).path
      t.eq(mkfifo(pipe, 0o755), 0)
      let asked = Date()
      t.eq(ExternalEditor.defaultOpen(path: pipe), Open.refuse)
      t.expect(Date().timeIntervalSince(asked) < 2, "decided without reading")
    }
    t.eq(ExternalEditor.defaultOpen(path: try make("installer.pkg", Data([0x78, 0x61, 0x72, 0x21, 0, 0]))), Open.refuse)
    for bundle in ["Evil.app", "Thing.workflow"] {
      let url = dir.appendingPathComponent(bundle)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      t.eq(ExternalEditor.defaultOpen(path: url.path), Open.refuse)
    }
    // Judged as what it resolves to: an innocent name on a link changes nothing.
    func link(_ name: String, to target: String) throws -> String {
      let path = dir.appendingPathComponent(name).path
      try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
      return path
    }
    t.eq(ExternalEditor.defaultOpen(path: try link("Guide.txt", to: "Evil.app")), Open.refuse)
    t.eq(ExternalEditor.defaultOpen(path: try link("Readme.md", to: "deploy.command")), Open.textEditor)
    t.eq(ExternalEditor.defaultOpen(path: try link("Hop.txt", to: "Guide.txt")), Open.refuse)
    t.eq(ExternalEditor.defaultOpen(path: try link("notes-link.command", to: "notes.md")), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: try link("Dangling.txt", to: "nowhere")), Open.refuse)
    t.expect(ExternalEditor.resolved(dir.appendingPathComponent("Guide.txt").path).hasSuffix("/Evil.app"), "and opened as that file")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
    t.eq(ExternalEditor.defaultOpen(path: dir.appendingPathComponent("folder").path), Open.defaultApp)
    t.eq(ExternalEditor.defaultOpen(path: dir.appendingPathComponent("missing.command").path), Open.refuse)
    t.eq(ExternalEditor.defaultOpen(path: dir.appendingPathComponent("missing.txt").path), Open.defaultApp)
  }

  // Config: optional, tolerant, round-trips.
  t.eq(WalrusConfig().externalEditor, "")
  let legacy = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"compact": true}"#.utf8))
  t.eq(legacy.externalEditor, "")
  t.expect(legacy.compact)
  let garbled = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"externalEditor": {"app": 1}, "compact": true}"#.utf8))
  t.eq(garbled.externalEditor, "")
  t.expect(garbled.compact, "a bad editor value doesn't reset the rest")
  var config = WalrusConfig()
  config.externalEditor = "zed {path}:{line}"
  let saved = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(config))
  t.eq(saved.externalEditor, "zed {path}:{line}")

  // The line a raw reference names, for links that only kept the text.
  t.eq(FileReference.line(of: "Sources/Foo.swift:120"), 120)
  t.eq(FileReference.line(of: "Foo.swift:120:8"), 120)
  t.eq(FileReference.line(of: "docs/plan.md#L12"), 12)
  t.eq(FileReference.line(of: "Foo.swift"), nil)
}
