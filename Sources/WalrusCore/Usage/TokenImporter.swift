import Foundation

/// Brings the ledger up to date with the agents' logs. Only what was added since the last run
/// is read, so after the first import (gigabytes, for a heavy user) a run takes well under a
/// second.
package struct TokenImporter: Sendable {
  package struct Result: Equatable, Sendable {
    /// Compressed Codex logs that couldn't be read because `zstd` isn't installed.
    package var needZstd = 0
    /// Logs that couldn't be read this time. They are tried again on the next run.
    package var failed = 0
    package init() {}
  }

  var home: URL
  package var zstd: String?
  /// Few enough to leave the machine responsive during the first import.
  var workers = 4

  package init(home: URL = URL(fileURLWithPath: Paths.home), zstd: String? = TokenImporter.findZstd()) {
    self.home = home
    self.zstd = zstd
  }

  private struct Log {
    var agent: String
    /// Stays the same when Codex compresses or archives the log.
    var id: String
    var source: TokenLedger.Source
  }

  package static func findZstd() -> String? {
    let path = (Shell.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    return (path + ["/opt/homebrew/bin", "/usr/local/bin"]).map { $0 + "/zstd" }
      .first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  package func run(_ ledger: TokenLedger, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) throws -> Result {
    let known = try ledger.sources()
    var result = Result()
    let changed = logs().filter { log in
      let old = known[log.id]
      if let old, old.path == log.source.path, old.size == log.source.size, old.modified == log.source.modified { return false }
      if log.source.path.hasSuffix(".zst"), zstd == nil {
        // Already counted if it was read to the end before Codex compressed it.
        if old.map({ $0.offset < $0.size }) ?? true { result.needZstd += 1 }
        return false
      }
      return true
    }
    guard !changed.isEmpty else { return result }

    let lock = NSLock()
    var next = 0, done = 0, failed = 0
    DispatchQueue.concurrentPerform(iterations: min(workers, changed.count)) { _ in
      while let log = lock.withLock({ () -> Log? in
        guard next < changed.count else { return nil }
        next += 1
        return changed[next - 1]
      }) {
        var ok = true
        autoreleasepool {
          do { try read(log, known[log.id], into: ledger) } catch { ok = false }
        }
        let count = lock.withLock { () -> Int in
          done += 1
          if !ok { failed += 1 }
          return done
        }
        if count % 25 == 0 || count == changed.count { progress(count, changed.count) }
      }
    }
    result.failed = failed
    return result
  }

  // MARK: Finding logs

  private func logs() -> [Log] {
    var found: [String: Log] = [:]
    func add(_ agent: String, _ folder: String, _ id: (URL) -> String?) {
      let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
      let files = FileManager.default.enumerator(at: home.appendingPathComponent(folder), includingPropertiesForKeys: keys)
      while let url = files?.nextObject() as? URL {
        guard let id = id(url), let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
        var size = v.fileSize ?? 0, modified = v.contentModificationDate ?? .distantPast
        if agent == "agy", let wal = try? URL(fileURLWithPath: url.path + "-wal").resourceValues(forKeys: Set(keys)) {
          size += wal.fileSize ?? 0
          modified = max(modified, wal.contentModificationDate ?? modified)
        }
        let log = Log(
          agent: agent, id: "\(agent):\(id)",
          source: .init(path: url.path, size: size, modified: modified.timeIntervalSince1970))
        // While Codex compresses a log both copies exist; the plain one can still grow.
        if let other = found[log.id], !other.source.path.hasSuffix(".zst") { continue }
        found[log.id] = log
      }
    }
    add("claude", ".claude/projects") { $0.pathExtension == "jsonl" ? $0.path : nil }
    for folder in [".codex/sessions", ".codex/archived_sessions"] {
      add("codex", folder) { url in
        let name = url.lastPathComponent
        for end in [".jsonl", ".jsonl.zst"] where name.hasPrefix("rollout-") && name.hasSuffix(end) {
          return String(name.dropLast(end.count))
        }
        return nil
      }
    }
    add("agy", ".gemini/antigravity-cli/conversations") { $0.pathExtension == "db" ? $0.path : nil }
    // Newest first, so recent days fill in before old ones.
    return found.values.sorted { ($0.source.modified, $0.id) > ($1.source.modified, $1.id) }
  }

  // MARK: Reading

  private func read(_ log: Log, _ old: TokenLedger.Source?, into ledger: TokenLedger) throws {
    var source = log.source
    var events: [TokenEvent] = []
    var retracted: Set<String> = []
    let fileID = (try? FileManager.default.attributesOfItem(atPath: source.path)[.systemFileNumber] as? NSNumber)?.intValue
    if log.agent == "agy" {
      events = try TokenLogs.antigravity(source.path)
      source.offset = source.size
    } else {
      let compressed = source.path.hasSuffix(".zst")
      // Carry on where the last run stopped, unless the file was replaced. Reading
      // a log again from the start is harmless.
      if !compressed, let old, old.state.fileID == fileID, !old.path.hasSuffix(".zst"), old.offset <= source.size {
        source.offset = old.offset
        source.state = old.state
      }
      let session = String(log.id.dropFirst("codex:".count))
      let agent = log.agent
      var state = source.state
      state.fileID = fileID
      let read = try lines(of: source.path, from: source.offset, compressed: compressed) { line in
        let e = agent == "claude" ? TokenLogs.claude(line, &state) : TokenLogs.codex(line, session: session, &state, retracted: &retracted)
        if let e { events.append(e) }
      }
      source.state = state
      source.offset = compressed ? source.size : source.offset + read
    }
    events.removeAll { retracted.contains($0.key) }
    try ledger.save(events, retracted: retracted, agent: log.agent, id: log.id, source: source)
  }

  private struct Unreadable: Error {}

  /// Calls `body` with each complete line and returns how many bytes they took. An agent may be
  /// halfway through writing the last one, which is left for next time.
  private func lines(of path: String, from offset: Int, compressed: Bool, _ body: (UnsafeRawBufferPointer) -> Void) throws -> Int {
    var process: Process?
    let file: UnsafeMutablePointer<FILE>
    if compressed {
      guard let zstd else { throw Unreadable() }
      let p = Process(), pipe = Pipe()
      p.executableURL = URL(fileURLWithPath: zstd)
      p.arguments = ["-dcq", "--", path]
      p.standardInput = FileHandle.nullDevice
      p.standardError = FileHandle.nullDevice
      p.standardOutput = pipe
      try p.run()
      process = p
      // The copy is then the only read end, so closing it early stops zstd instead of hanging it.
      let fd = dup(pipe.fileHandleForReading.fileDescriptor)
      try? pipe.fileHandleForReading.close()
      guard fd >= 0, let f = fdopen(fd, "r") else {
        if fd >= 0 { close(fd) }
        p.terminate()
        p.waitUntilExit()
        throw Unreadable()
      }
      file = f
    } else {
      guard let f = fopen(path, "r") else { throw Unreadable() }
      file = f
      guard fseeko(f, off_t(offset), SEEK_SET) == 0 else {
        fclose(f)
        throw Unreadable()
      }
    }
    var buffer: UnsafeMutablePointer<CChar>?
    var capacity = 0, total = 0
    while true {
      let n = getline(&buffer, &capacity, file)
      guard n > 0, let buffer else { break }
      let ended = buffer[n - 1] == 10
      // A compressed log is finished, so its last line is whole even without a newline.
      guard ended || compressed else { break }
      total += n
      autoreleasepool { body(UnsafeRawBufferPointer(start: buffer, count: ended ? n - 1 : n)) }
    }
    free(buffer)
    let broken = ferror(file) != 0
    fclose(file)
    if let process {
      process.waitUntilExit()
      if process.terminationStatus != 0 { throw Unreadable() }
    }
    if broken { throw Unreadable() }
    return total
  }
}
