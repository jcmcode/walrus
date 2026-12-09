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
  /// What the file holds beside the drafts. Nil until first needed, then read once.
  private var extras: Extras?
  private struct Extras {
    /// Ids of returned prompts already merged into a draft (see `takeReturns`), oldest
    /// first. One stays until the session host confirms it heard of the save
    /// (`confirmReturns`): until then the host may send that prompt again.
    var returned: [String] = []
    /// Threads whose draft took returned prompts. Their text is the only copy of prompts
    /// the user wrote, so it is saved whole, past `maxDraftBytes`.
    var uncapped: Set<UUID> = []
  }
  /// Ids in `extras.returned` that no write has put on disk yet (the write failed).
  private var unsaved: Set<String> = []
  /// More receipts than this in a file can only be damage. Nothing this store writes is
  /// cut to it: a receipt is dropped only once the host confirms it.
  package static let maxReturnReceipts = 4096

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

  /// Whether the returned prompt `id` is already in a draft (saved, or about to be).
  package func hasTakenReturn(_ id: String) -> Bool {
    lock.withLock { loaded().returned.contains(id) }
  }

  /// Those of `ids` that are on disk with the draft holding them, in full. Only these may
  /// be acknowledged to the session host, which then drops its copy of the text.
  package func savedReturns(among ids: [String]) -> [String] {
    lock.withLock {
      let taken = Set(loaded().returned)
      return ids.filter { taken.contains($0) && !unsaved.contains($0) }
    }
  }

  /// Record that `thread`'s draft in `drafts` now holds the returned prompts `ids`, and
  /// write both to the one file before returning. Call it before the new draft is shown
  /// or handed to `save`, so no write can carry the text without the ids.
  ///
  /// True when the file now holds that draft whole, with every id: a crash then finds
  /// both (a repeat from the host is skipped). False when the write failed or would not
  /// keep the whole text. The ids are still remembered for this run and go out with the
  /// next write that succeeds, but they must not be acknowledged yet.
  @discardableResult
  package func takeReturns(_ ids: [String], thread: UUID, into drafts: [UUID: String]) -> Bool {
    let extras = lock.withLock { () -> Extras in
      submitted = drafts
      var next = loaded()
      next.returned = next.returned.filter { !ids.contains($0) } + ids
      next.uncapped.insert(thread)
      self.extras = next
      unsaved.formUnion(ids)
      // This write replaces whatever was waiting; a timer already set finds nothing to do.
      pending = nil
      return next
    }
    guard url != nil else {
      lock.withLock { unsaved.subtract(ids) }
      return true
    }
    // Behind any write already running, so an older one can't land after this.
    return queue.sync { write(drafts, extras, checking: thread) }
  }

  /// The session host has heard that `ids` were saved and will not send them again, so
  /// they need not be kept. The file loses them with its next write.
  package func confirmReturns(_ ids: [String]) {
    lock.withLock {
      var next = loaded()
      next.returned.removeAll { ids.contains($0) }
      extras = next
      unsaved.subtract(ids)
    }
  }

  /// Call with `lock` held.
  private func loaded() -> Extras {
    if let extras { return extras }
    var read = Extras()
    if let url, let data = Self.readable(url) {
      read.returned = Self.decodeReturns(data)
      read.uncapped = Self.decodeUncapped(data)
    }
    extras = read
    return read
  }

  private static func readable(_ url: URL) -> Data? {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    guard let size, size <= maxFileBytes else { return nil }
    return try? Data(contentsOf: url)
  }

  private func writePending() {
    let (drafts, extras) = lock.withLock { () -> ([UUID: String]?, Extras) in
      scheduled = false
      defer { pending = nil }
      guard let pending else { return (nil, Extras()) }
      // Every write carries the receipts, or a later keystroke's save would drop them.
      // A draft that is back under the limit no longer needs its exemption.
      var next = loaded()
      next.uncapped = next.uncapped.filter { (pending[$0]?.utf8.count ?? 0) > Self.maxDraftBytes }
      self.extras = next
      return (pending, next)
    }
    guard let drafts else { return }
    write(drafts, extras, checking: nil)
  }

  /// On `queue`. Whether the file was written, and (for `thread`) holds its draft whole.
  @discardableResult
  private func write(_ drafts: [UUID: String], _ extras: Extras, checking thread: UUID?) -> Bool {
    guard let url else { return true }
    let data = Self.encode(drafts, returned: extras.returned, uncapped: extras.uncapped)
    if let thread {
      // Read back what a relaunch would: the count limit or an encoding failure must not
      // pass for a save.
      guard Self.decode(data)[thread] == drafts[thread].flatMap({ $0.isEmpty ? nil : $0 }),
        Set(Self.decodeReturns(data)).isSuperset(of: extras.returned)
      else { return false }
    }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
    } catch {
      NSLog("walrus: could not save drafts: %@", error.localizedDescription)
      return false
    }
    lock.withLock { unsaved.subtract(extras.returned) }
    return true
  }

  // MARK: Format

  /// `{"version": 1, "drafts": {"<thread uuid>": "text"}, "returned": ["<prompt id>"],
  /// "uncapped": ["<thread uuid>"]}`. `returned` and `uncapped` are left out when empty;
  /// builds from before them ignore the keys.
  package static func encode(_ drafts: [UUID: String], returned: [String] = [], uncapped: Set<UUID> = []) -> Data {
    var out: [String: String] = [:]
    for (id, text) in bounded(drafts, uncapped: uncapped) { out[id.uuidString] = text }
    var object: [String: Any] = ["version": 1, "drafts": out]
    if !returned.isEmpty { object["returned"] = returned }
    let whole = uncapped.filter { out[$0.uuidString] != nil }.map(\.uuidString).sorted()
    if !whole.isEmpty { object["uncapped"] = whole }
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
  }

  /// The threads whose draft a saved file keeps whole. Never fails, like `decode`.
  package static func decodeUncapped(_ data: Data) -> Set<UUID> {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["uncapped"] as? [Any]
    else { return [] }
    return Set(saved.prefix(maxDrafts).compactMap { ($0 as? String).flatMap(UUID.init(uuidString:)) })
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
    // The file's size limit still bounds a draft it says to keep whole.
    return bounded(drafts, uncapped: decodeUncapped(data))
  }

  /// Drops empty drafts, truncates oversized ones and limits how many there are. A draft
  /// in `uncapped` holds returned prompts: it is kept first and never cut.
  package static func bounded(_ drafts: [UUID: String], uncapped: Set<UUID> = []) -> [UUID: String] {
    var out: [UUID: String] = [:]
    // Sorted so the limit keeps the same drafts on every save.
    let ids = drafts.count > maxDrafts
      ? drafts.keys.sorted { (uncapped.contains($0) ? 0 : 1, $0.uuidString) < (uncapped.contains($1) ? 0 : 1, $1.uuidString) }
      : Array(drafts.keys)
    for id in ids {
      guard out.count < maxDrafts else { break }
      guard let text = drafts[id], !text.isEmpty else { continue }
      out[id] = uncapped.contains(id) ? text : truncated(text)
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
