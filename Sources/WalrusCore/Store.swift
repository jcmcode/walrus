import Foundation

/// Persistent app state: projects + thread index in state.json, and a per-thread
/// transcript cache in threads/<id>.json for instant display on reopen.
public struct AppState: Codable, Sendable {
  public var projects: [Project] = []
  public var threads: [ThreadInfo] = []
  public var lastAgent: String?
  /// Pre-spaces single layout. Still written (the active project's layout) for older builds;
  /// read only to migrate when `workspaces` is missing.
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

  /// One unreadable project, thread, ramble or layout is dropped (and logged) rather than
  /// failing the file, which `Store.load()` would answer by starting empty. A project or
  /// thread missing its identity fields is the only thing that can't be repaired. A layout
  /// that can't be read comes back as a fresh empty one, since `ProjectSpaces` rebuilds it.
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

/// Take ownership decisions from the original index. Removing one duplicate during a sweep
/// must never make its shared transcript or session appear to belong to the next record.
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
  /// Numbers each thread's transcript saves in the order they were asked for, and the
  /// newest one written (with whether it reached the disk). A coalesced save writes the
  /// newest version, which then stands for every older one.
  private var transcriptVersions: [UUID: Int] = [:]
  private var transcriptWritten: [UUID: (version: Int, ok: Bool)] = [:]

  public convenience init(stateURL: URL = Paths.stateFile, threadsDir: URL = Paths.threadsDir) {
    self.init(stateURL: stateURL, threadsDir: threadsDir) { try $0.write(to: $1, options: .atomic) }
  }

  package init(stateURL: URL, threadsDir: URL, writeTranscript: @escaping (Data, URL) throws -> Void) {
    self.stateURL = stateURL
    self.threadsDir = threadsDir
    self.writeTranscript = writeTranscript
  }

  /// What reading the index found. `readable` is false for a missing or undecodable file (then
  /// `state` is empty); `lossy` is true when the file decoded but something unreadable was
  /// dropped, so anything derived from `state` (a prune, a save) must treat it as incomplete.
  package struct Loaded {
    package var state: AppState
    package var readable: Bool
    package var lossy: Bool
    /// Safe to prune other files against, or to merge into and save back.
    package var isComplete: Bool { readable && !lossy }
  }

  public func load() -> AppState { loadReportingLoss().state }

  /// The one launch entry point. Keeps a `.bad-<stamp>` copy of the file once whenever it
  /// couldn't be read in full, before anything can save over it.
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

  /// The index only if it exists and decodes in full. `load()` falls back to an empty state, and
  /// a lossy read lacks what was dropped; a caller merging into the file must never save either
  /// back over it. (Use `loadReportingLoss` at launch, which also keeps the backup.)
  package func loadIfReadable() -> AppState? {
    guard let (state, losses) = decodeState(), losses == 0 else { return nil }
    return state
  }

  /// Like `loadIfReadable`, but a lossy read is returned too, after keeping a backup of the
  /// file, for a merge that must still go ahead.
  package func loadMergeable() -> AppState? {
    guard let (state, losses) = decodeState() else { return nil }
    if losses > 0 { keepAside(reason: "dropped \(losses) unreadable value(s) before a merge") }
    return state
  }

  private func keepAside(reason: String) {
    let stamp = Int(Date().timeIntervalSince1970)
    let backup = stateURL.appendingPathExtension("bad-\(stamp)")
    try? FileManager.default.copyItem(at: stateURL, to: backup)
    NSLog("walrus: state.json %@; original kept as %@", reason, backup.lastPathComponent)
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
      if let data = try? Self.encoder.encode(state) { try? data.write(to: url, options: .atomic) }
    }
  }

  public func loadTranscript(_ thread: UUID) -> [ChatItem] {
    (try? loadTranscriptIfPresent(thread)) ?? []
  }

  /// A thread may have no cache yet. Status needs to distinguish that from a saved
  /// conversation it couldn't read before it can mark the project's activity covered.
  package func loadTranscriptIfPresent(_ thread: UUID) throws -> [ChatItem]? {
    do {
      let data = try Data(contentsOf: transcriptURL(thread))
      return try Self.decoder.decode([ChatItem].self, from: data)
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
        do {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          try writeTranscript(Self.encoder.encode(items), url)
          ok = true
        } catch {
          NSLog("walrus: could not save transcript: %@", error.localizedDescription)
        }
        lock.withLock {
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

  /// Blocks until a transcript save of `thread` at `version` or newer has run, and says
  /// whether it reached the disk. A plain `flush()` can return while a newer save that
  /// replaced the one a caller depends on still waits behind it. Wait off the main actor.
  /// A single deadline covers both a stalled write and a succession of replacements.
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

  /// Whether the last transcript write for `thread` that ran reached the disk; nil when
  /// none has run in this process. Call after `flush()`. Whatever a removed row's other
  /// copy is (a returned prompt's receipt) is kept until this says the removal is saved.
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

  /// Rapid navigation and streaming can supersede a snapshot before the disk queue
  /// reaches it. Keep the most recent write for each file in submission order.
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
