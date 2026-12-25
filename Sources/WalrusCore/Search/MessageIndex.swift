import Foundation
import SQLite3

/// The text of saved chats, kept apart from the transcripts because those are nearly all tool
/// output: hundreds of megabytes to read for a few of conversation. Only a cache. Deleting
/// the file, or damage to it, costs the next pass over the transcripts and nothing else.
package final class MessageIndex: @unchecked Sendable {
  /// Raise it when the tables or `MessageSearch.fold` change; an index of any other version
  /// is made again.
  private static let version = 3

  private let url: URL
  /// Held for one query or one transcript's rows at a time, never while a transcript is read,
  /// so a search doesn't wait for a pass.
  private let lock = NSLock()
  private var open: (db: SQLiteFile, file: FileID)?
  /// The last use met damage, so the next opening looks closer.
  private var suspect = false
  /// An index that couldn't be opened (a full disk, no FTS5) isn't tried again on every key.
  private var retryAt = Date.distantPast
  private static let retryAfter: TimeInterval = 600
  /// Transcripts that didn't decode, as they were. Read again once they change.
  private var unreadable: [UUID: Source] = [:]
  private var reported: Set<String> = []

  private let module: String
  private let now: () -> Date
  private let log: (String) -> Void

  /// Opens nothing yet: the first use does, off the main thread. Tests replace the rest.
  package init(
    _ url: URL, module: String = "fts5", now: @escaping () -> Date = { Date() },
    log: @escaping (String) -> Void = { NSLog("walrus: %@", $0) }
  ) {
    self.url = url
    self.module = module
    self.now = now
    self.log = log
  }

  /// The app's index sits beside its state. An isolated run never gets the user's.
  package static func url(beside state: URL, isolated: Bool) -> URL? {
    let dir = state.deletingLastPathComponent()
    // Paths, not URLs: a folder that doesn't exist yet may or may not end in a slash.
    if isolated, dir.standardizedFileURL.path == Paths.supportDir.standardizedFileURL.path { return nil }
    return dir.appendingPathComponent("message-index.sqlite")
  }

  // MARK: Keeping up with the transcripts

  private struct Source: Equatable {
    /// Kept apart: a `Double` of both can't tell writes a few hundred nanoseconds apart.
    let seconds: Int
    let nanoseconds: Int
    let size: Int

    init(seconds: Int, nanoseconds: Int, size: Int) {
      self.seconds = seconds
      self.nanoseconds = nanoseconds
      self.size = size
    }

    init(_ info: stat) {
      self.init(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec, size: Int(info.st_size))
    }
  }

  /// Read the transcripts of `chats` that changed since the last pass, one at a time, and drop
  /// whatever isn't in `chats` or on disk any more. `skipping` are left as they are for now.
  /// Returns how many chats changed.
  @discardableResult
  package func sync(
    _ dir: URL, chats: Set<UUID>, skipping: Set<UUID> = [], shouldStop: () -> Bool = { false }
  ) throws -> Int {
    do {
      return try pass(dir, chats, skipping, shouldStop)
    } catch let error as SQLiteFile.Failure where Self.isDamage(error) {
      // Opening it again finds the damage and starts a new one.
      return try pass(dir, chats, skipping, shouldStop)
    }
  }

  private func pass(_ dir: URL, _ chats: Set<UUID>, _ skipping: Set<UUID>, _ shouldStop: () -> Bool) throws -> Int {
    var saved: [UUID: Source] = [:]
    try use { db in
      try db.run("SELECT chat, seconds, nanoseconds, size FROM source") { row in
        guard let id = UUID(uuidString: row.text(0)) else { return }
        saved[id] = Source(seconds: row.int(1), nanoseconds: row.int(2), size: row.int(3))
      }
    }
    var changed: [(id: UUID, file: URL, source: Source)] = []
    var gone = Set(saved.keys).subtracting(chats)
    for id in chats {
      let file = dir.appendingPathComponent("\(id.uuidString).json")
      var info = stat()
      guard stat(file.path, &info) == 0 else {
        if errno == ENOENT, saved[id] != nil { gone.insert(id) }
        continue
      }
      let source = Source(info)
      if source != saved[id], source != unreadable[id], !skipping.contains(id) { changed.append((id, file, source)) }
    }
    if !gone.isEmpty { try remove(gone) }
    var count = gone.count
    // The latest chats are the likeliest to be looked for, so a first pass starts with them.
    changed.sort { ($0.source.seconds, $0.source.nanoseconds) > ($1.source.seconds, $1.source.nanoseconds) }
    for (id, file, source) in changed {
      if shouldStop() { break }
      try autoreleasepool {
        // Replaced since, or unreadable for now: the next pass tries again.
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
        // Not a transcript as it is now (cut short, say). What it said before still stands.
        guard let rows = try? Store.decoder.decode([SavedRow].self, from: data) else {
          unreadable[id] = source
          return
        }
        unreadable[id] = nil
        try replace(id, with: rows.compactMap(\.message), source: source)
        count += 1
      }
    }
    return count
  }

  /// A transcript row without its tool output, which is what makes transcripts large. One that
  /// can't be read is only missing itself.
  private struct SavedRow: Decodable {
    let message: MessageSearch.Message?
    private enum CodingKeys: String, CodingKey { case id, kind, text, date }

    init(from decoder: Decoder) {
      message = try? Self.read(decoder)
    }

    private static func read(_ decoder: Decoder) throws -> MessageSearch.Message? {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      guard let kind = ChatItem.Kind(rawValue: try c.decode(String.self, forKey: .kind)), MessageSearch.searches(kind)
      else { return nil }
      return MessageSearch.Message(
        item: try c.decode(String.self, forKey: .id), date: try c.decode(Date.self, forKey: .date),
        text: try c.decode(String.self, forKey: .text))
    }
  }

  private func replace(_ chat: UUID, with messages: [MessageSearch.Message], source: Source) throws {
    // Folded before the lock is taken: it is the slow part. SQLite ends text at a NUL.
    let rows = messages.filter { !$0.text.isEmpty }.map { message in
      let text = message.text.replacingOccurrences(of: "\0", with: " ")
      return (message, text, MessageSearch.fold(text))
    }
    try use { db in
      try db.transaction {
        try Self.erase(chat, in: db)
        try db.run("DELETE FROM source WHERE chat=?", [.text(chat.uuidString)])
        let insert = try db.prepare("INSERT INTO message(chat, item, date, text) VALUES(?,?,?,?)")
        let index = try db.prepare("INSERT INTO folded(rowid, text) VALUES(last_insert_rowid(), ?)")
        for (message, text, folded) in rows {
          try db.run(insert, [
            .text(chat.uuidString), .text(message.item), .double(message.date.timeIntervalSince1970), .text(text),
          ])
          try db.run(index, [.text(folded)])
        }
        try db.run(
          "INSERT INTO source(chat, seconds, nanoseconds, size) VALUES(?,?,?,?)",
          [.text(chat.uuidString), .int(source.seconds), .int(source.nanoseconds), .int(source.size)])
      }
    }
  }

  /// Takes `chats` out at once, for searches. If they had any messages, traces of those stay in
  /// the file until `clean`, and the file itself remembers that they do.
  private func remove(_ chats: Set<UUID>) throws {
    try use { db in
      try db.transaction {
        for id in chats {
          try Self.erase(id, in: db)
          var messages = 0
          try db.run("SELECT changes()") { messages = $0.int(0) }
          if messages > 0 { try db.run("INSERT OR IGNORE INTO unclean(chat) VALUES(?)", [.text(id.uuidString)]) }
          try db.run("DELETE FROM source WHERE chat=?", [.text(id.uuidString)])
        }
      }
    }
  }

  /// Deleted chats still have traces in the file, from now or from before the app last quit.
  package func needsCleaning() -> Bool {
    var count = 0
    reading { db in try db.run("SELECT count(*) FROM unclean") { count = $0.int(0) } }
    return count > 0
  }

  /// Leaves nothing of deleted chats in the file. Deleting rows doesn't do that by itself: FTS5
  /// only notes that they are gone and keeps their trigrams until it merges, and SQLite can
  /// leave old copies in the unused parts of pages. So merge everything into one segment, which
  /// drops them, then write the file again without its unused parts. FTS5's own `secure-delete`
  /// option would cover the first half, but needs SQLite 3.42 and makes the table unreadable to
  /// older ones. It rewrites the whole file, so deletions are better cleaned up together.
  ///
  /// False when another copy of the app is using the file: nothing is lost, try again later.
  @discardableResult
  package func clean() throws -> Bool {
    do {
      try use(waiting: 0) { db in
        var chats: [String] = []
        try db.run("SELECT chat FROM unclean") { chats.append($0.text(0)) }
        guard !chats.isEmpty else { return }
        do {
          try db.transaction { try db.run("INSERT INTO folded(folded) VALUES('optimize')") }
          try db.run("VACUUM")
          // Last, so a clean-up cut short is still to do.
          try db.transaction { for chat in chats { try db.run("DELETE FROM unclean WHERE chat=?", [.text(chat)]) } }
        } catch let error as SQLiteFile.Failure where !Self.isBusy(error) {
          // No room to clean it (a full disk). The rest can be read again; the words must go.
          open = nil
          deleteFile()
          throw error
        }
      }
      return true
    } catch let error as SQLiteFile.Failure where Self.isBusy(error) {
      return false
    }
  }

  private static func erase(_ chat: UUID, in db: SQLiteFile) throws {
    let id = [SQLiteFile.Value.text(chat.uuidString)]
    try db.run("DELETE FROM folded WHERE rowid IN (SELECT id FROM message WHERE chat=?)", id)
    try db.run("DELETE FROM message WHERE chat=?", id)
  }

  // MARK: Searching

  /// Every message with the query in it, by chat, newest first.
  func matches(_ query: String) -> [UUID: [(id: Int, date: Date)]] {
    let folded = MessageSearch.fold(query).replacingOccurrences(of: "\0", with: " ")
    // A quoted phrase of trigrams is a plain substring: nothing in it is query syntax. They
    // can't match under three characters, so that reads the text instead.
    let phrase = folded.unicodeScalars.count >= 3
    let value = phrase ? "\"" + folded.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : folded
    var found: [UUID: [(id: Int, date: Date)]] = [:]
    reading { db in
      found = [:]
      var ids: [String: UUID] = [:]
      try db.run(
        """
        SELECT message.id, chat, date FROM folded JOIN message ON message.id = folded.rowid
        WHERE \(phrase ? "folded MATCH ?" : "instr(folded.text, ?) > 0")
        """, [.text(value)]
      ) { row in
        let name = row.text(1)
        guard let chat = ids[name] ?? UUID(uuidString: name) else { return }
        ids[name] = chat
        found[chat, default: []].append((row.int(0), Date(timeIntervalSince1970: row.double(2))))
      }
    }
    // Rows were added in reading order, which settles messages of the same second.
    return found.mapValues { $0.sorted { ($0.date, $0.id) > ($1.date, $1.id) } }
  }

  /// How many stored messages match, whichever chats exist. For tests.
  package func matchCount(_ query: String) -> Int { matches(query).values.reduce(0) { $0 + $1.count } }

  func messages(_ ids: [Int]) -> [MessageSearch.Message] {
    var found: [MessageSearch.Message] = []
    reading { db in
      found = []
      let one = try db.prepare("SELECT item, date, text FROM message WHERE id=?")
      for id in ids {
        try db.run(one, [.int(id)]) { row in
          found.append(.init(item: row.text(0), date: Date(timeIntervalSince1970: row.double(1)), text: row.text(2)))
        }
      }
    }
    return found
  }

  /// A search never fails: without a usable index there is nothing to find yet.
  private func reading(_ body: (SQLiteFile) throws -> Void) {
    do { try use(body) } catch { report("could not search messages", error) }
  }

  /// Logs each problem once, not on every key or pass.
  package func report(_ what: String, _ error: Error) {
    guard !(error is Unavailable) else { return }
    let line = "\(what): \(error)"
    if lock.withLock({ reported.insert(line).inserted }) { log(line) }
  }

  // MARK: The file

  private struct Unavailable: Error {}

  private struct FileID: Equatable {
    let device: dev_t
    let inode: ino_t

    init?(_ url: URL) {
      var info = stat()
      guard stat(url.path, &info) == 0 else { return nil }
      device = info.st_dev
      inode = info.st_ino
    }
  }

  private static func isBusy(_ error: SQLiteFile.Failure) -> Bool {
    error.code == SQLITE_BUSY || error.code == SQLITE_LOCKED
  }

  /// Another copy of the app has the file: wait for it `waiting` seconds, but without the lock,
  /// which would keep this copy's searches waiting as well. `body` can run more than once.
  private func use(waiting: TimeInterval = 3, _ body: (SQLiteFile) throws -> Void) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + waiting
    while true {
      do { return try useNow(body) } catch let error as SQLiteFile.Failure where Self.isBusy(error) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
        Thread.sleep(forTimeInterval: 0.02)
      }
    }
  }

  private func useNow(_ body: (SQLiteFile) throws -> Void) throws {
    try lock.withLock {
      // Deleted, or made again by another copy of the app: that one is the index now.
      if let open, FileID(url) != open.file { self.open = nil }
      do {
        try body(try open?.db ?? reopen())
      } catch let error as SQLiteFile.Failure where Self.isDamage(error) {
        open = nil
        suspect = true
        throw error
      }
    }
  }

  private func reopen() throws -> SQLiteFile {
    guard now() >= retryAt else { throw Unavailable() }
    do {
      let db = try connect()
      guard let file = FileID(url) else { throw CocoaError(.fileNoSuchFile) }
      open = (db, file)
      suspect = false
      return db
    } catch {
      // Busy passes: another copy of the app is writing.
      if (error as? SQLiteFile.Failure).map(Self.isBusy) != true { retryAt = now().addingTimeInterval(Self.retryAfter) }
      throw error
    }
  }

  private static func isDamage(_ error: SQLiteFile.Failure) -> Bool {
    error.code == SQLITE_NOTADB || error.code == SQLITE_CORRUPT
  }

  private func deleteFile() {
    for end in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + end) }
  }

  private func connect() throws -> SQLiteFile {
    do {
      let db = try openFile()
      // Both answers from one moment: another copy of the app may be making the tables, and
      // "no version yet" then "not empty" would throw its new index away.
      try db.run("BEGIN")
      let usable = try isUsable(db)
      let empty = try isEmpty(db)
      try db.run("COMMIT")
      if usable { return try checked(db) }
      if empty { return try create(db) }
    } catch let error as SQLiteFile.Failure where Self.isDamage(error) {
      log("message index damaged (\(error)); making it again")
    }
    deleteFile()
    return try create(try openFile())
  }

  private func create(_ db: SQLiteFile) throws -> SQLiteFile {
    try db.transaction {
      // Another copy of the app may have got here first.
      guard try isEmpty(db) else { return }
      try db.run(
        """
        CREATE TABLE message(id INTEGER PRIMARY KEY, chat TEXT NOT NULL, item TEXT NOT NULL, date REAL NOT NULL,
          text TEXT NOT NULL)
        """)
      try db.run("CREATE INDEX message_chat ON message(chat)")
      try db.run(
        """
        CREATE TABLE source(chat TEXT PRIMARY KEY, seconds INTEGER NOT NULL, nanoseconds INTEGER NOT NULL,
          size INTEGER NOT NULL)
        """)
      // Deleted chats the file has yet to be cleaned of (`clean`).
      try db.run("CREATE TABLE unclean(chat TEXT PRIMARY KEY)")
      // Folded before it goes in, because the tokenizer on macOS 14 can't ignore accents.
      try db.run("CREATE VIRTUAL TABLE folded USING \(module)(text, tokenize='trigram case_sensitive 1')")
      try db.run("PRAGMA user_version=\(Self.version)")
    }
    return db
  }

  private func isEmpty(_ db: SQLiteFile) throws -> Bool {
    var tables = 0
    try db.run("SELECT count(*) FROM sqlite_master") { tables = $0.int(0) }
    return tables == 0
  }

  private func isUsable(_ db: SQLiteFile) throws -> Bool {
    var version = 0
    try db.run("PRAGMA user_version") { version = $0.int(0) }
    return version == Self.version
  }

  private func checked(_ db: SQLiteFile) throws -> SQLiteFile {
    var health = ""
    try db.run("PRAGMA quick_check(1)") { health = $0.text(0) }
    guard health == "ok" else { throw SQLiteFile.Failure(description: health, code: SQLITE_CORRUPT) }
    // Sees inside the search table, which the check above may not.
    if suspect { try db.run("INSERT INTO folded(folded) VALUES('integrity-check')") }
    return db
  }

  private func openFile() throws -> SQLiteFile {
    // Conversations are private. SQLite gives its journal the permissions of the database.
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // Never empties a file another copy of the app has made meanwhile.
    let file = Darwin.open(url.path, O_RDWR | O_CREAT, 0o600)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    fchmod(file, 0o600)
    close(file)
    let db = try SQLiteFile(url.path)
    // Waiting is up to `use`, which lets go of the lock for it.
    try db.run("PRAGMA busy_timeout=0")
    // Deleted text is overwritten, and never written to a temporary file on the way.
    try db.run("PRAGMA secure_delete=ON")
    try db.run("PRAGMA temp_store=MEMORY")
    return db
  }
}
