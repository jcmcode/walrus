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
  private struct Extras {
    /// Ids of returned prompts merged into a draft (see `takeReturns`), oldest first, each kept
    /// until the session host confirms it heard of the save (`confirmReturns`): until then it may
    /// send that prompt again.
    var returned: [String] = []
    /// Threads whose draft took returned prompts. That text is the only copy, so it is saved whole,
    /// past `maxDraftBytes`.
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
    var newChats: [UUID: NewChat] = [:]

    var protected: Set<UUID> {
      uncapped.union(returned.compactMap { returnedThreads[$0] })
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
    let paths = attachments.map(\.path)
    guard !paths.isEmpty else { return [] }
    let answer = OneShot<[Bool]?>()
    let results = ProbeResults(count: paths.count)
    return await withTaskCancellationHandler {
      for (i, path) in paths.enumerated() {
        probes.check(path) { found in
          if let all = results.set(i, found) { answer.resolve(all) }
        }
      }
      let c = timeout.components
      let nanos = c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000
      DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { answer.resolve(nil) }
      return await answer.value
    } onCancel: {
      answer.resolve(nil)
    }
  }

  private static let probes = PathProbes()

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
      try FileManager.default.copyItem(at: url, to: backup)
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
      return e.returned.contains(id) || e.restored.contains(id)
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
      // Replaces whatever was waiting; a timer already set finds nothing to do.
      pending = nil
      return next
    }
    guard url != nil else {
      lock.withLock { unsaved.subtract(ids) }
      return true
    }
    // Behind any running write, so an older one can't land after this.
    return queue.sync { write(drafts, extras, checking: (thread, ids)) }
  }

  // MARK: Outbox

  /// Records `submission` before the composer lets go of it, with `drafts` (that composer already
  /// cleared) and its tray emptied, and writes it all before returning: a crash finds the prompt in
  /// the outbox, never in both. False, with nothing recorded, when the write failed or would not
  /// fit: the caller then sends without an outbox.
  package func addSubmission(_ submission: Submission, clearing drafts: [UUID: String]) -> Bool {
    // Published in one step: a debounced write must never carry the entry beside the typed text.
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
      // Only if the file reads it back whole, attachments and all.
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

  /// Not yet confirmed, oldest first.
  package var submissions: [Submission] { lock.withLock { loaded().outbox } }

  /// The host queued these (or their thread is gone). Schedules the write that drops them.
  package func confirmSubmissions(_ ids: [String]) {
    lock.withLock {
      var next = loaded()
      let before = next.outbox.count
      next.outbox.removeAll { ids.contains($0.id) }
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
      read.returned = Self.decodeReturns(data)
      read.uncapped = Self.decodeUncapped(data)
      read.trays = Self.decodeTrays(data)
      read.returnedThreads = Self.decodeReturnedThreads(data).filter { read.returned.contains($0.key) }
      read.outbox = Self.decodeOutbox(data)
      read.restored = Self.decodeRestored(data)
      read.newChats = Self.decodeNewChats(data)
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
    // A receipt is on disk only beside its whole draft; one left out is not saved, whatever an
    // earlier write held.
    lock.withLock {
      unsaved = unsaved.subtracting(receipts).union(Set(extras.returned).subtracting(receipts))
        .subtracting(extras.restored)
      // Not read back whole: none may be acknowledged on the strength of this write.
      if let checking, !whole { unsaved.formUnion(checking.ids) }
    }
    return whole
  }

  /// The file for `drafts` and `extras`, and the receipts it holds. Fits every limit `load`
  /// applies, so nothing written is thrown away on load. Drafts and trays holding returned prompts
  /// (`Extras.protected`) are written whole; others are shed first, largest first. Only if returned
  /// prompts alone are too large does the largest of those threads lose protection: its draft is
  /// cut and its receipts left out, so it is never acknowledged and the session host keeps the
  /// text.
  private static func fileContents(_ drafts: [UUID: String], _ extras: Extras, limit: Int) -> (data: Data, receipts: Set<String>) {
    var drafts = drafts, trays = extras.trays, newChats = extras.newChats
    var protected = extras.protected
    // Only the newest receipts survive a load.
    var receipts = Array(extras.returned.suffix(maxReturnReceipts))
    func demoteLargest() {
      guard let biggest = protected.max(by: { a, b in
        (drafts[a]?.utf8.count ?? 0, a.uuidString) < (drafts[b]?.utf8.count ?? 0, b.uuidString)
      }) else { return }
      protected.remove(biggest)
      receipts.removeAll { extras.returnedThreads[$0] == biggest }
    }
    func contents(_ drafts: [UUID: String], _ trays: [UUID: [Attachment]], _ newChats: [UUID: NewChat]) -> Data {
      encode(drafts, returned: receipts, uncapped: protected, trays: trays,
        returnedThreads: extras.returnedThreads, outbox: extras.outbox, restored: extras.restored, newChats: newChats)
    }
    func size(_ tray: [Attachment]) -> Int { tray.reduce(64) { $0 + $1.path.utf8.count + $1.name.utf8.count + 128 } }
    while true {
      let data = contents(drafts, trays, newChats)
      guard data.count > limit else { return (data, Set(receipts)) }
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
      guard !protected.isEmpty else { return (data, Set(receipts)) }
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

  /// Nil when the file or the value is the wrong shape.
  private static func field<Value>(_ key: String, of data: Data) -> Value? {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?[key] as? Value
  }

  /// Never fails, like `decode`: an entry of the wrong shape is skipped on its own.
  package static func decodeOutbox(_ data: Data) -> [Submission] {
    guard let saved: [Any] = field("outbox", of: data) else { return [] }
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
  package static func decodeRestored(_ data: Data) -> [String] {
    guard let saved: [Any] = field("restoredSubmissions", of: data) else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxRestored))
  }

  /// Whether or not the files still exist. Never fails, like `decode`.
  package static func decodeTrays(_ data: Data) -> [UUID: [Attachment]] {
    guard let saved: [String: Any] = field("attachments", of: data) else { return [:] }
    var trays: [UUID: [Attachment]] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let entries = value as? [Any] else { continue }
      let tray = entries.compactMap(attachment)
      if !tray.isEmpty { trays[id] = tray }
    }
    return boundedTrays(trays, whole: decodeUncapped(data))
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
  package static func decodeNewChats(_ data: Data) -> [UUID: NewChat] {
    guard let saved: [String: Any] = field("newChats", of: data) else { return [:] }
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
  package static func decodeReturnedThreads(_ data: Data) -> [String: UUID] {
    guard let saved: [String: Any] = field("returnedThreads", of: data) else { return [:] }
    var out: [String: UUID] = [:]
    for (id, value) in saved.prefix(maxReturnReceipts) {
      if let thread = (value as? String).flatMap(UUID.init(uuidString:)) { out[id] = thread }
    }
    return out
  }

  /// Never fails, like `decode`.
  package static func decodeUncapped(_ data: Data) -> Set<UUID> {
    guard let saved: [Any] = field("uncapped", of: data) else { return [] }
    return Set(saved.prefix(maxDrafts).compactMap { ($0 as? String).flatMap(UUID.init(uuidString:)) })
  }

  /// Never fails, like `decode`.
  package static func decodeReturns(_ data: Data) -> [String] {
    guard let saved: [Any] = field("returned", of: data) else { return [] }
    return Array(saved.compactMap { $0 as? String }.suffix(maxReturnReceipts))
  }

  /// Never fails: a garbled file, or entries of the wrong shape, are skipped.
  package static func decode(_ data: Data) -> [UUID: String] {
    guard let saved: [String: Any] = field("drafts", of: data) else { return [:] }
    var drafts: [UUID: String] = [:]
    for (key, value) in saved {
      guard let id = UUID(uuidString: key), let text = value as? String else { continue }
      drafts[id] = text
    }
    // The file's size limit still bounds a draft it says to keep whole.
    return bounded(drafts, uncapped: decodeUncapped(data))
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
