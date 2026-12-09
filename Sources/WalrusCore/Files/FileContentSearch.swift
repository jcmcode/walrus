import Foundation

/// Search inside the files of a checkout, for the Files panel's Contents mode.
///
/// `git grep` does the work: it already knows the tracked and untracked-but-not-ignored
/// files, skips binaries, and is fast on large repositories. Its output is read as it
/// arrives and the process is stopped at the result cap, so a one-letter query in a big
/// checkout can't buffer the whole repository in memory.
package enum FileContentSearch {
  package struct Hit: Hashable, Sendable {
    /// Relative to the searched directory.
    package let path: String
    /// 1-based.
    package let line: Int
    /// The matched line, trimmed and shortened for a one-line row.
    package let text: String

    package init(path: String, line: Int, text: String) {
      self.path = path
      self.line = line
      self.text = text
    }
  }

  package struct Results: Equatable, Sendable {
    package var hits: [Hit] = []
    /// More matches exist than are listed (result cap or output cap reached).
    package var truncated = false
    /// The search ran out of time; `hits` holds what arrived before that.
    package var timedOut = false
    /// Why nothing could be searched (bad pattern, no search tool, …).
    package var error: String?

    package init(hits: [Hit] = [], truncated: Bool = false, timedOut: Bool = false, error: String? = nil) {
      self.hits = hits
      self.truncated = truncated
      self.timedOut = timedOut
      self.error = error
    }
  }

  package static let defaultLimit = 500
  /// Longest matched text kept per row. A minified bundle's "line" can be megabytes.
  package static let maxTextLength = 240
  /// Stop reading after this much output even if the hit cap wasn't reached (very long lines).
  static let maxOutputBytes = 8 * 1024 * 1024

  /// The pattern as typed, minus anything after a line break: git reads a newline in a
  /// pattern as "several patterns", which a one-line search field never means.
  package static func normalized(_ query: String) -> String? {
    let first = query.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let trimmed = first.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Lowercase queries ignore case, any uppercase letter makes the search exact ("smart case").
  package static func ignoresCase(_ query: String) -> Bool {
    !query.contains(where: \.isUppercase)
  }

  /// `git grep` for a checkout. Run it with the checkout as the working directory: paths
  /// come back relative to it and only files under it are searched.
  ///
  /// The query follows `-e`, so one that starts with a dash can't read as an option, and
  /// every option a user's git config could change the output with is pinned.
  package static func gitArguments(query: String, regex: Bool = false) -> [String] {
    var args = [
      "git", "--no-pager", "grep", "-n", "-I", "-z", "--no-color", "--no-column", "--no-full-name",
      // `submodule.recurse=true` can't be combined with `--untracked`: git would refuse to run.
      "--untracked", "--no-recurse-submodules", regex ? "-E" : "-F",
    ]
    if ignoresCase(query) { args.append("-i") }
    return args + ["-e", query, "--"]
  }

  /// Plain `grep` for a folder that isn't a repository. It has no ignore rules to follow,
  /// so it skips the same heavy directories the file index does.
  package static func grepArguments(query: String, regex: Bool = false) -> [String] {
    var args = ["/usr/bin/grep", "-r", "-n", "-I", "--null", "-D", "skip", regex ? "-E" : "-F"]
    if ignoresCase(query) { args.append("-i") }
    args += FileIndex.skippedDirectories.sorted().map { "--exclude-dir=\($0)" }
    return args + ["-e", query, "."]
  }

  // MARK: Parsing

  /// Parse `path NUL line NUL text LF` records (`git grep -n -z`) or `path NUL line ":" text LF`
  /// (`grep -n --null`). The path ends at the first NUL, never at a newline, so a file name
  /// containing a line break stays whole.
  ///
  /// Returns the hits and how many bytes they used. Bytes after that belong to a record
  /// that hasn't fully arrived; pass `complete` once the stream ended to take a last line
  /// with no trailing newline.
  package static func parse(_ bytes: [UInt8], complete: Bool = true, limit: Int = .max)
    -> (hits: [Hit], consumed: Int)
  {
    var hits: [Hit] = []
    var start = 0
    let end = bytes.count
    while start < end, hits.count < limit {
      guard let pathEnd = bytes[start..<end].firstIndex(of: 0) else { break }
      var cursor = pathEnd + 1
      var line = 0
      var digits = 0
      while cursor < end, bytes[cursor] >= 0x30, bytes[cursor] <= 0x39, digits < 12 {
        line = line * 10 + Int(bytes[cursor] - 0x30)
        cursor += 1
        digits += 1
      }
      guard cursor < end else { break }
      let lineEnd = bytes[cursor..<end].firstIndex(of: 0x0A)
      guard lineEnd != nil || complete else { break }
      let recordEnd = lineEnd ?? end
      // Anything else isn't a record we understand: skip to the next line and carry on.
      if digits > 0, bytes[cursor] == 0 || bytes[cursor] == 0x3A {
        var path = String(decoding: bytes[start..<pathEnd], as: UTF8.self)
        if path.hasPrefix("./") { path.removeFirst(2) }
        hits.append(Hit(path: path, line: line, text: displayText(bytes[(cursor + 1)..<recordEnd])))
      }
      start = lineEnd.map { $0 + 1 } ?? end
    }
    return (hits, start)
  }

  package static func parse(_ output: String) -> [Hit] {
    parse(Array(output.utf8)).hits
  }

  /// One row's worth of a matched line: no indentation, no control characters, bounded length.
  static func displayText(_ bytes: ArraySlice<UInt8>) -> String {
    // Bound the decode too: four bytes per character is the most UTF-8 needs.
    let slice = bytes.prefix(maxTextLength * 4 + 64)
    var text = String(decoding: slice, as: UTF8.self)
    if text.hasSuffix("\r") { text.removeLast() }
    text = String(text.drop(while: { $0 == " " || $0 == "\t" }))
    if text.contains(where: { $0 == "\t" || $0.isNewline }) {
      text = String(text.map { $0 == "\t" || $0.isNewline ? " " : $0 })
    }
    if text.count > maxTextLength || slice.count < bytes.count {
      text = String(text.prefix(maxTextLength)) + "…"
    }
    return text
  }

  // MARK: Running

  /// Search `cwd`. Cancelling the task stops the search process.
  @concurrent package static func search(
    _ query: String, cwd: String, regex: Bool = false, limit: Int = defaultLimit,
    timeout: TimeInterval = 10
  ) async -> Results {
    let cancel = Cancellation()
    return await withTaskCancellationHandler {
      searchBlocking(query, cwd: cwd, regex: regex, limit: limit, timeout: timeout, cancel: cancel)
    } onCancel: {
      cancel.cancel()
    }
  }

  /// The search itself. Blocks until it finishes, times out or is cancelled: call off the main thread.
  package static func searchBlocking(
    _ query: String, cwd: String, regex: Bool = false, limit: Int = defaultLimit,
    timeout: TimeInterval = 10, cancel: Cancellation = Cancellation(), path: String? = nil
  ) -> Results {
    guard let query = normalized(query), limit > 0 else { return Results() }
    let deadline = Date().addingTimeInterval(timeout)
    var r = run(
      gitArguments(query: query, regex: regex), cwd: cwd, limit: limit,
      timeout: max(0, deadline.timeIntervalSinceNow), cancel: cancel, path: path)
    // 1 only means no match. Anything else is a failure, and only one kind of failure may
    // fall back to plain grep: the folder not being a repository at all. Plain grep knows no
    // .gitignore, so falling back inside a repository would list matches from `.env`.
    if r.status > 1, !cancel.isCancelled, !r.results.timedOut {
      let probe = probeRepository(cwd, deadline: deadline, cancel: cancel, path: path)
      if probe.timedOut {
        r.results.timedOut = true
      } else if !probe.isRepository, !cancel.isCancelled {
        r = run(
          grepArguments(query: query, regex: regex), cwd: cwd, limit: limit,
          timeout: max(0, deadline.timeIntervalSinceNow), cancel: cancel, path: path)
      }
    }
    if r.results.hits.isEmpty, !r.results.timedOut, r.status > 1, !cancel.isCancelled {
      r.results.error = regex ? "Invalid pattern" : "Search failed"
    }
    return r.results
  }

  /// False only when `cwd` is known not to be in a repository: no `.git` (folder, file or
  /// link) in it or above it, and git, if there is one, says the same. A `.git` alone
  /// settles it: a linked checkout whose metadata is gone makes git say "not a git
  /// repository" too, and its ignored files must still not be searched. Any other doubt (a
  /// broken config, a timeout, cancellation) also counts as a repository.
  package static func isRepository(
    _ cwd: String, timeout: TimeInterval = 5, cancel: Cancellation = Cancellation(), path: String? = nil
  ) -> Bool {
    probeRepository(cwd, deadline: Date().addingTimeInterval(timeout), cancel: cancel, path: path).isRepository
  }

  private static func probeRepository(
    _ cwd: String, deadline: Date, cancel: Cancellation, path: String?
  ) -> (isRepository: Bool, timedOut: Bool) {
    var folder = URL(fileURLWithPath: cwd).standardizedFileURL
    while true {
      var st = stat()
      if lstat(folder.appendingPathComponent(".git").path, &st) == 0 { return (true, false) }
      let parent = folder.deletingLastPathComponent()
      if parent.path == folder.path { break }
      folder = parent
    }
    // No marker, but git can be pointed at a repository in other ways (GIT_DIR, a bare one).
    guard let git = Shell.which("git", path: path) else { return (false, false) }
    if cancel.isCancelled { return (true, false) }
    if Date() >= deadline { return (true, true) }
    var env = Shell.environment
    if let path { env["PATH"] = path }
    // The message is matched below, so it must not arrive translated.
    env["LC_ALL"] = "C"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    let r = captureStream(
      executable: git, arguments: [git, "rev-parse", "--git-dir"],
      environment: env, cwd: cwd, captureStderr: true,
      maxBytes: 64 * 1024, deadline: deadline, cancel: cancel
    )
    if cancel.isCancelled { return (true, false) }
    if r.timedOut { return (true, true) }
    let stderr = String(decoding: r.bytes, as: UTF8.self)
    return (!(r.status == 128 && stderr.contains("not a git repository")), false)
  }

  /// Lets a cancelled task stop a process group that is started later on another thread.
  package final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var pgid: pid_t?

    package init() {}

    package var isCancelled: Bool { lock.withLock { cancelled } }

    package func cancel() {
      lock.withLock {
        cancelled = true
        // Signal inside the lock so `adopt(nil)` cannot return and reap the pid concurrently.
        if let pgid { kill(-pgid, SIGTERM) }
      }
    }

    /// False when already cancelled: caller should terminate the group immediately.
    func adopt(_ group: pid_t?) -> Bool {
      lock.withLock {
        pgid = group
        return !cancelled
      }
    }
  }

  /// How long a search process group gets to exit after SIGTERM before it is killed, and how
  /// long its exit is waited for after that.
  static let terminationGrace: TimeInterval = 0.5

  /// Run one search command, reading hits as they arrive. Blocks, but never for much longer
  /// than `timeout`: call off the main thread.
  ///
  /// The child runs in its own process group (`POSIX_SPAWN_SETPGROUP`), so cancel, timeout
  /// or an early cap stop both a wrapper script and every grandchild it started. Nothing
  /// waits on the process without a deadline: SIGTERM, then SIGKILL after `terminationGrace`;
  /// the pipe is polled, never read blind.
  package static func run(
    _ argv: [String], cwd: String, limit: Int, timeout: TimeInterval,
    cancel: Cancellation = Cancellation(), path: String? = nil
  ) -> (results: Results, status: Int32) {
    if cancel.isCancelled { return (Results(), 143) }
    if timeout <= 0 { return (Results(timedOut: true), 143) }
    guard let first = argv.first, let exe = Shell.which(first, path: path) else { return (Results(), 127) }
    var env = Shell.environment
    if let path { env["PATH"] = path }
    // A read-only search must never take a lock an agent's commit is waiting for.
    env["GIT_OPTIONAL_LOCKS"] = "0"
    let arguments = [exe] + Array(argv.dropFirst())
    guard let spawned = spawnInNewProcessGroup(
      executable: exe, arguments: arguments, environment: env, cwd: cwd, captureStderr: false)
    else { return (Results(), 127) }
    let pid = spawned.pid
    let fd = spawned.readFD
    // Adopted once running, so a cancel can always signal the group; one that came first stops it here.
    if !cancel.adopt(pid) { kill(-pid, SIGTERM) }

    var results = Results()
    var buffer: [UInt8] = []
    var total = 0
    let deadline = Date().addingTimeInterval(timeout)
    var timedOut = false
    var stoppedEarly = false
    /// Set once the group was told to stop: reading ends here even if the pipe stays open.
    var drainUntil: Date?
    var drainExpired = false
    var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      if drainUntil == nil {
        if cancel.isCancelled {
          drainUntil = Date().addingTimeInterval(terminationGrace)
        } else if Date() >= deadline {
          timedOut = true
          drainUntil = Date().addingTimeInterval(terminationGrace)
        }
        if drainUntil != nil { kill(-pid, SIGTERM) }
      }
      if let drainUntil, Date() >= drainUntil {
        drainExpired = true
        break
      }
      var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&poller, 1, 50)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      if ready < 0 { break }
      let n = read(fd, &chunk, chunk.count)
      if n < 0, errno == EINTR || errno == EAGAIN { continue }
      if n <= 0 { break }
      total += n
      buffer.append(contentsOf: chunk[0..<n])
      // One past the cap tells "exactly the cap" from "more exist".
      let parsed = parse(buffer, complete: false, limit: limit + 1 - results.hits.count)
      results.hits.append(contentsOf: parsed.hits)
      buffer.removeFirst(parsed.consumed)
      if results.hits.count > limit || total > maxOutputBytes {
        stoppedEarly = true
        break
      }
    }
    if stoppedEarly {
      results.truncated = true
      kill(-pid, SIGTERM)
    } else if !buffer.isEmpty, drainUntil == nil {
      results.hits.append(contentsOf: parse(buffer, complete: true, limit: limit + 1 - results.hits.count).hits)
    }
    close(fd)
    // Detach from `cancel` before reaping `pid` so a late cancel can never signal a reused pid.
    _ = cancel.adopt(nil)
    let status = stop(pid, wasAsked: drainUntil != nil || stoppedEarly, termElapsed: drainExpired)
    if results.hits.count > limit {
      results.hits.removeLast(results.hits.count - limit)
      results.truncated = true
    }
    results.timedOut = timedOut && !stoppedEarly
    // A process that wouldn't even die to SIGKILL in time has no status to read.
    return (results, stoppedEarly ? 0 : status ?? 143)
  }

  /// Run a short probe command in its own process group, capturing up to `maxBytes` of its
  /// output stream with the shared `deadline` and `cancel`.
  private static func captureStream(
    executable: String, arguments: [String], environment: [String: String], cwd: String,
    captureStderr: Bool, maxBytes: Int, deadline: Date, cancel: Cancellation
  ) -> (bytes: [UInt8], status: Int32, timedOut: Bool) {
    guard let spawned = spawnInNewProcessGroup(
      executable: executable, arguments: arguments, environment: environment,
      cwd: cwd, captureStderr: captureStderr)
    else { return ([], 127, false) }
    let pid = spawned.pid
    let fd = spawned.readFD
    if !cancel.adopt(pid) { kill(-pid, SIGTERM) }

    var bytes: [UInt8] = []
    var timedOut = false
    var capped = false
    var drainUntil: Date?
    var drainExpired = false
    var chunk = [UInt8](repeating: 0, count: 8 * 1024)
    while true {
      if drainUntil == nil {
        if cancel.isCancelled {
          drainUntil = Date().addingTimeInterval(terminationGrace)
        } else if Date() >= deadline {
          timedOut = true
          drainUntil = Date().addingTimeInterval(terminationGrace)
        }
        if drainUntil != nil { kill(-pid, SIGTERM) }
      }
      if let drainUntil, Date() >= drainUntil {
        drainExpired = true
        break
      }
      var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&poller, 1, 50)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      if ready < 0 { break }
      let n = read(fd, &chunk, chunk.count)
      if n < 0, errno == EINTR || errno == EAGAIN { continue }
      if n <= 0 { break }
      let room = maxBytes - bytes.count
      if room > 0 { bytes.append(contentsOf: chunk[0..<min(n, room)]) }
      if bytes.count >= maxBytes {
        capped = true
        break
      }
    }
    if capped { kill(-pid, SIGTERM) }
    close(fd)
    _ = cancel.adopt(nil)
    let status = stop(pid, wasAsked: drainUntil != nil || capped, termElapsed: drainExpired)
    return (bytes, status ?? 143, timedOut)
  }

  /// Spawn `executable` as the leader of a new process group (`pgid == pid`).
  private static func spawnInNewProcessGroup(
    executable: String, arguments: [String], environment: [String: String], cwd: String,
    captureStderr: Bool
  ) -> (pid: pid_t, readFD: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    let readFD = fds[0]
    let writeFD = fds[1]
    guard fcntl(readFD, F_SETFD, FD_CLOEXEC) != -1,
      fcntl(writeFD, F_SETFD, FD_CLOEXEC) != -1
    else {
      close(readFD)
      close(writeFD)
      return nil
    }

    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else {
      close(readFD)
      close(writeFD)
      return nil
    }
    defer { posix_spawn_file_actions_destroy(&actions) }

    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else {
      close(readFD)
      close(writeFD)
      return nil
    }
    defer { posix_spawnattr_destroy(&attr) }

    let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
    guard posix_spawnattr_setflags(&attr, flags) == 0,
      posix_spawnattr_setpgroup(&attr, 0) == 0,
      posix_spawn_file_actions_addchdir_np(&actions, cwd) == 0,
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
      posix_spawn_file_actions_adddup2(&actions, writeFD, captureStderr ? STDERR_FILENO : STDOUT_FILENO) == 0,
      posix_spawn_file_actions_addopen(
        &actions, captureStderr ? STDOUT_FILENO : STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
    else {
      close(readFD)
      close(writeFD)
      return nil
    }

    var cArgs: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    cArgs.append(nil)
    defer { for p in cArgs { free(p) } }

    var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    cEnv.append(nil)
    defer { for p in cEnv { free(p) } }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, executable, &actions, &attr, &cArgs, &cEnv)
    close(writeFD)
    guard rc == 0, pid > 0 else {
      close(readFD)
      return nil
    }
    return (pid, readFD)
  }

  /// End the process group `pid` and reap its leader within bounds: a group that finished on
  /// its own gets a moment to drain, anything else SIGTERM, then SIGKILL. The leader is only
  /// looked at (`waitid` with `WNOWAIT`), never reaped, until the last signal to the group
  /// has been sent: an unreaped leader keeps its pid, and so the group id, from being handed
  /// to another process, so `kill(-pid, …)` can only reach this search. Once the leader has
  /// exited, a group answers ESRCH, or EPERM when only that zombie is left in it.
  /// A leader still not gone after the SIGKILL wait is reaped in the background, never left
  /// a zombie.
  private static func stop(_ pid: pid_t, wasAsked: Bool, termElapsed: Bool) -> Int32? {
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

    /// Every signal has been sent: now the leader may be reaped. Descendants that died with
    /// it may still be zombies waiting for launchd; give that a moment, with signal 0 only,
    /// which can't disturb whoever might get the group id next.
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
