import Foundation

/// Git calls that reach a remote on the user's behalf from a click (Create Pull Request's
/// `ls-remote` and push, the rail's push, pull and fetch, fetching a pull request's head),
/// where nobody can answer a prompt. A credential or SSH host-key
/// prompt would otherwise sit there until the timeout, or open on a terminal Walrus was
/// started from, so each one runs without any way to ask, in a session of its own, and is
/// ended whole when its time is up.
extension Git {
  /// Where Git really sends a fetch and a push for the literal address `url`, after the
  /// `url.<base>.insteadOf` and `url.<base>.pushInsteadOf` rules: Create passes an address
  /// it already resolved from the remote, and Git rewrites an address given on the command
  /// line again, so a broad rule (everything on github.com to a personal mirror) could send
  /// the push somewhere other than the one shown and probed. Git applies `pushInsteadOf` to
  /// the address as given, and `insteadOf` when no push rule matched; the longest prefix wins.
  package static func rewrittenURLs(_ cwd: String, _ url: String) -> (fetch: String, push: String) {
    let fetched = g(cwd, ["ls-remote", "--get-url", "--", url]).stdout.trimmingCharacters(in: .newlines)
    let fetch = fetched.isEmpty ? url : fetched
    let rules = g(cwd, ["config", "-z", "--get-regexp", #"^url\..*\.pushinsteadof$"#]).stdout
    var best: (base: String, prefix: String)?
    for entry in rules.split(separator: "\0") {
      let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { continue }
      let key = parts[0]
      let prefix = String(parts[1])
      guard key.hasPrefix("url."), key.lowercased().hasSuffix(".pushinsteadof"), url.hasPrefix(prefix) else { continue }
      let base = String(key.dropFirst("url.".count).dropLast(".pushinsteadof".count))
      if prefix.count > (best?.prefix.count ?? -1) { best = (base, prefix) }
    }
    guard let best else { return (fetch, fetch) }
    return (fetch, best.base + url.dropFirst(best.prefix.count))
  }

  /// `base` with every way Git and SSH could ask the user turned off: Git's terminal
  /// prompt, `GIT_ASKPASS` / `core.askPass` and `SSH_ASKPASS` (an askpass that fails, so
  /// Git gives up instead of falling back to a terminal), Git Credential Manager's dialogs,
  /// and SSH's own passphrase and host-key prompts (`BatchMode`). A configured credential
  /// helper (the macOS keychain, `gh auth git-credential`) and a loaded ssh-agent key still
  /// work: they answer without asking. An SSH command the user chose (`GIT_SSH_COMMAND`,
  /// `GIT_SSH`, `core.sshCommand`) is left alone.
  package static func nonInteractiveEnvironment(_ cwd: String, base: [String: String] = Shell.repositoryNeutral())
    -> [String: String]
  {
    var env = Shell.repositoryNeutral(base)
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_ASKPASS"] = "/usr/bin/false"
    env["SSH_ASKPASS"] = "/usr/bin/false"
    env["SSH_ASKPASS_REQUIRE"] = "never"
    env["GCM_INTERACTIVE"] = "never"
    let configured = g(cwd, ["config", "--get", "core.sshCommand"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if (env["GIT_SSH_COMMAND"] ?? "").isEmpty, (env["GIT_SSH"] ?? "").isEmpty, configured.isEmpty {
      env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
    }
    return env
  }

  /// `git -C cwd <args>` against a remote: `nonInteractiveEnvironment`, stdin from
  /// /dev/null, and its own session (`POSIX_SPAWN_SETSID`), so it has no controlling terminal
  /// for SSH to open and is the leader of a process group of its own. At `timeout` the whole
  /// group (git, ssh, a credential helper) is ended, SIGTERM then SIGKILL, and the status is 124.
  package static func remote(_ cwd: String, _ args: [String], timeout: TimeInterval) -> Shell.Result {
    guard let git = Shell.which("git") else { return Shell.Result(status: 127, stdout: "", stderr: "not found: git") }
    let r = runInOwnSession(
      [git, "-c", "core.quotepath=off", "-C", cwd] + args, env: nonInteractiveEnvironment(cwd), timeout: timeout)
    guard r.status == 124 else {
      guard !r.ok, GitRemoteFailure.refusedPrompt(r.stderr) else { return r }
      var refused = r
      refused.stderr = GitRemoteFailure.annotated(r.stderr)
      return refused
    }
    var timedOut = r
    timedOut.stderr += (r.stderr.isEmpty ? "" : "\n") + "walrus: timed out after \(Int(timeout)) seconds waiting for the remote"
    return timedOut
  }

  /// Runs `argv` (an absolute executable first) as described in `remote`. Blocks for at most
  /// about `timeout` plus a few seconds of cleanup: call off the main thread.
  package static func runInOwnSession(_ argv: [String], env: [String: String], cwd: String? = nil, timeout: TimeInterval)
    -> Shell.Result
  {
    func failed(_ why: String) -> Shell.Result { Shell.Result(status: 126, stdout: "", stderr: why) }
    var outPipe: [Int32] = [-1, -1]
    var errPipe: [Int32] = [-1, -1]
    guard pipe(&outPipe) == 0 else { return failed(String(cString: strerror(errno))) }
    guard pipe(&errPipe) == 0 else {
      outPipe.forEach { close($0) }
      return failed(String(cString: strerror(errno)))
    }
    for fd in outPipe + errPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    var actions: posix_spawn_file_actions_t?
    var attr: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attr)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attr)
    }
    var ready =
      posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0
      && posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0
      && posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO) == 0
      && posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO) == 0
    if let cwd { ready = ready && posix_spawn_file_actions_addchdir_np(&actions, cwd) == 0 }
    var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (cArgs + cEnv).forEach { free($0) } }
    var pid: pid_t = 0
    let spawned = ready ? posix_spawn(&pid, argv[0], &actions, &attr, &cArgs, &cEnv) : EINVAL
    close(outPipe[1])
    close(errPipe[1])
    guard spawned == 0, pid > 0 else {
      close(outPipe[0])
      close(errPipe[0])
      return failed(String(cString: strerror(spawned)))
    }

    /// The leader has exited; it is only looked at, never reaped, until the last signal to
    /// its group is sent, so its pid (the group's id) can't be handed to another process.
    func leaderExited() -> Bool {
      var info = siginfo_t()
      while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
        if errno != EINTR { return true }
      }
      return info.si_pid == pid
    }
    var out = Data()
    var err = Data()
    var open: [Int32: Bool] = [outPipe[0]: true, errPipe[0]: true]
    let deadline = Date().addingTimeInterval(timeout)
    var timedOut = false
    var exitedAt: Date?
    var chunk = [UInt8](repeating: 0, count: 16 * 1024)
    while open.values.contains(true) {
      if Date() >= deadline {
        timedOut = !leaderExited()
        break
      }
      if exitedAt == nil, leaderExited() { exitedAt = Date() }
      // Something it started may keep a pipe open after it has gone: don't wait on that.
      if let exitedAt, Date().timeIntervalSince(exitedAt) > 2 { break }
      var fds = open.filter(\.value).map { pollfd(fd: $0.key, events: Int16(POLLIN), revents: 0) }
      let n = poll(&fds, nfds_t(fds.count), 50)
      if n <= 0 { continue }
      for p in fds where p.revents != 0 {
        let got = read(p.fd, &chunk, chunk.count)
        if got > 0 {
          if p.fd == outPipe[0] { out.append(contentsOf: chunk[0..<got]) } else { err.append(contentsOf: chunk[0..<got]) }
        } else if got == 0 || (errno != EINTR && errno != EAGAIN) {
          open[p.fd] = false
        }
      }
    }
    close(outPipe[0])
    close(errPipe[0])
    // Its output may be closed before it has exited: it still gets until the deadline.
    while !timedOut, !leaderExited() {
      if Date() >= deadline { timedOut = true } else { usleep(10_000) }
    }
    if timedOut {
      kill(-pid, SIGTERM)
      let grace = Date().addingTimeInterval(1)
      while !leaderExited(), Date() < grace { usleep(20_000) }
      kill(-pid, SIGKILL)
    } else {
      // Done: a helper it left behind (a credential helper, an ssh master) goes with it, while
      // the unreaped leader still holds the group's id.
      kill(-pid, SIGTERM)
    }
    // Reaped now, which after SIGKILL takes moments; never left a zombie.
    var status: Int32 = 0
    let stop = Date().addingTimeInterval(2)
    var reaped = false
    while Date() < stop {
      let r = waitpid(pid, &status, WNOHANG)
      if r == pid || (r < 0 && errno != EINTR) {
        reaped = r == pid
        break
      }
      usleep(10_000)
    }
    if !reaped {
      timedOut = true
      DispatchQueue.global(qos: .utility).async {
        var s: Int32 = 0
        while waitpid(pid, &s, 0) < 0, errno == EINTR {}
      }
    }
    let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    return Shell.Result(
      status: timedOut ? 124 : code, stdout: String(decoding: out, as: UTF8.self), stderr: String(decoding: err, as: UTF8.self))
  }
}
