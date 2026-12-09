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
      "--untracked", regex ? "-E" : "-F",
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
    // 128 is git's "fatal", here: not a repository. 127: no git at all. 1 only means no match.
    if r.status == 128 || r.status == 127, !cancel.isCancelled, !r.results.timedOut {
      r = run(grepArguments(query: query, regex: regex), cwd: cwd, limit: limit, timeout: timeout, cancel: cancel)
    }
    if r.results.hits.isEmpty, !r.results.timedOut, r.status > 1, !cancel.isCancelled {
      r.results.error = regex ? "Invalid pattern" : "Search failed"
    }
    return r.results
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

  /// Run one search command, reading hits as they arrive. Blocks: call off the main thread.
  static func run(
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

    let timedOut = Flag()
    let watchdog = DispatchWorkItem {
      timedOut.set()
      if p.isRunning { p.terminate() }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
    defer { watchdog.cancel() }

    var results = Results()
    var buffer: [UInt8] = []
    var total = 0
    let handle = out.fileHandleForReading
    var stoppedEarly = false
    while true {
      // Blocks until output or EOF. The watchdog or a cancel ends the process, which closes the pipe.
      let chunk = handle.availableData
      if chunk.isEmpty { break }
      total += chunk.count
      buffer.append(contentsOf: chunk)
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
      if p.isRunning { p.terminate() }
      results.truncated = true
    } else if !buffer.isEmpty {
      results.hits.append(contentsOf: parse(buffer, complete: true, limit: limit + 1 - results.hits.count).hits)
    }
    try? handle.close()
    p.waitUntilExit()
    if results.hits.count > limit {
      results.hits.removeLast(results.hits.count - limit)
      results.truncated = true
    }
    results.timedOut = timedOut.isSet && !stoppedEarly
    return (results, stoppedEarly ? 0 : p.terminationStatus)
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }
}
