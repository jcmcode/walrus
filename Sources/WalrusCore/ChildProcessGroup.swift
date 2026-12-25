import Foundation

/// Wrapper descendants can keep output pipes open after search or MCP probes exit.
enum ChildProcessGroup {
  static let terminationGrace: TimeInterval = 0.5

  /// Spawn `executable` as the leader of a new process group (`pgid == pid`).
  static func spawn(
    executable: String, arguments: [String], environment: [String: String], cwd: String,
    captureStderr: Bool, stdinFD: Int32? = nil
  ) -> (pid: pid_t, readFD: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    let readFD = fds[0]
    let writeFD = fds[1]
    var pid: pid_t = 0
    // The child has its own copy of the write end; the read end is the caller's once it runs.
    defer {
      close(writeFD)
      if pid <= 0 { close(readFD) }
    }
    guard fcntl(readFD, F_SETFD, FD_CLOEXEC) != -1, fcntl(writeFD, F_SETFD, FD_CLOEXEC) != -1 else { return nil }

    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
    defer { posix_spawn_file_actions_destroy(&actions) }

    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else { return nil }
    defer { posix_spawnattr_destroy(&attr) }

    let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
    guard posix_spawnattr_setflags(&attr, flags) == 0,
      posix_spawnattr_setpgroup(&attr, 0) == 0,
      posix_spawn_file_actions_addchdir_np(&actions, cwd) == 0,
      (stdinFD.map { posix_spawn_file_actions_adddup2(&actions, $0, STDIN_FILENO) }
        ?? posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)) == 0,
      posix_spawn_file_actions_adddup2(&actions, writeFD, captureStderr ? STDERR_FILENO : STDOUT_FILENO) == 0,
      posix_spawn_file_actions_addopen(
        &actions, captureStderr ? STDOUT_FILENO : STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
    else { return nil }

    var cArgs: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    cArgs.append(nil)
    defer { for p in cArgs { free(p) } }

    var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    cEnv.append(nil)
    defer { for p in cEnv { free(p) } }

    guard posix_spawn(&pid, executable, &actions, &attr, &cArgs, &cEnv) == 0, pid > 0 else {
      pid = 0
      return nil
    }
    return (pid, readFD)
  }

  /// Allow natural completion to drain, otherwise escalate from SIGTERM to SIGKILL. Use waitid with
  /// WNOWAIT until the last group signal so PID reuse can't redirect kill(-pid, …). After leader
  /// exit expect ESRCH or EPERM for a lone zombie. Reap in background if the SIGKILL wait expires.
  static func stop(_ pid: pid_t, wasAsked: Bool, termElapsed: Bool) -> Int32? {
    func leaderExited() -> Bool {
      while true {
        var info = siginfo_t()
        let r = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if r == 0 { return info.si_pid == pid }
        if errno == EINTR { continue }
        return errno == ECHILD  // nothing left to wait for
      }
    }

    func groupGone() -> Bool {
      guard leaderExited() else { return false }
      if kill(-pid, 0) == 0 { return false }
      return errno == ESRCH || errno == EPERM
    }

    func waitUntilGone(_ seconds: TimeInterval) -> Bool {
      if groupGone() { return true }
      let until = Date().addingTimeInterval(seconds)
      while Date() < until {
        usleep(5_000)
        if groupGone() { return true }
      }
      return groupGone()
    }

    /// Reap only after all signals. While launchd reaps descendants, probe with signal 0 to avoid
    /// disturbing a reused group ID.
    func reap() -> Int32? {
      var rawStatus: Int32 = 0
      while true {
        let r = waitpid(pid, &rawStatus, WNOHANG)
        if r == pid {
          let until = Date().addingTimeInterval(terminationGrace)
          while Date() < until, !(kill(-pid, 0) == -1 && errno == ESRCH) { usleep(5_000) }
          let sig = rawStatus & 0x7F
          return sig == 0 ? (rawStatus >> 8) & 0xFF : 128 + sig
        }
        if r < 0 && errno == EINTR { continue }
        if r == 0 {
          // Still exiting after SIGKILL (a process stuck in the kernel): reap it when it ends.
          DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
          }
        }
        return nil
      }
    }

    // Its output ended, so it is exiting; only told to stop if it (or a grandchild) isn't.
    if !wasAsked, waitUntilGone(terminationGrace) { return reap() }
    if !termElapsed {
      if groupGone() { return reap() }
      kill(-pid, SIGTERM)
      if waitUntilGone(terminationGrace) { return reap() }
    }
    if !groupGone() {
      kill(-pid, SIGKILL)
      _ = waitUntilGone(2)
    }
    return reap()
  }
}
