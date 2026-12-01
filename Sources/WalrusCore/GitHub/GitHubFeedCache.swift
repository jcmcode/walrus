import Foundation

/// On-disk copy of each project's last successful GitHub poll, so the feed isn't empty after
/// relaunch. One file per project: `<dir>/<projectUUID>.json` with items + fetchedAt.
/// Error state is never persisted.
public final class GitHubFeedCache: @unchecked Sendable {
  public let dir: URL
  private let queue = DispatchQueue(label: "walrus.github-cache")

  public init(dir: URL = Paths.supportDir.appendingPathComponent("github")) {
    self.dir = dir
  }

  private struct Entry: Codable {
    var fetchedAt: Date
    var items: [GitHubItem]
  }

  /// Cached feed for a project, or nil when missing/unreadable. Blocking (small file read).
  public func load(_ project: UUID) -> GitHubFeed? {
    guard let data = try? Data(contentsOf: url(project)),
      let e = try? Self.decoder.decode(Entry.self, from: data)
    else { return nil }
    return GitHubFeed(items: e.items, fetchedAt: e.fetchedAt)
  }

  /// Cached feeds for these projects (missing ones omitted).
  public func loadAll(_ projects: [UUID]) -> [UUID: GitHubFeed] {
    var out: [UUID: GitHubFeed] = [:]
    for id in projects { if let f = load(id) { out[id] = f } }
    return out
  }

  /// Persist a successful fetch. Asynchronous, atomic write; feeds without `fetchedAt` are skipped.
  public func save(_ project: UUID, _ feed: GitHubFeed) {
    guard let fetchedAt = feed.fetchedAt else { return }
    let entry = Entry(fetchedAt: fetchedAt, items: feed.items)
    let url = url(project)
    let dir = dir
    queue.async {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      if let data = try? Self.encoder.encode(entry) { try? data.write(to: url, options: .atomic) }
    }
  }

  public func delete(_ project: UUID) {
    let url = url(project)
    queue.async { try? FileManager.default.removeItem(at: url) }
  }

  /// Block until pending writes finish.
  public func flush() { queue.sync {} }

  private func url(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }

  // ISO 8601 with fractional seconds, so cached items compare equal to freshly parsed ones
  // (gh sometimes emits fractions). Decoding accepts either form.
  static let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .custom { date, enc in
      var c = enc.singleValueContainer()
      try c.encode(isoFractional().string(from: date))
    }
    return e
  }()
  static let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .custom { dec in
      let c = try dec.singleValueContainer()
      let s = try c.decode(String.self)
      if let date = GitHubFetchImpl.date(s) { return date }
      throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad date \(s)")
    }
    return d
  }()

  private static func isoFractional() -> ISO8601DateFormatter {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }
}
