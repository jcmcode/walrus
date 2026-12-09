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
    timeout: TimeInterval = 10, cancel: Cancellation = Cancellation()
  ) -> Results {
    guard let query = normalized(query), limit > 0 else { return Results() }
    var r = run(gitArguments(query: query, regex: regex), cwd: cwd, limit: limit, timeout: timeout, cancel: cancel)
    // 1 only means no match. Anything else is a failure, and only one kind of failure may
    // fall back to plain grep: the folder not being a repository at all. Plain grep knows no
    // .gitignore, so falling back inside a repository would list matches from `.env`.
    if r.status > 1, !cancel.isCancelled, !r.results.timedOut, !isRepository(cwd) {
      r = run(grepArguments(query: query, regex: regex), cwd: cwd, limit: limit, timeout: timeout, cancel: cancel)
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
  /// broken config, a timeout) also counts as a repository.
  package static func isRepository(_ cwd: String) -> Bool {
    var folder = URL(fileURLWithPath: cwd).standardizedFileURL
    while true {
      var st = stat()
      if lstat(folder.appendingPathComponent(".git").path, &st) == 0 { return true }
      let parent = folder.deletingLastPathComponent()
      if parent.path == folder.path { break }
      folder = parent
    }
    // No marker, but git can be pointed at a repository in other ways (GIT_DIR, a bare one).
    guard let git = Shell.which("git") else { return false }
    var env = Shell.environment
    // The message is matched below, so it must not arrive translated.
    env["LC_ALL"] = "C"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    let r = Shell.capture(git, ["rev-parse", "--git-dir"], env: env, cwd: cwd, timeout: 5)
    return !(r.status == 128 && r.stderr.contains("not a git repository"))
  }

  /// Lets a cancelled task stop a process that is started later on another thread.
  package final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    package init() {}

    package var isCancelled: Bool { lock.withLock { cancelled } }

    package func cancel() {
      let p = lock.withLock { () -> Process? in
        cancelled = true
        return process
      }
      if let p, p.isRunning { p.terminate() }
    }

    /// False when already cancelled: don't start.
    func adopt(_ p: Process?) -> Bool {
      lock.withLock {
        process = p
        return !cancelled
      }
    }
  }

  /// How long a search process gets to exit after SIGTERM before it is killed, and how long
  /// its exit is waited for after that.
  static let terminationGrace: TimeInterval = 0.5

  /// Run one search command, reading hits as they arrive. Blocks, but never for much longer
  /// than `timeout`: call off the main thread.
  ///
  /// Nothing here waits on the process without a deadline. A cancel or the timeout sends
  /// SIGTERM, then SIGKILL after `terminationGrace`; the pipe is polled, never read blind, so
  /// a `git` wrapper whose child kept the pipe open after the wrapper died can't hold it.
  package static func run(
    _ argv: [String], cwd: String, limit: Int, timeout: TimeInterval, cancel: Cancellation = Cancellation()
  ) -> (results: Results, status: Int32) {
    guard let first = argv.first, let exe = Shell.which(first) else { return (Results(), 127) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = Array(argv.dropFirst())
    p.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var env = Shell.environment
    // A read-only search must never take a lock an agent's commit is waiting for.
    env["GIT_OPTIONAL_LOCKS"] = "0"
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (Results(), 127) }
    // Adopted once running, so a cancel can always terminate it; one that came first stops it here.
    if !cancel.adopt(p) { p.terminate() }
    defer { _ = cancel.adopt(nil) }

    var results = Results()
    var buffer: [UInt8] = []
    var total = 0
    let handle = out.fileHandleForReading
    let fd = handle.fileDescriptor
    let deadline = Date().addingTimeInterval(timeout)
    var timedOut = false
    var stoppedEarly = false
    /// Set once the process was told to stop: reading ends here even if the pipe stays open.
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
        if drainUntil != nil, p.isRunning { p.terminate() }
      }
      if let drainUntil, Date() >= drainUntil { break }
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
      if p.isRunning { p.terminate() }
    } else if !buffer.isEmpty, drainUntil == nil {
      results.hits.append(contentsOf: parse(buffer, complete: true, limit: limit + 1 - results.hits.count).hits)
    }
    try? handle.close()
    let exited = stop(p, wasAsked: drainUntil != nil || stoppedEarly)
    if results.hits.count > limit {
      results.hits.removeLast(results.hits.count - limit)
      results.truncated = true
    }
    results.timedOut = timedOut && !stoppedEarly
    // A process that wouldn't even die to SIGKILL in time has no status to read.
    return (results, stoppedEarly ? 0 : exited ? p.terminationStatus : 143)
  }

  /// End `p` and wait for it, within bounds: a process that finished on its own gets a
  /// moment to be reaped, anything else SIGTERM, then SIGKILL. False if it is somehow still
  /// there afterwards; it is then left to be reaped whenever it does exit.
  private static func stop(_ p: Process, wasAsked: Bool) -> Bool {
    func exits(within seconds: TimeInterval) -> Bool {
      let until = Date().addingTimeInterval(seconds)
      while p.isRunning {
        if Date() >= until { return false }
        usleep(5_000)
      }
      return true
    }
    // Its output ended, so it is exiting; only told to stop if it isn't.
    if !wasAsked, exits(within: terminationGrace) { return true }
    if p.isRunning { p.terminate() }
    if exits(within: terminationGrace) { return true }
    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    return exits(within: 2)
  }
}
