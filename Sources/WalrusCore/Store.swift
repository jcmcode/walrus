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
}

public final class Store: @unchecked Sendable {
  public let stateURL: URL
  public let threadsDir: URL
  private let queue = DispatchQueue(label: "walrus.store")

  public init(stateURL: URL = Paths.stateFile, threadsDir: URL = Paths.threadsDir) {
    self.stateURL = stateURL
    self.threadsDir = threadsDir
  }

  public func load() -> AppState {
    guard let data = try? Data(contentsOf: stateURL) else { return AppState() }
    do {
      return try Self.decoder.decode(AppState.self, from: data)
    } catch {
      // Never silently lose the index: keep the unreadable file aside.
      let stamp = Int(Date().timeIntervalSince1970)
      let backup = stateURL.appendingPathExtension("bad-\(stamp)")
      try? FileManager.default.copyItem(at: stateURL, to: backup)
      return AppState()
    }
  }

  public func saveConfig(_ config: WalrusConfig) {
    queue.async { try? config.save() }
  }

  public func save(_ state: AppState) {
    let url = stateURL
    queue.async {
      try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      if let data = try? Self.encoder.encode(state) { try? data.write(to: url, options: .atomic) }
    }
  }

  public func loadTranscript(_ thread: UUID) -> [ChatItem] {
    guard let data = try? Data(contentsOf: transcriptURL(thread)) else { return [] }
    return (try? Self.decoder.decode([ChatItem].self, from: data)) ?? []
  }

  public func saveTranscript(_ thread: UUID, _ items: [ChatItem]) {
    let url = transcriptURL(thread)
    let dir = threadsDir
    queue.async {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      if let data = try? Self.encoder.encode(items) { try? data.write(to: url, options: .atomic) }
    }
  }

  public func deleteTranscript(_ thread: UUID) {
    let url = transcriptURL(thread)
    queue.async { try? FileManager.default.removeItem(at: url) }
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
