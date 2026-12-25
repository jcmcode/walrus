import Foundation

/// Search inside a checkout's files, for the Files panel's Contents mode.
///
/// `git grep` knows the tracked and untracked-but-not-ignored files, skips binaries, and is fast.
/// Its output is read as it arrives and the process stopped at the result cap, so a one-letter
/// query can't buffer the whole repository.
package enum FileContentSearch {
  package struct Hit: Hashable, Sendable {
    /// Relative to the searched directory.
    package let path: String
    /// 1-based.
    package let line: Int
    /// Trimmed and shortened for a one-line row.
    package let text: String

    package init(path: String, line: Int, text: String) {
      self.path = path
      self.line = line
      self.text = text
    }
  }

  package struct Results: Equatable, Sendable {
    package var hits: [Hit] = []
    /// Result cap or output cap reached.
    package var truncated = false
    /// `hits` holds what arrived before that.
    package var timedOut = false
    /// Bad pattern, no search tool, …
    package var error: String?

    package init(hits: [Hit] = [], truncated: Bool = false, timedOut: Bool = false, error: String? = nil) {
      self.hits = hits
      self.truncated = truncated
      self.timedOut = timedOut
      self.error = error
    }
  }

  package static let defaultLimit = 500
  /// A minified bundle's "line" can be megabytes.
  package static let maxTextLength = 240
  /// For very long lines, before the hit cap is reached.
  static let maxOutputBytes = 8 * 1024 * 1024

  /// Drops anything after a line break: git reads a newline as "several patterns".
  package static func normalized(_ query: String) -> String? {
    let first = query.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let trimmed = first.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// "Smart case": any uppercase letter makes the search exact.
  package static func ignoresCase(_ query: String) -> Bool {
    !query.contains(where: \.isUppercase)
  }

  /// Run with the checkout as the working directory: paths come back relative to it and only files
  /// under it are searched. The query follows `-e`, so a leading dash can't read as an option, and
  /// every option git config could change the output with is pinned.
  package static func gitArguments(query: String, regex: Bool = false) -> [String] {
    var args = [
      "git", "--no-pager", "grep", "-n", "-I", "-z", "--no-color", "--no-column", "--no-full-name",
      // git refuses to combine `submodule.recurse=true` with `--untracked`.
      "--untracked", "--no-recurse-submodules", regex ? "-E" : "-F",
    ]
    if ignoresCase(query) { args.append("-i") }
    return args + ["-e", query, "--"]
  }

  /// For a folder that isn't a repository. Without ignore rules, skips the same heavy directories
  /// as the file index.
  package static func grepArguments(query: String, regex: Bool = false) -> [String] {
    var args = ["/usr/bin/grep", "-r", "-n", "-I", "--null", "-D", "skip", regex ? "-E" : "-F"]
    if ignoresCase(query) { args.append("-i") }
    args += FileIndex.skippedDirectories.sorted().map { "--exclude-dir=\($0)" }
    return args + ["-e", query, "."]
  }

  // MARK: Parsing

  /// Parse `path NUL line NUL text LF` (`git grep -n -z`) or `path NUL line ":" text LF` (`grep -n
  /// --null`). The path ends at the first NUL, so a file name with a line break stays whole.
  ///
  /// Also returns how many bytes were used; the rest is an incomplete record. Pass `complete` once
  /// the stream ended to take a last line without a newline.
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
      // Not a record we understand: skip to the next line.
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

  /// No indentation or control characters, bounded length.
  static func displayText(_ bytes: ArraySlice<UInt8>) -> String {
    // Bounds the decode too: UTF-8 needs at most four bytes per character.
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

  /// Cancelling the task stops the process.
  @concurrent package static func search(_ query: String, cwd: String) async -> Results {
    let cancel = Cancellation()
    return await withTaskCancellationHandler {
      searchBlocking(query, cwd: cwd, cancel: cancel)
    } onCancel: {
      cancel.cancel()
    }
  }

  /// Blocks until it finishes, times out or is cancelled: call off the main thread.
  package static func searchBlocking(
    _ query: String, cwd: String, regex: Bool = false, limit: Int = defaultLimit,
    timeout: TimeInterval = 10, cancel: Cancellation = Cancellation(), path: String? = nil
  ) -> Results {
    guard let query = normalized(query), limit > 0 else { return Results() }
    let deadline = Date().addingTimeInterval(timeout)
    var r = run(
      gitArguments(query: query, regex: regex), cwd: cwd, limit: limit,
      timeout: max(0, deadline.timeIntervalSinceNow), cancel: cancel, path: path)
    // 1 only means no match. Only one failure may fall back to plain grep: the folder not being a
    // repository. Plain grep knows no .gitignore, so inside one it would list matches from `.env`.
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

  /// False only when `cwd` is known not to be in a repository: no `.git` in it or above it, and git
  /// says the same. A `.git` alone settles it: a linked checkout whose metadata is gone makes git
  /// say "not a git repository" too, and its ignored files must still not be searched. Any other
  /// doubt also counts as a repository.
  package static func isRepository(_ cwd: String) -> Bool {
    probeRepository(cwd, deadline: Date().addingTimeInterval(5), cancel: Cancellation(), path: nil).isRepository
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
    // git can find a repository in other ways (GIT_DIR, a bare one).
    guard let git = Shell.which("git", path: path) else { return (false, false) }
    if cancel.isCancelled { return (true, false) }
    if Date() >= deadline { return (true, true) }
    var env = environment(path: path)
    env["LC_ALL"] = "C"  // The probe matches Git's error text.
    var bytes: [UInt8] = []
    let maxBytes = 64 * 1024
    let r = stream(git, arguments: [git, "rev-parse", "--git-dir"], cwd: cwd, environment: env,
      captureStderr: true, deadline: deadline, cancel: cancel) { chunk in
      bytes.append(contentsOf: chunk.prefix(maxBytes - bytes.count))
      return bytes.count < maxBytes
    }
    if cancel.isCancelled { return (true, false) }
    if r.timedOut { return (true, true) }
    let stderr = String(decoding: bytes, as: UTF8.self)
    return (!(r.status == 128 && stderr.contains("not a git repository")), false)
  }

  /// Works even for a process group started later on another thread.
  package final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var pgid: pid_t?

    package init() {}

    package var isCancelled: Bool { lock.withLock { cancelled } }

    package func cancel() {
      lock.withLock {
        cancelled = true
        // Inside the lock, so `adopt(nil)` cannot return and reap the pid concurrently.
        if let pgid { kill(-pgid, SIGTERM) }
      }
    }

    /// False when already cancelled: the caller must terminate the group.
    func adopt(_ group: pid_t?) -> Bool {
      lock.withLock {
        pgid = group
        return !cancelled
      }
    }
  }

  /// Stops one hit past the cap, to tell an exact fit from a truncated search.
  package static func run(
    _ argv: [String], cwd: String, limit: Int, timeout: TimeInterval,
    cancel: Cancellation = Cancellation(), path: String? = nil
  ) -> (results: Results, status: Int32) {
    if cancel.isCancelled { return (Results(), 143) }
    if timeout <= 0 { return (Results(timedOut: true), 143) }
    guard let first = argv.first, let exe = Shell.which(first, path: path) else { return (Results(), 127) }
    var results = Results()
    var buffer: [UInt8] = []
    let readLimit = limit == .max ? limit : limit + 1
    var total = 0
    let output = stream(exe, arguments: [exe] + argv.dropFirst(), cwd: cwd, environment: environment(path: path),
      captureStderr: false, deadline: Date().addingTimeInterval(timeout), cancel: cancel) { chunk in
      total += chunk.count
      buffer.append(contentsOf: chunk)
      // Avoid rescanning a long line for every chunk.
      guard chunk.contains(0x0A) else { return total <= maxOutputBytes }
      let parsed = parse(buffer, complete: false, limit: readLimit - results.hits.count)
      results.hits.append(contentsOf: parsed.hits)
      buffer.removeFirst(parsed.consumed)
      return results.hits.count <= limit && total <= maxOutputBytes
    }
    if output.stoppedEarly {
      results.truncated = true
    } else if !buffer.isEmpty, !output.toldToStop {
      results.hits.append(contentsOf: parse(buffer, complete: true, limit: readLimit - results.hits.count).hits)
    }
    if results.hits.count > limit {
      results.hits.removeLast(results.hits.count - limit)
      results.truncated = true
    }
    results.timedOut = output.timedOut && !output.stoppedEarly
    return (results, output.stoppedEarly ? 0 : output.status)
  }

  /// A read-only search must never take a lock an agent's commit is waiting for.
  private static func environment(path: String?) -> [String: String] {
    var env = Shell.repositoryNeutral()
    if let path { env["PATH"] = path }
    env["GIT_OPTIONAL_LOCKS"] = "0"
    return env
  }

  /// The repository probe reads stderr and the search stdout, with the same cancellation and
  /// reaping order even if a descendant keeps the pipe open. The deadline is evaluated after spawn
  /// so the search gets its full timeout; the probe passes an existing one.
  private static func stream(
    _ executable: String, arguments: [String], cwd: String, environment: [String: String], captureStderr: Bool,
    deadline: @autoclosure () -> Date, cancel: Cancellation, take: (ArraySlice<UInt8>) -> Bool
  ) -> (status: Int32, timedOut: Bool, toldToStop: Bool, stoppedEarly: Bool) {
    guard let (pid, fd) = ChildProcessGroup.spawn(
      executable: executable, arguments: arguments, environment: environment, cwd: cwd, captureStderr: captureStderr)
    else { return (127, false, false, false) }
    if !cancel.adopt(pid) { kill(-pid, SIGTERM) }

    let deadline = deadline()
    let terminationGrace = ChildProcessGroup.terminationGrace
    var graceElapsed = false
    var stoppedEarly = false
    var timedOut = false
    var drainUntil: Date?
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
        graceElapsed = true
        break
      }
      var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&poller, 1, 50)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      if ready < 0 { break }
      let n = read(fd, &chunk, chunk.count)
      if n < 0, errno == EINTR || errno == EAGAIN { continue }
      if n <= 0 { break }
      if !take(chunk[0..<n]) {
        stoppedEarly = true
        kill(-pid, SIGTERM)
        break
      }
    }
    close(fd)
    // Detach before reaping so a late cancel cannot signal a reused pid.
    _ = cancel.adopt(nil)
    let status = ChildProcessGroup.stop(pid, wasAsked: drainUntil != nil || stoppedEarly, termElapsed: graceElapsed)
    return (status ?? 143, timedOut, drainUntil != nil, stoppedEarly)
  }
}
