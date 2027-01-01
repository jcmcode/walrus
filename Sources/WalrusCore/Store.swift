import Foundation

/// Cache transcripts separately in threads/<id>.json for immediate display on reopen.
public struct AppState: Codable, Sendable {
  public var projects: [Project] = []
  public var threads: [ThreadInfo] = []
  public var lastAgent: String?
  /// Mirror the active layout for older builds. Migrate only when workspaces is missing.
  public var workspace: WorkspaceLayout?
  /// One layout per project, keyed by project id (see `ProjectSpaces`).
  public var workspaces: [String: WorkspaceLayout]?
  public var activeProject: UUID?
  /// Brain rambles (all projects). Older states omit it.
  public var rambles: [Ramble]?

  public init() {}

  private enum CodingKeys: String, CodingKey {
    case projects, threads, lastAgent, workspace, workspaces, activeProject, rambles
  }

  /// Log and isolate unreadable records. Only missing identity prevents project or thread recovery.
  /// ProjectSpaces rebuilds unreadable layouts from empty ones.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    projects = c.lossyArray(Project.self, forKey: .projects, in: "state", decoder: decoder) ?? []
    threads = c.lossyArray(ThreadInfo.self, forKey: .threads, in: "state", decoder: decoder) ?? []
    lastAgent = c.lenient(String.self, forKey: .lastAgent, in: "state", decoder: decoder)
    // Dropped (not reset) when unreadable: nil is what makes the migration from `workspaces` work.
    workspace = c.lenient(WorkspaceLayout.self, forKey: .workspace, in: "state", decoder: decoder)
    activeProject = c.lenient(UUID.self, forKey: .activeProject, in: "state", decoder: decoder)
    rambles = c.lossyArray(Ramble.self, forKey: .rambles, in: "state", decoder: decoder)
    if let saved = c.lenient([String: LenientLayout].self, forKey: .workspaces, in: "state", decoder: decoder) {
      workspaces = saved.mapValues { $0.layout ?? WorkspaceLayout() }
      for (key, layout) in saved where layout.layout == nil {
        DecodeLosses.note("state.workspaces[\(key)]", layout.error, in: decoder)
      }
    }
  }

  /// A layout whose failure is kept for the caller to log, instead of failing its dictionary.
  private struct LenientLayout: Decodable {
    let layout: WorkspaceLayout?
    let error: Error?
    init(from decoder: Decoder) throws {
      do {
        layout = try WorkspaceLayout(from: decoder)
        error = nil
      } catch {
        layout = nil
        self.error = error
      }
    }
  }
}

extension ThreadInfo {
  /// A damaged helper flag also reads as true. Cleanup needs the run's own ID or a
  /// flagged entry in the directory Walrus reserved for Status.
  package func isStatusHelper(in directory: URL, trackedID: UUID? = nil) -> Bool {
    isStatusAgent == true && (id == trackedID || URL(fileURLWithPath: cwd).standardizedFileURL.path
      == directory.standardizedFileURL.path)
  }
}

/// Check ownership against the original index so removing duplicates can't imply sole ownership.
package struct StatusHelperCleanup {
  package let sharedIDs: Set<UUID>

  package init(_ threads: [ThreadInfo]) {
    var seen: Set<UUID> = []
    var shared: Set<UUID> = []
    for thread in threads where !seen.insert(thread.id).inserted { shared.insert(thread.id) }
    sharedIDs = shared
  }

  package func removalIndex(
    of thread: ThreadInfo, in threads: [ThreadInfo], directory: URL, trackedID: UUID?
  ) -> Int? {
    guard thread.isStatusHelper(in: directory, trackedID: sharedIDs.contains(thread.id) ? nil : trackedID)
    else { return nil }
    return threads.firstIndex(of: thread)
  }
}

public final class Store: @unchecked Sendable {
  public let stateURL: URL
  public let threadsDir: URL
  private let queue = DispatchQueue(label: "walrus.store")
  private let lock = NSCondition()
  private let writeTranscript: (Data, URL) throws -> Void
  private var pending: [URL: (id: UUID, write: () -> Void)] = [:]
  /// Number requests per thread. A coalesced write's disk result covers all versions it supersedes.
  private var transcriptVersions: [UUID: Int] = [:]
  private var transcriptWritten: [UUID: (version: Int, ok: Bool)] = [:]
  private var transcriptCosts: [UUID: TimeInterval] = [:]

  public convenience init(stateURL: URL = Paths.stateFile, threadsDir: URL = Paths.threadsDir) {
    self.init(stateURL: stateURL, threadsDir: threadsDir) { try PrivateFile.write($0, to: $1) }
  }

  package init(stateURL: URL, threadsDir: URL, writeTranscript: @escaping (Data, URL) throws -> Void) {
    self.stateURL = stateURL
    self.threadsDir = threadsDir
    self.writeTranscript = writeTranscript
  }

  /// Missing or undecodable indexes return empty unreadable state. Lossy reads are incomplete even
  /// when readable. Account for this before pruning or saving.
  package struct Loaded {
    package var state: AppState
    package var readable: Bool
    package var lossy: Bool
    /// Safe to prune other files against, or to merge into and save back.
    package var isComplete: Bool { readable && !lossy }
  }

  public func load() -> AppState { loadReportingLoss().state }

  /// Back up incomplete launch reads as .bad-<stamp> before any save.
  package func loadReportingLoss() -> Loaded {
    guard FileManager.default.fileExists(atPath: stateURL.path) else {
      return Loaded(state: AppState(), readable: false, lossy: false)
    }
    guard let (state, losses) = decodeState() else {
      // Never silently lose the index: keep the unreadable file aside.
      keepAside(reason: "unreadable")
      return Loaded(state: AppState(), readable: false, lossy: false)
    }
    // The next save rewrites the file without what was dropped, so keep the original.
    if losses > 0 { keepAside(reason: "dropped \(losses) unreadable value(s)") }
    return Loaded(state: state, readable: true, lossy: losses > 0)
  }

  private func decodeState() -> (AppState, losses: Int)? {
    guard let data = try? Data(contentsOf: stateURL) else { return nil }
    let collector = DecodeLosses.Collector()
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = Self.decoder.dateDecodingStrategy
    decoder.userInfo[DecodeLosses.collectorKey] = collector
    do { return (try decoder.decode(AppState.self, from: data), collector.count) } catch {
      NSLog("walrus: state.json unreadable: %@", error.localizedDescription)
      return nil
    }
  }

  /// Require a complete index so decoding losses can't be mistaken for deletions.
  package func loadIfReadable() -> AppState? {
    guard let (state, losses) = decodeState(), losses == 0 else { return nil }
    return state
  }

  /// Never merge into empty state on read failure. Back up lossy input before allowing a merge.
  package func loadMergeable() -> AppState? {
    guard let (state, losses) = decodeState() else { return nil }
    if losses > 0 { keepAside(reason: "dropped \(losses) unreadable value(s) before a merge") }
    return state
  }

  private func keepAside(reason: String) {
    let stamp = Int(Date().timeIntervalSince1970)
    let backup = stateURL.appendingPathExtension("bad-\(stamp)")
    do {
      try PrivateFile.copy(from: stateURL.path, to: backup)
      NSLog("walrus: state.json %@; original kept as %@", reason, backup.lastPathComponent)
    } catch {
      NSLog("walrus: state.json %@; could not create %@", reason, backup.lastPathComponent)
    }
  }

  private func readState(using decoder: JSONDecoder) -> AppState? {
    guard let data = try? Data(contentsOf: stateURL) else { return nil }
    return try? decoder.decode(AppState.self, from: data)
  }

  /// Only start git when a restart could find this launch. A newer state save can
  /// supersede the launch's save and end up behind our read on the disk queue.
  package func withSavedRambleLaunch<Value>(
    _ launchID: UUID, task key: String, in rambleID: UUID, branch: String, project: Project,
    perform: () -> Value
  ) -> Value? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = Self.decoder.dateDecodingStrategy
    decoder.userInfo[Ramble.preserveLaunchStatus] = true
    for _ in 0..<50 {
      let saved = queue.sync { () -> Bool? in
        let state = readState(using: decoder)
        // A newer write is queued behind this read. Check again after it gets its turn.
        guard lock.withLock({ pending[stateURL] == nil }) else { return nil }
        guard let state, state.projects.contains(where: { $0.id == project.id && $0.path == project.path }),
          let board = state.rambles?.first(where: { $0.id == rambleID }), board.projectID == project.id,
          let task = board.task(key), task.status == .launching, task.threadID == nil
        else { return false }
        return task.worktreeLaunchID == launchID && task.branch == branch
      }
      // Git can take seconds. Let the store continue saving while it runs.
      if let saved { return saved ? perform() : nil }
    }
    return nil
  }

  public func saveConfig(_ config: WalrusConfig) {
    queue.async { try? config.save() }
  }

  public func save(_ state: AppState) {
    let url = stateURL
    enqueue(at: url) {
      try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      if let data = try? Self.encoder.encode(state) { try? PrivateFile.write(data, to: url) }
    }
  }

  /// `thread` as a reload of the index gives it (dates lose their fractions). Nil if it can't be
  /// encoded.
  package static func savedForm(_ thread: ThreadInfo) -> ThreadInfo? {
    (try? encoder.encode(thread)).flatMap { try? decoder.decode(ThreadInfo.self, from: $0) }
  }

  public func loadTranscript(_ thread: UUID) -> [ChatItem] {
    (try? loadTranscriptIfPresent(thread)) ?? []
  }

  /// Status must distinguish unreadable conversations from absent caches before marking activity
  /// covered.
  package func loadTranscriptIfPresent(_ thread: UUID) throws -> [ChatItem]? {
    do {
      let data = try Data(contentsOf: transcriptURL(thread))
      return try TranscriptRows.decode(data, with: Self.decoder)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  public func saveTranscript(_ thread: UUID, _ items: [ChatItem]) {
    let url = transcriptURL(thread)
    let dir = threadsDir
    lock.withLock {
      transcriptVersions[thread, default: 0] += 1
      let version = transcriptVersions[thread]!
      enqueueLocked(at: url) { [self] in
        var ok = false
        let started = ContinuousClock.now
        do {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          try writeTranscript(TranscriptRows.encode(items, with: Self.encoder), url)
          ok = true
        } catch {
          NSLog("walrus: could not save transcript: %@", error.localizedDescription)
        }
        let cost = (ContinuousClock.now - started) / .seconds(1)
        lock.withLock {
          transcriptCosts[thread] = cost
          transcriptWritten[thread] = (version, ok)
          lock.broadcast()
        }
      }
    }
  }

  /// The version of the newest transcript save asked for `thread` (0 for none).
  package func transcriptVersion(_ thread: UUID) -> Int {
    lock.withLock { transcriptVersions[thread] ?? 0 }
  }

  /// Seconds the last write took, encoding included (0 before the first).
  package func transcriptSaveCost(_ thread: UUID) -> TimeInterval {
    lock.withLock { transcriptCosts[thread] ?? 0 }
  }

  /// Wait off-main for this version or newer to reach disk. flush can miss a replacement queued
  /// behind it. One deadline covers stalls and repeated replacements.
  package func waitForTranscript(_ thread: UUID, version: Int, timeout: TimeInterval = 5) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    return lock.withLock {
      guard version > 0, (transcriptVersions[thread] ?? 0) >= version else { return false }
      while (transcriptWritten[thread]?.version ?? 0) < version {
        guard Date() < deadline, lock.wait(until: deadline) else { return false }
      }
      return transcriptWritten[thread]?.ok == true
    }
  }

  /// Check after flush. Keep the other copy or receipt until removal is durable. Nil means no write
  /// ran in this process.
  package func transcriptSaved(_ thread: UUID) -> Bool? {
    lock.withLock { transcriptWritten[thread]?.ok }
  }

  /// Only a missing path means there is no cache. Status must keep permission and other
  /// filesystem errors distinct so it can't mark an inaccessible conversation as reviewed.
  public func transcriptModified(_ thread: UUID) throws -> Date? {
    var metadata = stat()
    guard stat(transcriptURL(thread).path, &metadata) == 0 else {
      let code = errno
      if code == ENOENT { return nil }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    let modified = metadata.st_mtimespec
    return Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1_000_000_000)
  }

  public func deleteTranscript(_ thread: UUID) {
    let url = transcriptURL(thread)
    enqueue(at: url) { try? FileManager.default.removeItem(at: url) }
  }

  public func saveNotifications(_ feed: NotificationFeed, to url: URL) {
    enqueue(at: url) { feed.save(to: url) }
  }

  /// Coalesce per file in submission order as streaming and navigation supersede snapshots.
  private func enqueue(at url: URL, write: @escaping () -> Void) {
    lock.withLock { enqueueLocked(at: url, write: write) }
  }

  /// Transcript versions must be assigned under the same lock that orders the writes.
  private func enqueueLocked(at url: URL, write: @escaping () -> Void) {
    let id = UUID()
    pending[url] = (id, write)
    queue.async { [self] in
      let latest = lock.withLock { () -> (() -> Void)? in
        guard pending[url]?.id == id else { return nil }
        return pending.removeValue(forKey: url)?.write
      }
      latest?()
    }
  }

  /// Block until pending writes finish (call on quit).
  public func flush() { queue.sync {} }

  private func transcriptURL(_ id: UUID) -> URL {
    threadsDir.appendingPathComponent("\(id.uuidString).json")
  }

  static let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    return e
  }()
  static let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
  }()
}
