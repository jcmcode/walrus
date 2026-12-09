import Foundation

/// Unsent composer text, kept in `drafts.json` beside `state.json` so a half-written
/// prompt survives a quit, a crash and the relaunch after an update.
///
/// It is its own file rather than a field of `state.json`: a draft changes on every
/// keystroke, and rewriting the whole thread index that often would be wasteful. Writes
/// are debounced and happen off the caller's thread. Only text is kept: attachments
/// point at staged files with their own lifetime.
package final class DraftStore: @unchecked Sendable {
  /// A draft longer than this is saved truncated: a pasted log should not make every
  /// later keystroke rewrite megabytes.
  package static let maxDraftBytes = 256 * 1024
  /// More drafts than this can only come from a damaged or hostile file.
  package static let maxDrafts = 500
  /// A larger file is not one this store wrote; it is not read into memory.
  package static let maxFileBytes = 16 * 1024 * 1024

  private let url: URL?
  private let delay: TimeInterval
  private let queue = DispatchQueue(label: "walrus.drafts", qos: .utility)
  private let lock = NSLock()
  private var pending: [UUID: String]?
  private var scheduled = false
  private var submitted: [UUID: String]?
  /// Ids of returned prompts already merged into a draft (see `takeReturns`), oldest
  /// first. Nil until first needed, then read from the file once.
  private var applied: [String]?
  /// Receipts older than this many are forgotten: the session host stops resending a
  /// return as soon as it hears of the save, long before so many newer ones exist.
  package static let maxReturnReceipts = 256

  /// A nil `url` keeps everything in memory (isolated runs must not touch the disk).
  package init(url: URL?, delay: TimeInterval = 0.5) {
    self.url = url
    self.delay = delay
  }

  /// What was last handed to `save`, written or not (nil before the first save).
  package var latest: [UUID: String]? { lock.withLock { submitted } }

  /// The saved drafts of threads that still exist. Anything unreadable is an empty store.
  ///
  /// Pass nil when the thread index itself could not be read: nothing is pruned then,
  /// since "no threads" would otherwise drop every draft and the next save would write
  /// that over the file.
  package func load(keeping threads: Set<UUID>?) -> [UUID: String] {
    guard let url else { return [:] }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    guard let size, size <= Self.maxFileBytes, let data = try? Data(contentsOf: url) else { return [:] }
    let drafts = Self.decode(data)
    guard let threads else { return drafts }
    return drafts.filter { threads.contains($0.key) }
  }

  /// Keep the drafts file aside as `drafts.json.bad-<stamp>`, the way `Store.load()` keeps
  /// an unreadable index: the drafts belong to the threads that index listed.
  @discardableResult
  package func keepBadCopy(stamp: Int = Int(Date().timeIntervalSince1970)) -> URL? {
    guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
    let backup = url.appendingPathExtension("bad-\(stamp)")
    do {
      try FileManager.default.copyItem(at: url, to: backup)
      return backup
    } catch {
      return nil
    }
  }

  /// Schedule a write of `drafts`. Calls inside the debounce window collapse into one
  /// write of the newest value.
  package func save(_ drafts: [UUID: String]) {
    lock.withLock {
      submitted = drafts
      guard url != nil else { return }
      pending = drafts
      guard !scheduled else { return }
      scheduled = true
      queue.asyncAfter(deadline: .now() + delay) { [self] in writePending() }
    }
  }

  /// Write anything still waiting, and return once it is on disk (call on quit).
  package func flush() { queue.sync { writePending() } }

  // MARK: Returned prompts

  /// Whether the returned prompt `id` is already in a saved draft.
  package func hasTakenReturn(_ id: String) -> Bool {
    lock.withLock { receipts().contains(id) }
  }

  /// Record that `drafts` now holds the returned prompts `ids`, and return only once both
  /// are on disk, in the one file: the session host is told a return was saved right after
  /// this, and stops keeping it. Written together, a crash leaves either neither (the host
  /// sends the prompt again) or both (the repeat is skipped), never a second copy or none.
  package func takeReturns(_ ids: [String], into drafts: [UUID: String]) {
    lock.withLock {
      submitted = drafts
      applied = Array((receipts().filter { !ids.contains($0) } + ids).suffix(Self.maxReturnReceipts))
      if url != nil { pending = drafts }
    }
    flush()
  }

  /// Call with `lock` held.
  private func receipts() -> [String] {
    if let applied { return applied }
    var read: [String] = []
    if let url, let data = Self.readable(url) { read = Self.decodeReturns(data) }
    applied = read
    return read
  }

  private static func readable(_ url: URL) -> Data? {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    guard let size, size <= maxFileBytes else { return nil }
    return try? Data(contentsOf: url)
  }

  private func writePending() {
    let (drafts, taken) = lock.withLock { () -> ([UUID: String]?, [String]) in
      scheduled = false
      defer { pending = nil }
      // Every write carries the receipts, or a later keystroke's save would drop them.
      return (pending, pending == nil ? [] : receipts())
    }
    guard let drafts, let url else { return }
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Self.encode(drafts, returned: taken).write(to: url, options: .atomic)
  }

  // MARK: Format

  /// `{"version": 1, "drafts": {"<thread uuid>": "text"}, "returned": ["<prompt id>"]}`.
  /// `returned` is left out when empty; builds from before it ignore the key.
  package static func encode(_ drafts: [UUID: String], returned: [String] = []) -> Data {
    var out: [String: String] = [:]
    for (id, text) in bounded(drafts) { out[id.uuidString] = text }
    var object: [String: Any] = ["version": 1, "drafts": out]
    if !returned.isEmpty { object["returned"] = Array(returned.suffix(maxReturnReceipts)) }
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
  }

  /// The returned-prompt receipts in a saved file. Never fails, like `decode`.
  package static func decodeReturns(_ data: Data) -> [String] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["returned"] as? [Any]
    else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxReturnReceipts))
  }

  /// Never fails: a garbled file, or entries of the wrong shape, are skipped.
  package static func decode(_ data: Data) -> [UUID: String] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["drafts"] as? [String: Any]
    else { return [:] }
    var drafts: [UUID: String] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let text = value as? String else { continue }
      drafts[id] = text
    }
    return bounded(drafts)
  }

  /// Drops empty drafts, truncates oversized ones and limits how many there are.
  package static func bounded(_ drafts: [UUID: String]) -> [UUID: String] {
    var out: [UUID: String] = [:]
    // Sorted so the limit keeps the same drafts on every save.
    let ids = drafts.count > maxDrafts ? drafts.keys.sorted { $0.uuidString < $1.uuidString } : Array(drafts.keys)
    for id in ids {
      guard out.count < maxDrafts else { break }
      guard let text = drafts[id], !text.isEmpty else { continue }
      out[id] = truncated(text)
    }
    return out
  }

  private static func truncated(_ text: String) -> String {
    guard text.utf8.count > maxDraftBytes else { return text }
    // `prefix` on the character view never splits a character; the byte count of a
    // prefix only grows, so shrink until it fits.
    var cut = String(text.prefix(maxDraftBytes))
    while cut.utf8.count > maxDraftBytes { cut.removeLast(max(1, cut.count / 16)) }
    return cut
  }
}
