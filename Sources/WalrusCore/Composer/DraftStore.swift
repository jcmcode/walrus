import Foundation

/// Unsent composer text, kept in `drafts.json` beside `state.json` so a half-written
/// prompt survives a quit, a crash and the relaunch after an update.
///
/// It is its own file rather than a field of `state.json`: a draft changes on every
/// keystroke, and rewriting the whole thread index that often would be wasteful. Writes
/// are debounced and happen off the caller's thread. A thread's attachment tray is kept
/// beside its text, as descriptors of files that live elsewhere (the user's own files, or
/// copies staged under `Paths.attachmentsDir`). One whose file can't be found is kept (its
/// volume may come back) and shown as unavailable until the user removes it.
///
/// It also holds the outbox: prompts the composer handed to a session host that has not yet
/// said it queued them (see `addSubmission`).
package final class DraftStore: @unchecked Sendable {
  /// A draft longer than this is saved truncated: a pasted log should not make every
  /// later keystroke rewrite megabytes.
  package static let maxDraftBytes = 256 * 1024
  /// More drafts than this can only come from a damaged or hostile file.
  package static let maxDrafts = 500
  /// A larger file is not one this store wrote; it is not read into memory. Every write
  /// stays within it (see `fileContents`), so it is also what a draft holding returned
  /// prompts can grow to before it can no longer be saved whole.
  package static let maxFileBytes = 64 * 1024 * 1024

  private let url: URL?
  private let delay: TimeInterval
  /// `maxFileBytes`, smaller in tests.
  private let fileLimit: Int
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
    /// Each thread's composer tray, written with every save.
    var trays: [UUID: [Attachment]] = [:]
    /// The thread whose draft took each id in `returned`. While one is outstanding, that
    /// draft and tray are kept whole and never evicted. Absent for ids from older files.
    var returnedThreads: [String: UUID] = [:]
    /// Submissions sent to a session host whose acceptance hasn't been seen, oldest first.
    /// Each is the only copy of its prompt: the composer was cleared when it was sent.
    var outbox: [Submission] = []
    /// Submissions this window put back in a draft itself (the host never confirmed them),
    /// newest last. The host may still return one later, under the same id: it is skipped.
    var restored: [String] = []

    /// Threads holding returned prompts whose receipts are outstanding, or kept whole.
    var protected: Set<UUID> {
      uncapped.union(returned.compactMap { returnedThreads[$0] })
    }
  }
  /// Ids in `extras.returned` that no write has put on disk yet (the write failed).
  private var unsaved: Set<String> = []
  /// More attachments than this in one tray can only come from a damaged file.
  package static let maxTrayAttachments = 1000
  /// More receipts than this in a file can only be damage. Nothing this store writes is
  /// cut to it: a receipt is dropped only once the host confirms it.
  package static let maxReturnReceipts = 4096
  /// How many put-back submission ids are remembered. A host returns a prompt within the
  /// life of its queue, long before this many more sends fail.
  package static let maxRestored = 1024
  /// More outbox entries than this can only be damage: each is one send in flight.
  package static let maxOutbox = 256

  /// A prompt the composer sent to a session host, kept until the host says it queued it.
  /// `id` names its bubble there, and any return of it.
  package struct Submission: Equatable, Sendable {
    package var id: String
    package var thread: UUID
    package var text: String
    package var attachments: [Attachment]
    package init(id: String, thread: UUID, text: String, attachments: [Attachment]) {
      self.id = id
      self.thread = thread
      self.text = text
      self.attachments = attachments
    }
  }

  /// A nil `url` keeps everything in memory (isolated runs must not touch the disk).
  package init(url: URL?, delay: TimeInterval = 0.5, maxFileBytes: Int = DraftStore.maxFileBytes) {
    self.url = url
    self.delay = delay
    fileLimit = maxFileBytes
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
    guard let data = Self.readable(url, limit: fileLimit) else { return [:] }
    let drafts = Self.decode(data)
    guard let threads else { return drafts }
    return drafts.filter { threads.contains($0.key) }
  }

  /// The saved attachment trays of threads that still exist (all of them for a nil
  /// `threads`, as for `load`). An attachment whose file is missing is kept: it may be on a
  /// volume that isn't mounted yet. The composer shows it as unavailable (`isAvailable`)
  /// and won't send it. Outbox entries of deleted threads go too. What this returns is what
  /// the next write keeps.
  package func loadAttachments(keeping threads: Set<UUID>?) -> [UUID: [Attachment]] {
    lock.withLock {
      var next = loaded()
      next.trays = next.trays.filter { threads?.contains($0.key) ?? true }
      if let threads { next.outbox.removeAll { !threads.contains($0.thread) } }
      extras = next
      return next.trays
    }
  }

  /// Whether an attachment's file is there to send: a regular file at its path. Blocks on
  /// the file system (a stalled network mount for its whole timeout): never call it on the
  /// main thread; the app asks `probeAvailable`.
  package static func isAvailable(_ attachment: Attachment) -> Bool { isRegularFile(attachment.path) }

  /// Whether each attachment's file is there, checked off the caller's thread. Nil when the
  /// answer didn't come within `timeout` or the calling task was cancelled: it returns
  /// then at once and the check is left to finish on its own. A path already being checked
  /// isn't checked twice; the caller shares that check's answer, so a stalled mount ties up
  /// one thread per path, not one per redraw or retry.
  package static func probeAvailable(
    _ attachments: [Attachment], timeout: Duration = .seconds(3)
  ) async -> [Bool]? {
    let paths = attachments.map(\.path)
    guard !paths.isEmpty else { return [] }
    let once = ProbeAnswer()
    let results = ProbeResults(count: paths.count)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (done: CheckedContinuation<[Bool]?, Never>) in
        once.install(done)
        for (i, path) in paths.enumerated() {
          probes.check(path) { found in
            if let all = results.set(i, found) { once.resume(all) }
          }
        }
        let c = timeout.components
        let nanos = c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { once.resume(nil) }
      }
    } onCancel: {
      once.resume(nil)
    }
  }

  private static let probes = PathProbes()

  /// One running check per path, with everyone waiting on it.
  private final class PathProbes: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [String: [@Sendable (Bool) -> Void]] = [:]

    func check(_ path: String, _ done: @escaping @Sendable (Bool) -> Void) {
      let start: Bool = lock.withLock {
        if waiting[path] != nil {
          waiting[path]?.append(done)
          return false
        }
        waiting[path] = [done]
        return true
      }
      guard start else { return }
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        let found = DraftStore.isRegularFile(path)
        let waiters = lock.withLock { waiting.removeValue(forKey: path) ?? [] }
        for waiter in waiters { waiter(found) }
      }
    }
  }

  /// Collects one answer per path; hands back the whole list once the last one is in.
  private final class ProbeResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool?]
    private var left: Int

    init(count: Int) {
      values = Array(repeating: nil, count: count)
      left = count
    }

    func set(_ i: Int, _ found: Bool) -> [Bool]? {
      lock.withLock {
        guard values[i] == nil else { return nil }
        values[i] = found
        left -= 1
        return left == 0 ? values.map { $0 ?? false } : nil
      }
    }
  }

  /// Resumes its continuation exactly once, whichever answer comes first; one that comes
  /// before the continuation is installed (a cancelled task) is kept for it.
  private final class ProbeAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[Bool]?, Never>?
    private var answer: [Bool]??
    private var finished = false

    func install(_ c: CheckedContinuation<[Bool]?, Never>) {
      let early: [Bool]?? = lock.withLock {
        if let answer { finished = true; return answer }
        continuation = c
        return nil
      }
      if let early { c.resume(returning: early) }
    }

    func resume(_ value: [Bool]?) {
      let c: CheckedContinuation<[Bool]?, Never>? = lock.withLock {
        guard !finished, answer == nil else { return nil }
        guard let continuation else {
          answer = .some(value)
          return nil
        }
        finished = true
        self.continuation = nil
        return continuation
      }
      c?.resume(returning: value)
    }
  }

  private static func isRegularFile(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
  }

  /// Schedule a write carrying `trays` as every thread's attachment tray, beside the
  /// newest drafts.
  package func saveAttachments(_ trays: [UUID: [Attachment]]) {
    lock.withLock {
      var next = loaded()
      guard next.trays != trays else { return }
      next.trays = trays
      extras = next
      guard let url else { return }
      // No draft handed over yet this run: the file's own drafts go out unchanged.
      pending = pending ?? submitted ?? Self.readable(url, limit: fileLimit).map(Self.decode) ?? [:]
      guard !scheduled else { return }
      scheduled = true
      queue.asyncAfter(deadline: .now() + delay) { [self] in writePending() }
    }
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

  /// Whether the returned prompt `id` is already in a draft (saved, or about to be), or is
  /// a submission this window already put back itself.
  package func hasTakenReturn(_ id: String) -> Bool {
    lock.withLock {
      let e = loaded()
      return e.returned.contains(id) || e.restored.contains(id)
    }
  }

  /// Every returned-prompt id recorded as taken and not yet confirmed.
  package var returnReceipts: Set<String> { lock.withLock { Set(loaded().returned) } }

  /// Those of `ids` that are on disk with the draft holding them, in full: a fresh `load`
  /// would return all of that draft's text and tray. Only these may be acknowledged to the
  /// session host, which then drops its copy of the text.
  package func savedReturns(among ids: [String]) -> [String] {
    lock.withLock {
      let e = loaded()
      let taken = Set(e.returned).union(e.restored)
      return ids.filter { taken.contains($0) && !unsaved.contains($0) }
    }
  }

  /// Record that `thread`'s draft in `drafts` (and its tray, `tray`) now holds the
  /// returned prompts `ids`, and write all of it to the one file before returning. Call it before the new draft is shown
  /// or handed to `save`, so no write can carry the text without the ids.
  ///
  /// True when the file now holds that draft whole, with every id: a crash then finds
  /// both (a repeat from the host is skipped). False when the write failed or would not
  /// keep the whole text. The ids are still remembered for this run and go out with the
  /// next write that succeeds, but they must not be acknowledged yet.
  ///
  /// An id still in the outbox is a submission this window puts back itself (the host never
  /// said it queued it): it leaves the outbox and is remembered as `restored` instead of as
  /// a receipt, since no host will confirm it but one may still return it.
  @discardableResult
  package func takeReturns(_ ids: [String], thread: UUID, into drafts: [UUID: String],
    tray: [Attachment]? = nil) -> Bool {
    let extras = lock.withLock { () -> Extras in
      submitted = drafts
      var next = loaded()
      next.trays[thread] = tray.flatMap { $0.isEmpty ? nil : $0 }
      let own = ids.filter { id in next.outbox.contains { $0.id == id } }
      let ids = ids.filter { !own.contains($0) }
      next.outbox.removeAll { own.contains($0.id) }
      next.restored = Array((next.restored.filter { !own.contains($0) } + own).suffix(Self.maxRestored))
      next.returned = next.returned.filter { !ids.contains($0) } + ids
      for id in ids { next.returnedThreads[id] = thread }
      next.uncapped.insert(thread)
      self.extras = next
      unsaved.formUnion(ids)
      unsaved.formUnion(own)
      // This write replaces whatever was waiting; a timer already set finds nothing to do.
      pending = nil
      return next
    }
    guard url != nil else {
      lock.withLock { unsaved.subtract(ids) }
      return true
    }
    // Behind any write already running, so an older one can't land after this.
    return queue.sync { write(drafts, extras, checking: (thread, ids)) }
  }

  // MARK: Outbox

  /// Record `submission` before the composer lets go of it, together with `drafts` (the
  /// drafts with that thread's composer already cleared) and its thread's tray emptied,
  /// and write all of it before returning. A crash from here on finds the prompt in the
  /// outbox, and never in both the outbox and the draft. False, with nothing recorded,
  /// when the write failed or would not fit: the caller then sends without an outbox.
  package func addSubmission(_ submission: Submission, clearing drafts: [UUID: String]) -> Bool {
    // The outbox, the cleared draft and the emptied tray are published in one step: a
    // debounced write due meanwhile must never carry the entry beside the typed text.
    let (before, extras) = lock.withLock { () -> (Extras, Extras) in
      let before = loaded()
      var next = before
      next.outbox.removeAll { $0.id == submission.id }
      next.outbox.append(submission)
      next.trays[submission.thread] = nil
      self.extras = next
      submitted = drafts
      if pending != nil { pending = drafts }
      return (before, next)
    }
    guard url != nil else { return true }
    let ok = queue.sync { () -> Bool in
      // Written only if the file reads it back whole, attachments and all.
      let data = Self.fileContents(drafts, extras, limit: fileLimit).data
      guard data.count <= fileLimit, Self.decodeOutbox(data).contains(submission) else { return false }
      return write(drafts, extras, checking: nil)
    }
    if !ok {
      // The caller sends without an outbox and clears the composer itself.
      lock.withLock {
        var next = loaded()
        next.outbox.removeAll { $0.id == submission.id }
        next.trays[submission.thread] = before.trays[submission.thread]
        self.extras = next
      }
    }
    return ok
  }

  /// Submissions sent to a session host and not yet confirmed, oldest first.
  package var submissions: [Submission] { lock.withLock { loaded().outbox } }

  /// The host queued these (or their thread is gone): they no longer need keeping. The
  /// file loses them with the next write, which this schedules.
  package func confirmSubmissions(_ ids: [String]) {
    lock.withLock {
      var next = loaded()
      let before = next.outbox.count
      next.outbox.removeAll { ids.contains($0.id) }
      guard next.outbox.count != before else { return }
      extras = next
      guard let url else { return }
      pending = pending ?? submitted ?? Self.readable(url, limit: fileLimit).map(Self.decode) ?? [:]
      guard !scheduled else { return }
      scheduled = true
      queue.asyncAfter(deadline: .now() + delay) { [self] in writePending() }
    }
  }

  /// The session host has heard that `ids` were saved and will not send them again, so
  /// they need not be kept. The file loses them with its next write.
  package func confirmReturns(_ ids: [String]) {
    lock.withLock {
      var next = loaded()
      next.returned.removeAll { ids.contains($0) }
      for id in ids { next.returnedThreads[id] = nil }
      extras = next
      unsaved.subtract(ids)
    }
  }

  /// Call with `lock` held.
  private func loaded() -> Extras {
    if let extras { return extras }
    var read = Extras()
    if let url, let data = Self.readable(url, limit: fileLimit) {
      read.returned = Self.decodeReturns(data)
      read.uncapped = Self.decodeUncapped(data)
      read.trays = Self.decodeTrays(data)
      read.returnedThreads = Self.decodeReturnedThreads(data).filter { read.returned.contains($0.key) }
      read.outbox = Self.decodeOutbox(data)
      read.restored = Self.decodeRestored(data)
    }
    extras = read
    return read
  }

  private static func readable(_ url: URL, limit: Int) -> Data? {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    guard let size, size <= limit else { return nil }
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
      next.uncapped = next.uncapped.filter {
        (pending[$0]?.utf8.count ?? 0) > Self.maxDraftBytes || (next.trays[$0]?.count ?? 0) > Self.maxTrayAttachments
      }
      self.extras = next
      return (pending, next)
    }
    guard let drafts else { return }
    write(drafts, extras, checking: nil)
  }

  /// On `queue`. Whether the file was written and, for `checking`, holds that thread's
  /// draft and tray whole with every one of the ids, read back the way `load` reads it.
  /// What is written always fits every limit `load` applies (`fileContents`), even when
  /// the check fails: the other drafts still go out.
  @discardableResult
  private func write(_ drafts: [UUID: String], _ extras: Extras, checking: (thread: UUID, ids: [String])? = nil) -> Bool {
    guard let url else { return true }
    let (data, receipts) = Self.fileContents(drafts, extras, limit: fileLimit)
    var whole = true
    if let (thread, ids) = checking {
      let onDisk = Set(Self.decodeReturns(data)), restored = Set(Self.decodeRestored(data))
      whole = data.count <= fileLimit
        && Self.decode(data)[thread] == drafts[thread].flatMap({ $0.isEmpty ? nil : $0 })
        && Self.decodeTrays(data)[thread] == extras.trays[thread].flatMap({ $0.isEmpty ? nil : $0 })
        && ids.allSatisfy { (receipts.contains($0) && onDisk.contains($0)) || restored.contains($0) }
    }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
    } catch {
      NSLog("walrus: could not save drafts: %@", error.localizedDescription)
      return false
    }
    // A receipt is on disk only beside its whole draft; one left out (its draft no longer
    // fits) is not saved, whatever an earlier write held.
    lock.withLock {
      unsaved = unsaved.subtracting(receipts).union(Set(extras.returned).subtracting(receipts))
        .subtracting(extras.restored)
      // Not read back whole: none of these may be acknowledged on the strength of this write.
      if let checking, !whole { unsaved.formUnion(checking.ids) }
    }
    return whole
  }

  /// The file for `drafts` and `extras`, and the receipts it holds. It fits `limit` and
  /// every other limit `load` applies, so nothing written is thrown away on load. Drafts
  /// and trays holding returned prompts (`Extras.protected`) are written whole, ahead of
  /// the count limits; to fit the size limit, other drafts and trays go first, largest
  /// first. Only if returned prompts alone are too large does the largest of those threads
  /// lose its protection: its draft is then cut like any other and its receipts left out,
  /// so it is never acknowledged (the session host keeps the text).
  package static func fileContents(_ drafts: [UUID: String], returned: [String], returnedThreads: [String: UUID],
    uncapped: Set<UUID>, trays: [UUID: [Attachment]], limit: Int = maxFileBytes) -> (data: Data, receipts: Set<String>) {
    var extras = Extras()
    extras.returned = returned
    extras.returnedThreads = returnedThreads
    extras.uncapped = uncapped
    extras.trays = trays
    return fileContents(drafts, extras, limit: limit)
  }

  private static func fileContents(_ drafts: [UUID: String], _ extras: Extras, limit: Int) -> (data: Data, receipts: Set<String>) {
    var drafts = drafts, trays = extras.trays
    var protected = extras.protected
    // Only the newest receipts survive a load; an older one would be ignored there.
    var receipts = Array(extras.returned.suffix(maxReturnReceipts))
    func demoteLargest() {
      guard let biggest = protected.max(by: { a, b in
        (drafts[a]?.utf8.count ?? 0, a.uuidString) < (drafts[b]?.utf8.count ?? 0, b.uuidString)
      }) else { return }
      protected.remove(biggest)
      receipts.removeAll { extras.returnedThreads[$0] == biggest }
    }
    while true {
      let data = encode(drafts, returned: receipts, uncapped: protected, trays: trays,
        returnedThreads: extras.returnedThreads, outbox: extras.outbox, restored: extras.restored)
      guard data.count > limit else { return (data, Set(receipts)) }
      // Returned prompts alone too large: no other draft is shed for nothing.
      let ownDrafts = drafts.filter { protected.contains($0.key) }, ownTrays = trays.filter { protected.contains($0.key) }
      if !protected.isEmpty, ownDrafts.count < drafts.count || ownTrays.count < trays.count,
        encode(ownDrafts, returned: receipts, uncapped: protected, trays: ownTrays,
          returnedThreads: extras.returnedThreads, outbox: extras.outbox, restored: extras.restored).count > limit {
        demoteLargest()
        continue
      }
      var excess = data.count - limit
      // Other drafts and trays, largest first, until their estimated size covers the excess.
      var others: [(size: Int, thread: UUID, tray: Bool)] = []
      for (id, text) in drafts where !protected.contains(id) {
        others.append((min(text.utf8.count, maxDraftBytes) + 64, id, false))
      }
      for (id, tray) in trays where !protected.contains(id) {
        others.append((tray.reduce(64) { $0 + $1.path.utf8.count + $1.name.utf8.count + 128 }, id, true))
      }
      if !others.isEmpty {
        for o in others.sorted(by: { ($0.size, $0.thread.uuidString) > ($1.size, $1.thread.uuidString) }) {
          guard excess > 0 else { break }
          if o.tray { trays[o.thread] = nil } else { drafts[o.thread] = nil }
          excess -= o.size
        }
        continue
      }
      // Only returned prompts are left, and they don't fit.
      guard !protected.isEmpty else { return (data, Set(receipts)) }
      demoteLargest()
    }
  }

  // MARK: Format

  /// `{"version": 1, "drafts": {"<thread uuid>": "text"}, "returned": ["<prompt id>"],
  /// "uncapped": ["<thread uuid>"], "attachments": {"<thread uuid>": [{"id", "kind",
  /// "path", "name", "mimeType"}]}, "outbox": [{"id", "thread", "text", "attachments"}],
  /// "restoredSubmissions": ["<submission id>"]}`. All but the drafts are left out when
  /// empty; builds from before them ignore the keys.
  package static func encode(_ drafts: [UUID: String], returned: [String] = [], uncapped: Set<UUID> = [],
    trays: [UUID: [Attachment]] = [:], returnedThreads: [String: UUID] = [:],
    outbox: [Submission] = [], restored: [String] = []) -> Data {
    var out: [String: String] = [:]
    for (id, text) in bounded(drafts, uncapped: uncapped) { out[id.uuidString] = text }
    var object: [String: Any] = ["version": 1, "drafts": out]
    if !returned.isEmpty { object["returned"] = returned }
    // A tray-only return is kept whole too: the marker goes with a draft or a tray.
    let whole = uncapped.filter { out[$0.uuidString] != nil || !(trays[$0] ?? []).isEmpty }.map(\.uuidString).sorted()
    if !whole.isEmpty { object["uncapped"] = whole }
    var files: [String: Any] = [:]
    for (id, tray) in boundedTrays(trays, whole: uncapped) {
      files[id.uuidString] = tray.map(attachmentEntry)
    }
    if !files.isEmpty { object["attachments"] = files }
    if !outbox.isEmpty {
      object["outbox"] = outbox.map { s -> [String: Any] in
        ["id": s.id, "thread": s.thread.uuidString, "text": s.text, "attachments": s.attachments.map(attachmentEntry)]
      }
    }
    if !restored.isEmpty { object["restoredSubmissions"] = restored }
    var owners: [String: String] = [:]
    for id in returned { if let thread = returnedThreads[id] { owners[id] = thread.uuidString } }
    if !owners.isEmpty { object["returnedThreads"] = owners }
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
  }

  private static func attachmentEntry(_ a: Attachment) -> [String: Any] {
    var entry: [String: Any] = ["id": a.id, "kind": a.kind.rawValue, "path": a.path, "name": a.name]
    if let mime = a.mimeType { entry["mimeType"] = mime }
    return entry
  }

  /// One saved attachment, or nil for an entry of the wrong shape (a relative path is not
  /// a staged file).
  private static func attachment(_ entry: Any) -> Attachment? {
    guard let e = entry as? [String: Any], let kind = (e["kind"] as? String).flatMap(Attachment.Kind.init),
      let path = e["path"] as? String, path.hasPrefix("/")
    else { return nil }
    return Attachment(id: e["id"] as? String ?? UUID().uuidString, kind: kind, path: path,
      name: e["name"] as? String, mimeType: e["mimeType"] as? String)
  }

  /// The outbox in a saved file. Never fails, like `decode`: an entry of the wrong shape
  /// is skipped on its own.
  package static func decodeOutbox(_ data: Data) -> [Submission] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["outbox"] as? [Any]
    else { return [] }
    let entries = saved.compactMap { value -> Submission? in
      guard let e = value as? [String: Any], let id = e["id"] as? String, !id.isEmpty,
        let thread = (e["thread"] as? String).flatMap(UUID.init(uuidString:)), let text = e["text"] as? String
      else { return nil }
      // Never cut: an entry is the only copy of its prompt (`maxOutbox` bounds how many).
      let files = (e["attachments"] as? [Any] ?? []).compactMap(attachment)
      return Submission(id: id, thread: thread, text: text, attachments: files)
    }
    return Array(entries.suffix(maxOutbox))
  }

  /// The put-back submission ids in a saved file. Never fails, like `decode`.
  package static func decodeRestored(_ data: Data) -> [String] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["restoredSubmissions"] as? [Any]
    else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxRestored))
  }

  /// The attachment trays in a saved file, whether or not their files still exist. Never
  /// fails, like `decode`: an entry of the wrong shape is skipped on its own.
  package static func decodeTrays(_ data: Data) -> [UUID: [Attachment]] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["attachments"] as? [String: Any]
    else { return [:] }
    var trays: [UUID: [Attachment]] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let entries = value as? [Any] else { continue }
      let tray = entries.compactMap(attachment)
      if !tray.isEmpty { trays[id] = tray }
    }
    return boundedTrays(trays, whole: decodeUncapped(data))
  }

  /// No more trays than drafts, and no more than `maxTrayAttachments` in one, except that
  /// the trays of `whole` threads (holding returned prompts) come first and are never cut.
  private static func boundedTrays(_ trays: [UUID: [Attachment]], whole: Set<UUID> = []) -> [UUID: [Attachment]] {
    var out: [UUID: [Attachment]] = [:]
    let ids = trays.keys.sorted { (whole.contains($0) ? 0 : 1, $0.uuidString) < (whole.contains($1) ? 0 : 1, $1.uuidString) }
    for id in ids {
      guard out.count < maxDrafts else { break }
      guard let tray = trays[id], !tray.isEmpty else { continue }
      out[id] = whole.contains(id) ? tray : Array(tray.prefix(maxTrayAttachments))
    }
    return out
  }

  /// Which thread took each returned prompt, as saved. Never fails, like `decode`.
  package static func decodeReturnedThreads(_ data: Data) -> [String: UUID] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let saved = object["returnedThreads"] as? [String: Any]
    else { return [:] }
    var out: [String: UUID] = [:]
    for (id, value) in saved.prefix(maxReturnReceipts) {
      if let thread = (value as? String).flatMap(UUID.init(uuidString:)) { out[id] = thread }
    }
    return out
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
