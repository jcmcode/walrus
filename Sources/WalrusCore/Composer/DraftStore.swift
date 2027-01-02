import Foundation

/// Unsent composer text, in `drafts.json` beside `state.json`, so a half-written prompt survives a
/// quit, crash or update. Its own file, since a draft changes on every keystroke; writes are
/// debounced and off the caller's thread.
///
/// Attachment trays are kept as descriptors of files that live elsewhere. One whose file is missing
/// is kept (its volume may come back) and shown as unavailable. The outbox holds prompts a session
/// host has not yet said it queued (`addSubmission`). New chats' unsent messages are here too, by
/// project, since they have no thread yet (`saveNewChats`).
package final class DraftStore: @unchecked Sendable {
  /// Longer drafts are saved truncated, so a pasted log doesn't make every keystroke rewrite
  /// megabytes.
  package static let maxDraftBytes = 256 * 1024
  /// More drafts than this can only come from a damaged or hostile file.
  package static let maxDrafts = 500
  /// A larger file is not one this store wrote and is not read. Every write stays within it (see
  /// `fileContents`), so it also bounds a draft holding returned prompts.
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
  /// The file's drafts as loaded, for a write that comes before any `save`.
  private var onFile: [UUID: String]?
  /// What the file holds beside the drafts, read once when first needed.
  private var extras: Extras?
  /// The composer already shows this merge. Until it fits on disk, a relaunch needs the
  /// original outbox entries beside the draft and tray from before they were merged.
  private struct Restore {
    var ids: [String] = []
    var before: NewChat
  }
  private struct Extras {
    /// Ids of returned prompts merged into a draft (see `takeReturns`), oldest first, each kept
    /// until the session host confirms it heard of the save (`confirmReturns`): until then it may
    /// send that prompt again.
    var returned: [String] = []
    /// A returned prompt or a draft protected by a separate island send must be saved
    /// whole until it's back under the regular limits.
    var uncapped: Set<UUID> = []
    var trays: [UUID: [Attachment]] = [:]
    /// The thread whose draft took each id in `returned`. While one is outstanding, that draft and
    /// tray are kept whole and never evicted. Absent for ids from older files.
    var returnedThreads: [String: UUID] = [:]
    /// Submissions whose acceptance hasn't been seen, oldest first. Each is the only copy of its
    /// prompt: the composer was cleared when it was sent.
    var outbox: [Submission] = []
    /// Submissions this window put back in a draft itself, newest last. The host may still return
    /// one under the same id: it is skipped.
    var restored: [String] = []
    var restoring: [UUID: Restore] = [:]
    var newChats: [UUID: NewChat] = [:]

    var protected: Set<UUID> {
      uncapped.union(returned.compactMap { returnedThreads[$0] }).union(restoring.keys)
    }

    /// Only the threads whose merges fit trade their outbox entries for restored ids.
    mutating func finishRestores(_ threads: Set<UUID>) {
      guard !threads.isEmpty else { return }
      let finished = Set(threads.flatMap { restoring.removeValue(forKey: $0)?.ids ?? [] })
      let ids = outbox.compactMap { finished.contains($0.id) ? $0.id : nil }
      outbox.removeAll { finished.contains($0.id) }
      restored = Array((restored.filter { !finished.contains($0) } + ids).suffix(maxRestored))
    }
  }
  /// Ids in `extras.returned` that no write has put on disk yet.
  private var unsaved: Set<String> = []
  /// More can only come from a damaged file.
  package static let maxTrayAttachments = 1000
  /// More in a file can only be damage. Nothing written is cut to it: a receipt is dropped only
  /// once the host confirms it.
  package static let maxReturnReceipts = 4096
  /// How many put-back ids are remembered. A host returns a prompt within the life of its queue,
  /// long before this many more sends fail.
  package static let maxRestored = 1024
  /// More can only be damage: each is one send in flight.
  package static let maxOutbox = 256

  /// A prompt sent to a session host, kept until it says it queued it. `id` names its bubble there,
  /// and any return of it.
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

  /// What waits in a project's new chat, before there is a thread to keep it under.
  package struct NewChat: Equatable, Sendable {
    package var text: String
    package var attachments: [Attachment]
    package init(text: String = "", attachments: [Attachment] = []) {
      self.text = text
      self.attachments = attachments
    }
    package var isEmpty: Bool { text.isEmpty && attachments.isEmpty }

    package static func == (lhs: Self, rhs: Self) -> Bool {
      ComposerText.matches(lhs.text, rhs.text) && lhs.attachments == rhs.attachments
    }
  }

  /// A nil `url` keeps everything in memory (isolated runs).
  package init(url: URL?, delay: TimeInterval = 0.5, maxFileBytes: Int = DraftStore.maxFileBytes) {
    self.url = url
    self.delay = delay
    fileLimit = maxFileBytes
  }

  /// Last handed to `save`, written or not.
  package var latest: [UUID: String]? { lock.withLock { submitted } }

  /// The saved drafts of threads that still exist. Pass nil when the thread index couldn't be read:
  /// "no threads" would drop every draft, and the next save would write that.
  package func load(keeping threads: Set<UUID>?) -> [UUID: String] {
    guard let url else { return [:] }
    guard let data = Self.readable(url, limit: fileLimit) else { return [:] }
    let drafts = Self.decode(data).filter { threads?.contains($0.key) ?? true }
    lock.withLock { onFile = drafts }
    return drafts
  }

  /// The trays of threads that still exist (all for nil), missing files included. Outbox entries of
  /// deleted threads go too. What this returns is what the next write keeps.
  package func loadAttachments(keeping threads: Set<UUID>?) -> [UUID: [Attachment]] {
    lock.withLock {
      var next = loaded()
      next.trays = next.trays.filter { threads?.contains($0.key) ?? true }
      if let threads { next.outbox.removeAll { !threads.contains($0.thread) } }
      extras = next
      return next.trays
    }
  }

  /// The unsent new chats of projects that still exist (all for nil, as in `load`), missing files
  /// included. What this returns is what the next write keeps.
  package func loadNewChats(keeping projects: Set<UUID>?) -> [UUID: NewChat] {
    lock.withLock {
      var next = loaded()
      next.newChats = next.newChats.filter { projects?.contains($0.key) ?? true }
      extras = next
      return next.newChats
    }
  }

  /// Whether the file is there to send. Blocks for a stalled mount's whole timeout: never call it
  /// on the main thread; use `probeAvailable`.
  package static func isAvailable(_ attachment: Attachment) -> Bool { isRegularFile(attachment.path) }

  /// Checked off the caller's thread. Nil when no answer came within `timeout` or the task was
  /// cancelled; the check is left to finish. A path already being checked shares that check, so a
  /// stalled mount ties up one thread per path, not one per redraw or retry.
  package static func probeAvailable(
    _ attachments: [Attachment], timeout: Duration = .seconds(3)
  ) async -> [Bool]? {
    await probes.available(attachments, timeout: timeout)
  }

  private static let probes = PathProbes { isRegularFile($0) }

  package final class PathProbes: @unchecked Sendable {
    private let lock = NSLock()
    private let probe: @Sendable (String) -> Bool
    private var waiting: [String: [UUID: @Sendable (Bool) -> Void]] = [:]

    package init(_ probe: @escaping @Sendable (String) -> Bool) { self.probe = probe }

    /// Tests can hold a filesystem call open and count only the callers still waiting.
    package var waiterCount: Int { lock.withLock { waiting.values.reduce(0) { $0 + $1.count } } }

    package func available(_ attachments: [Attachment], timeout: Duration) async -> [Bool]? {
      guard !attachments.isEmpty else { return [] }
      let paths = Dictionary(grouping: attachments.indices, by: { attachments[$0].path })
      let id = UUID(), answer = OneShot<[Bool]?>()
      let results = ProbeResults(count: attachments.count)
      defer {
        // An empty entry still means the filesystem call is in flight. A retry joins
        // that call without retaining a previous caller's results or continuation.
        lock.withLock { for path in paths.keys { waiting[path]?[id] = nil } }
      }
      return await withTaskCancellationHandler {
        for (path, indices) in paths {
          guard !Task.isCancelled else { return nil }
          check(path, id: id) { found in
            for i in indices {
              if let all = results.set(i, found) { answer.resolve(all) }
            }
          }
        }
        let c = timeout.components
        let nanos = c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { [weak answer] in
          answer?.resolve(nil)
        }
        return await answer.value
      } onCancel: {
        answer.resolve(nil)
      }
    }

    private func check(_ path: String, id: UUID, _ done: @escaping @Sendable (Bool) -> Void) {
      let start = lock.withLock {
        let start = waiting[path] == nil
        waiting[path, default: [:]][id] = done
        return start
      }
      guard start else { return }
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        let found = probe(path)
        let waiters = lock.withLock { waiting.removeValue(forKey: path) ?? [:] }
        for waiter in waiters.values { waiter(found) }
      }
    }
  }

  /// Hands back the whole list once the last answer is in.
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

  private static func isRegularFile(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
  }

  /// Schedules a write of `trays` beside the newest drafts.
  package func saveAttachments(_ trays: [UUID: [Attachment]]) {
    lock.withLock {
      var next = loaded()
      guard next.trays != trays else { return }
      next.trays = trays
      extras = next
      scheduleWrite(nil)
    }
  }

  /// Schedules a write of `chats`, by project, beside the newest drafts.
  package func saveNewChats(_ chats: [UUID: NewChat]) {
    let chats = chats.filter { !$0.value.isEmpty }
    lock.withLock {
      var next = loaded()
      guard next.newChats != chats else { return }
      next.newChats = chats
      extras = next
      scheduleWrite(nil)
    }
  }

  /// Keeps the file aside as `drafts.json.bad-<stamp>`, as `Store.load()` does with an unreadable
  /// index: the drafts belong to the threads that index listed.
  @discardableResult
  package func keepBadCopy(stamp: Int = Int(Date().timeIntervalSince1970)) -> URL? {
    guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
    let backup = url.appendingPathExtension("bad-\(stamp)")
    do {
      try PrivateFile.copy(from: url.path, to: backup)
      return backup
    } catch {
      return nil
    }
  }

  /// Calls inside the debounce window collapse into one write of the newest value.
  package func save(_ drafts: [UUID: String]) {
    lock.withLock {
      submitted = drafts
      scheduleWrite(drafts)
    }
  }

  /// Call with `lock` held. Nil carries the drafts already waiting or, with none this run, the
  /// file's own.
  private func scheduleWrite(_ drafts: [UUID: String]?) {
    guard let url else { return }
    if drafts == nil, pending == nil, submitted == nil, onFile == nil {
      onFile = Self.readable(url, limit: fileLimit).map(Self.decode) ?? [:]
    }
    pending = drafts ?? pending ?? submitted ?? onFile
    guard !scheduled else { return }
    scheduled = true
    queue.asyncAfter(deadline: .now() + delay) { [self] in writePending() }
  }

  /// Returns once everything waiting is on disk (call on quit).
  package func flush() { queue.sync { writePending() } }

  // MARK: Returned prompts

  /// The returned prompt `id` is already in a draft (saved, or about to be), or was put back by
  /// this window.
  package func hasTakenReturn(_ id: String) -> Bool {
    lock.withLock {
      let e = loaded()
      return e.returned.contains(id) || e.restored.contains(id) || e.restoring.values.contains { $0.ids.contains(id) }
    }
  }

  /// Taken but not yet confirmed.
  package var returnReceipts: Set<String> { lock.withLock { Set(loaded().returned) } }

  /// Those of `ids` on disk with the draft holding them in full. Only these may be acknowledged to
  /// the session host, which then drops its copy.
  package func savedReturns(among ids: [String]) -> [String] {
    lock.withLock {
      let e = loaded()
      let taken = Set(e.returned).union(e.restored)
      return ids.filter { taken.contains($0) && !unsaved.contains($0) }
    }
  }

  /// Records that `thread`'s draft and `tray` now hold the returned prompts `ids`, and writes it
  /// all to the one file before returning. Call it before the new draft is shown or handed to
  /// `save`, so no write can carry the text without the ids.
  ///
  /// False when the write failed or would not keep the whole text: the ids go out with the next
  /// successful write, but must not be acknowledged yet.
  ///
  /// An id still in the outbox is remembered as `restored` instead of as a receipt, since no host
  /// will confirm it but one may still return it.
  @discardableResult
  package func takeReturns(_ ids: [String], thread: UUID, into drafts: [UUID: String],
    tray: [Attachment]? = nil) -> Bool {
    // An earlier save can finish a pending restore. Stage this one only after it finishes.
    queue.sync { mergeReturns(ids, thread: thread, into: drafts, tray: tray) }
  }

  private func mergeReturns(_ ids: [String], thread: UUID, into drafts: [UUID: String],
    tray: [Attachment]?) -> Bool {
    let extras = lock.withLock { () -> Extras in
      var next = loaded()
      let own = ids.filter { id in next.outbox.contains { $0.id == id } }
      if !own.isEmpty {
        let before = NewChat(text: (submitted ?? onFile)?[thread] ?? "", attachments: next.trays[thread] ?? [])
        next.restoring[thread, default: Restore(before: before)].ids.append(contentsOf: own)
      }
      submitted = drafts
      next.trays[thread] = tray.flatMap { $0.isEmpty ? nil : $0 }
      let ids = ids.filter { !own.contains($0) }
      next.returned = next.returned.filter { !ids.contains($0) } + ids
      for id in ids { next.returnedThreads[id] = thread }
      next.uncapped.insert(thread)
      self.extras = next
      unsaved.formUnion(ids)
      // Replaces whatever was waiting; a timer already set finds nothing to do.
      pending = nil
      return next
    }
    return write(drafts, extras, checking: (thread, ids))
  }

  // MARK: Outbox

  /// Records `submission` before the composer lets go of it, with `drafts` (that composer already
  /// cleared) and its tray emptied, and writes it all before returning: a crash finds the prompt in
  /// the outbox, never in both. On failure the caller keeps the composer intact for a retry.
  package func addSubmission(_ submission: Submission, clearing drafts: [UUID: String]) -> Bool {
    // A due debounce must see either the old draft or the validated entry. In particular
    // it may never write an oversized candidate while the synchronous write is waiting.
    queue.sync { submit(submission, drafts: drafts, preservingComposer: false) }
  }

  /// An island reply has its own field. Its outbox entry must leave this thread's
  /// chat draft and tray intact, even if the file is nearly full.
  package func addSubmission(_ submission: Submission, preserving drafts: [UUID: String]) -> Bool {
    queue.sync { submit(submission, drafts: drafts, preservingComposer: true) }
  }

  private func submit(_ submission: Submission, drafts: [UUID: String], preservingComposer: Bool) -> Bool {
    let change = lock.withLock { () -> (Extras, Extras, [UUID: String]?, [UUID: String]?)? in
      let before = loaded()
      var next = before
      // Decoding keeps at most maxOutbox entries. An older send might still be in
      // flight, so never write an entry that would evict its only copy on recovery.
      guard next.outbox.count < Self.maxOutbox, !next.outbox.contains(where: { $0.id == submission.id }) else { return nil }
      next.outbox.append(submission)
      if !preservingComposer {
        next.trays[submission.thread] = nil
      } else if (drafts[submission.thread]?.utf8.count ?? 0) > Self.maxDraftBytes
        || (next.trays[submission.thread]?.count ?? 0) > Self.maxTrayAttachments {
        // The island is sending a different message. Preserve this draft in full
        // instead of refusing every reply because a long paste would be truncated.
        next.uncapped.insert(submission.thread)
      }
      defer {
        self.extras = next
        submitted = drafts
        pending = nil
      }
      return (before, next, submitted, pending)
    }
    guard let (before, extras, prior, waiting) = change else { return false }
    let ok = write(drafts, extras, requiring: submission, preserving: preservingComposer ? submission.thread : nil)
    if !ok {
      // Leave any more recent edit in place when rolling back the refused entry.
      lock.withLock {
        var next = loaded()
        next.outbox.removeAll { $0.id == submission.id }
        if !before.uncapped.contains(submission.thread) { next.uncapped.remove(submission.thread) }
        if !preservingComposer, next.trays[submission.thread] == nil {
          next.trays[submission.thread] = before.trays[submission.thread]
        }
        self.extras = next
        if pending == nil {
          submitted = prior
          pending = waiting
        }
      }
    }
    return ok
  }

  /// Not yet confirmed, oldest first.
  package var submissions: [Submission] { lock.withLock { loaded().outbox } }

  /// The host queued these (or their thread is gone). Schedules the write that drops them.
  package func confirmSubmissions(_ ids: [String]) {
    lock.withLock {
      var next = loaded()
      let before = next.outbox.count
      let restoring = next.restoring
      next.outbox.removeAll { ids.contains($0.id) && restoring[$0.thread]?.ids.contains($0.id) != true }
      guard next.outbox.count != before else { return }
      extras = next
      scheduleWrite(nil)
    }
  }

  /// The host won't send `ids` again. The file loses them with its next write.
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
      let fields = Self.fields(data)
      read.returned = Self.decodeReturns(fields)
      read.uncapped = Self.decodeUncapped(fields)
      read.trays = Self.decodeTrays(fields)
      read.returnedThreads = Self.decodeReturnedThreads(fields).filter { read.returned.contains($0.key) }
      read.outbox = Self.decodeOutbox(fields)
      read.restored = Self.decodeRestored(fields)
      read.newChats = Self.decodeNewChats(fields)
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
      // Every write carries the receipts, or a later keystroke's save would drop them. A draft back
      // under the limit no longer needs its exemption.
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

  /// On `queue`. Whether the file was written and, for `checking`, holds that thread's draft and
  /// tray whole with every id. The other drafts go out even when that check fails.
  /// For a new submission, validate the exact bytes being written before replacing the file.
  @discardableResult
  private func write(_ drafts: [UUID: String], _ extras: Extras, checking: (thread: UUID, ids: [String])? = nil,
    requiring submission: Submission? = nil, preserving composer: UUID? = nil) -> Bool {
    guard let url else {
      lock.withLock {
        self.extras?.finishRestores(Set(extras.restoring.keys))
        if let checking { unsaved.subtract(checking.ids) }
      }
      return true
    }
    if submission != nil {
      // Encoding applies count limits too. Don't make room for a new send by losing
      // another chat, attachment tray or outstanding return.
      guard drafts.count <= Self.maxDrafts, extras.trays.count <= Self.maxDrafts,
        extras.newChats.count <= Self.maxDrafts, extras.protected.count <= Self.maxDrafts,
        extras.returned.count <= Self.maxReturnReceipts else { return false }
    }
    let (data, receipts, completed) = Self.fileContents(drafts, extras, limit: fileLimit, addingSubmission: submission != nil)
    guard data.count <= fileLimit else { return false }
    var whole = true
    if submission != nil || checking != nil || !completed.isEmpty {
      let fields = Self.fields(data)
      if let submission {
        guard let saved = Self.decodeOutbox(fields).last, saved.id == submission.id, saved.thread == submission.thread,
          ComposerText.matches(saved.text, submission.text), saved.attachments == submission.attachments
        else { return false }
      }
      if checking != nil || !completed.isEmpty || composer != nil {
        let onDisk = Set(Self.decodeReturns(fields)), restored = Set(Self.decodeRestored(fields))
        let texts = Self.decode(fields), trays = Self.decodeTrays(fields)
        func holds(_ thread: UUID, _ ids: [String]) -> Bool {
          ComposerText.matches(texts[thread], drafts[thread].flatMap { $0.isEmpty ? nil : $0 })
            && trays[thread] == extras.trays[thread].flatMap({ $0.isEmpty ? nil : $0 })
            && ids.allSatisfy { (receipts.contains($0) && onDisk.contains($0)) || restored.contains($0) }
        }
        for thread in completed {
          guard let restore = extras.restoring[thread], holds(thread, restore.ids) else { return false }
        }
        if let composer, !holds(composer, []) { return false }
        if let (thread, ids) = checking { whole = holds(thread, ids) }
      }
    }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try PrivateFile.write(data, to: url)
    } catch {
      NSLog("walrus: could not save drafts: %@", error.localizedDescription)
      return false
    }
    // A receipt is on disk only beside its whole draft; one left out is not saved, whatever an
    // earlier write held.
    lock.withLock {
      self.extras?.finishRestores(completed)
      unsaved = unsaved.subtracting(receipts).union(Set(extras.returned).subtracting(receipts))
      // Not read back whole: none may be acknowledged on the strength of this write.
      if let checking, !whole { unsaved.formUnion(checking.ids.filter { extras.returned.contains($0) }) }
    }
    return whole
  }

  /// The file for `drafts` and `extras`, and the receipts it holds. Fits every limit `load`
  /// applies, so nothing written is thrown away on load. Drafts and trays holding returned prompts
  /// (`Extras.protected`) are written whole; others are shed first, largest first. Only if returned
  /// prompts alone are too large does the largest of those threads lose protection: its draft is
  /// cut and its receipts left out, so it is never acknowledged and the session host keeps the
  /// text.
  private static func fileContents(_ drafts: [UUID: String], _ extras: Extras, limit: Int, addingSubmission: Bool)
    -> (data: Data, receipts: Set<String>, completed: Set<UUID>) {
    var drafts = drafts, trays = extras.trays, newChats = extras.newChats
    var protected = extras.protected
    var completed = Set(extras.restoring.keys)
    var proposed = extras
    proposed.finishRestores(completed)
    // Only the newest receipts survive a load.
    var receipts = Array(extras.returned.suffix(maxReturnReceipts))
    func size(_ tray: [Attachment]) -> Int { tray.reduce(64) { $0 + $1.path.utf8.count + $1.name.utf8.count + 128 } }
    func weight(_ id: UUID) -> Int { (drafts[id]?.utf8.count ?? 0) + size(trays[id] ?? []) }
    func demoteLargest(among candidates: Set<UUID>? = nil) {
      guard let biggest = (candidates ?? protected).max(by: { a, b in
        (weight(a), a.uuidString) < (weight(b), b.uuidString)
      }) else { return }
      protected.remove(biggest)
      receipts.removeAll { extras.returnedThreads[$0] == biggest }
      // The host might never have received a local submission. Keep its original
      // outbox copy and retry the merge on the next save, independently per thread.
      if let restore = extras.restoring[biggest] {
        drafts[biggest] = restore.before.text.isEmpty ? nil : restore.before.text
        trays[biggest] = restore.before.attachments.isEmpty ? nil : restore.before.attachments
        completed.remove(biggest)
        proposed = extras
        proposed.finishRestores(completed)
      }
    }
    while protected.count > maxDrafts { demoteLargest() }
    func contents(_ drafts: [UUID: String], _ trays: [UUID: [Attachment]], _ newChats: [UUID: NewChat]) -> Data {
      encode(drafts, returned: receipts, uncapped: protected, trays: trays,
        returnedThreads: extras.returnedThreads, outbox: proposed.outbox, restored: proposed.restored, newChats: newChats)
    }
    while true {
      let data = contents(drafts, trays, newChats)
      guard data.count > limit else { return (data, Set(receipts), completed) }
      if addingSubmission {
        // A pending local restore can already be too big without this send. Keep
        // its pre-merge fallback in that case, but never evict anything to fit us.
        guard !completed.isEmpty, let newest = proposed.outbox.popLast() else { return (data, Set(receipts), completed) }
        let alreadyTooLarge = contents(drafts, trays, newChats).count > limit
        proposed.outbox.append(newest)
        guard alreadyTooLarge else { return (data, Set(receipts), completed) }
        demoteLargest(among: completed)
        continue
      }
      // Returned prompts alone are too large: no other draft is shed for nothing.
      let ownDrafts = drafts.filter { protected.contains($0.key) }, ownTrays = trays.filter { protected.contains($0.key) }
      if !protected.isEmpty, ownDrafts.count < drafts.count || ownTrays.count < trays.count || !newChats.isEmpty,
        contents(ownDrafts, ownTrays, [:]).count > limit {
        demoteLargest()
        continue
      }
      var excess = data.count - limit
      // Largest first, until their estimated size covers the excess.
      var others: [(size: Int, id: UUID, drop: () -> Void)] = []
      for (id, text) in drafts where !protected.contains(id) {
        others.append((min(text.utf8.count, maxDraftBytes) + 64, id, { drafts[id] = nil }))
      }
      for (id, tray) in trays where !protected.contains(id) {
        others.append((size(tray), id, { trays[id] = nil }))
      }
      for (id, chat) in newChats {
        others.append((min(chat.text.utf8.count, maxDraftBytes) + size(chat.attachments), id, { newChats[id] = nil }))
      }
      if !others.isEmpty {
        for o in others.sorted(by: { ($0.size, $0.id.uuidString) > ($1.size, $1.id.uuidString) }) {
          guard excess > 0 else { break }
          o.drop()
          excess -= o.size
        }
        continue
      }
      guard !protected.isEmpty else { return (data, Set(receipts), completed) }
      demoteLargest()
    }
  }

  // MARK: Format

  /// `{"version": 1, "drafts": {"<thread uuid>": "text"}, "returned": ["<prompt id>"], "uncapped":
  /// ["<thread uuid>"], "attachments": {"<thread uuid>": [{"id", "kind", "path", "name",
  /// "mimeType"}]}, "outbox": [{"id", "thread", "text", "attachments"}], "restoredSubmissions":
  /// ["<submission id>"], "newChats": {"<project uuid>": {"text", "attachments"}}}`. All but the drafts are left out when empty; older builds ignore them.
  package static func encode(_ drafts: [UUID: String], returned: [String] = [], uncapped: Set<UUID> = [],
    trays: [UUID: [Attachment]] = [:], returnedThreads: [String: UUID] = [:],
    outbox: [Submission] = [], restored: [String] = [], newChats: [UUID: NewChat] = [:]) -> Data {
    var out: [String: String] = [:]
    for (id, text) in bounded(drafts, uncapped: uncapped) { out[id.uuidString] = text }
    var object: [String: Any] = ["version": 1, "drafts": out]
    if !returned.isEmpty { object["returned"] = returned }
    // A tray-only return is kept whole too.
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
    let unsent = boundedNewChats(newChats)
    if !unsent.isEmpty {
      object["newChats"] = Dictionary(uniqueKeysWithValues: unsent.map { id, chat -> (String, Any) in
        (id.uuidString, ["text": chat.text, "attachments": chat.attachments.map(attachmentEntry)] as [String: Any])
      })
    }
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

  /// Nil for an entry of the wrong shape (a relative path is not a staged file).
  private static func attachment(_ entry: Any) -> Attachment? {
    guard let e = entry as? [String: Any], let kind = (e["kind"] as? String).flatMap(Attachment.Kind.init),
      let path = e["path"] as? String, path.hasPrefix("/")
    else { return nil }
    return Attachment(id: e["id"] as? String ?? UUID().uuidString, kind: kind, path: path,
      name: e["name"] as? String, mimeType: e["mimeType"] as? String)
  }

  /// All drafts share a file. Parse it once per load or receipt check, even when
  /// reading several fields before the composer can accept another keystroke.
  private typealias Fields = [String: Any]
  private static func fields(_ data: Data) -> Fields {
    (try? JSONSerialization.jsonObject(with: data) as? Fields) ?? [:]
  }

  /// Never fails, like `decode`: an entry of the wrong shape is skipped on its own.
  package static func decodeOutbox(_ data: Data) -> [Submission] { decodeOutbox(fields(data)) }
  private static func decodeOutbox(_ fields: Fields) -> [Submission] {
    guard let saved = fields["outbox"] as? [Any] else { return [] }
    let entries = saved.compactMap { value -> Submission? in
      guard let e = value as? [String: Any], let id = e["id"] as? String, !id.isEmpty,
        let thread = (e["thread"] as? String).flatMap(UUID.init(uuidString:)), let text = e["text"] as? String
      else { return nil }
      // Never cut: an entry is the only copy of its prompt.
      let files = (e["attachments"] as? [Any] ?? []).compactMap(attachment)
      return Submission(id: id, thread: thread, text: text, attachments: files)
    }
    return Array(entries.suffix(maxOutbox))
  }

  /// Never fails, like `decode`.
  package static func decodeRestored(_ data: Data) -> [String] { decodeRestored(fields(data)) }
  private static func decodeRestored(_ fields: Fields) -> [String] {
    guard let saved = fields["restoredSubmissions"] as? [Any] else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxRestored))
  }

  /// Whether or not the files still exist. Never fails, like `decode`.
  package static func decodeTrays(_ data: Data) -> [UUID: [Attachment]] { decodeTrays(fields(data)) }
  private static func decodeTrays(_ fields: Fields) -> [UUID: [Attachment]] {
    guard let saved = fields["attachments"] as? [String: Any] else { return [:] }
    var trays: [UUID: [Attachment]] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let entries = value as? [Any] else { continue }
      let tray = entries.compactMap(attachment)
      if !tray.isEmpty { trays[id] = tray }
    }
    return boundedTrays(trays, whole: decodeUncapped(fields))
  }

  /// At most `maxDrafts` trays of `maxTrayAttachments`, except that the trays of `whole` threads
  /// (holding returned prompts) come first and are never cut.
  private static func boundedTrays(_ trays: [UUID: [Attachment]], whole: Set<UUID> = []) -> [UUID: [Attachment]] {
    var out: [UUID: [Attachment]] = [:]
    for id in sorted(trays.keys, first: whole) {
      guard out.count < maxDrafts else { break }
      guard let tray = trays[id], !tray.isEmpty else { continue }
      out[id] = whole.contains(id) ? tray : Array(tray.prefix(maxTrayAttachments))
    }
    return out
  }

  /// Never fails, like `decode`: a field of the wrong shape loses only itself.
  package static func decodeNewChats(_ data: Data) -> [UUID: NewChat] { decodeNewChats(fields(data)) }
  private static func decodeNewChats(_ fields: Fields) -> [UUID: NewChat] {
    guard let saved = fields["newChats"] as? [String: Any] else { return [:] }
    var chats: [UUID: NewChat] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let e = value as? [String: Any] else { continue }
      chats[id] = NewChat(
        text: e["text"] as? String ?? "", attachments: (e["attachments"] as? [Any] ?? []).compactMap(attachment))
    }
    return boundedNewChats(chats)
  }

  /// The same limits as a thread's draft and tray, and `maxDrafts` in all.
  private static func boundedNewChats(_ chats: [UUID: NewChat]) -> [UUID: NewChat] {
    let kept = Set(sorted(chats.filter { !$0.value.isEmpty }.keys, first: []).prefix(maxDrafts))
    let chats = chats.filter { kept.contains($0.key) }
    let texts = bounded(chats.mapValues(\.text)), trays = boundedTrays(chats.mapValues(\.attachments))
    var out = texts.mapValues { NewChat(text: $0) }
    for (id, tray) in trays { out[id, default: NewChat()].attachments = tray }
    return out
  }

  /// Never fails, like `decode`.
  package static func decodeReturnedThreads(_ data: Data) -> [String: UUID] { decodeReturnedThreads(fields(data)) }
  private static func decodeReturnedThreads(_ fields: Fields) -> [String: UUID] {
    guard let saved = fields["returnedThreads"] as? [String: Any] else { return [:] }
    var out: [String: UUID] = [:]
    for (id, value) in saved.prefix(maxReturnReceipts) {
      if let thread = (value as? String).flatMap(UUID.init(uuidString:)) { out[id] = thread }
    }
    return out
  }

  /// Never fails, like `decode`.
  package static func decodeUncapped(_ data: Data) -> Set<UUID> { decodeUncapped(fields(data)) }
  private static func decodeUncapped(_ fields: Fields) -> Set<UUID> {
    guard let saved = fields["uncapped"] as? [Any] else { return [] }
    return Set(saved.prefix(maxDrafts).compactMap { ($0 as? String).flatMap(UUID.init(uuidString:)) })
  }

  /// Never fails, like `decode`.
  package static func decodeReturns(_ data: Data) -> [String] { decodeReturns(fields(data)) }
  private static func decodeReturns(_ fields: Fields) -> [String] {
    guard let saved = fields["returned"] as? [Any] else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxReturnReceipts))
  }

  /// Never fails: a garbled file, or entries of the wrong shape, are skipped.
  package static func decode(_ data: Data) -> [UUID: String] { decode(fields(data)) }
  private static func decode(_ fields: Fields) -> [UUID: String] {
    guard let saved = fields["drafts"] as? [String: Any] else { return [:] }
    var drafts: [UUID: String] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let text = value as? String else { continue }
      drafts[id] = text
    }
    // The file's size limit still bounds a draft it says to keep whole.
    return bounded(drafts, uncapped: decodeUncapped(fields))
  }

  /// Drops empty drafts, truncates oversized ones and limits how many there are. One in `uncapped`
  /// holds returned prompts: kept first and never cut.
  package static func bounded(_ drafts: [UUID: String], uncapped: Set<UUID> = []) -> [UUID: String] {
    var out: [UUID: String] = [:]
    // Sorted so the limit keeps the same drafts on every save.
    for id in drafts.count > maxDrafts ? sorted(drafts.keys, first: uncapped) : Array(drafts.keys) {
      guard out.count < maxDrafts else { break }
      guard let text = drafts[id], !text.isEmpty else { continue }
      out[id] = uncapped.contains(id) ? text : truncated(text)
    }
    return out
  }

  private static func sorted(_ ids: some Sequence<UUID>, first: Set<UUID>) -> [UUID] {
    ids.sorted { (first.contains($0) ? 0 : 1, $0.uuidString) < (first.contains($1) ? 0 : 1, $1.uuidString) }
  }

  private static func truncated(_ text: String) -> String {
    guard text.utf8.count > maxDraftBytes else { return text }
    // `prefix` never splits a character, and a prefix's byte count only grows: shrink until it
    // fits.
    var cut = String(text.prefix(maxDraftBytes))
    while cut.utf8.count > maxDraftBytes { cut.removeLast(max(1, cut.count / 16)) }
    return cut
  }
}
