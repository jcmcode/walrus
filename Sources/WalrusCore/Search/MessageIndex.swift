import Foundation
import SQLite3

/// The text of saved chats, kept apart from the transcripts because those are nearly all tool
/// output: hundreds of megabytes to read for a few of conversation. Only a cache. Deleting
/// the file, or damage to it, costs the next pass over the transcripts and nothing else.
package final class MessageIndex: @unchecked Sendable {
  /// Raise it when the tables or `MessageSearch.fold` change; an index of any other version
  /// is made again.
  private static let version = 1

  private let url: URL
  /// Held for one query or one transcript's rows at a time, never while a transcript is read,
  /// so a search doesn't wait for a pass.
  private let lock = NSLock()
  private var open: SQLiteFile?

  /// Opens nothing yet: the first use does, off the main thread.
  package init(_ url: URL) { self.url = url }

  /// The app's index sits beside its state. An isolated run never gets the user's.
  package static func url(beside state: URL, isolated: Bool) -> URL? {
    let dir = state.deletingLastPathComponent()
    if isolated, dir.standardizedFileURL == Paths.supportDir.standardizedFileURL { return nil }
    return dir.appendingPathComponent("message-index.sqlite")
  }

  // MARK: Keeping up with the transcripts

  private struct Source: Equatable {
    let modified: Double
    let size: Int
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
      discard()
      return try pass(dir, chats, skipping, shouldStop)
    }
  }

  private func pass(_ dir: URL, _ chats: Set<UUID>, _ skipping: Set<UUID>, _ shouldStop: () -> Bool) throws -> Int {
    var saved: [UUID: Source] = [:]
    try use { db in
      try db.run("SELECT chat, modified, size FROM source") { row in
        if let id = UUID(uuidString: row.text(0)) { saved[id] = Source(modified: row.double(1), size: row.int(2)) }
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
      let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
      let source = Source(modified: modified, size: Int(info.st_size))
      if source != saved[id], !skipping.contains(id) { changed.append((id, file, source)) }
    }
    if !gone.isEmpty { try remove(gone) }
    var count = gone.count
    // The latest chats are the likeliest to be looked for, so a first pass starts with them.
    for (id, file, source) in changed.sorted(by: { $0.source.modified > $1.source.modified }) {
      if shouldStop() { break }
      try autoreleasepool {
        // Replaced since, or unreadable for now: the next pass tries again.
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
        // One that doesn't decode opens as an empty chat too. Noted, so it isn't read every pass.
        let rows = (try? Store.decoder.decode([SavedRow].self, from: data)) ?? []
        try replace(id, with: rows.compactMap(\.message), source: source)
        count += 1
      }
    }
    return count
  }

  /// A transcript row without its tool output, which is what makes transcripts large.
  private struct SavedRow: Decodable {
    let message: MessageSearch.Message?
    private enum CodingKeys: String, CodingKey { case id, kind, text, date }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      guard let kind = ChatItem.Kind(rawValue: try c.decode(String.self, forKey: .kind)), MessageSearch.searches(kind)
      else {
        message = nil
        return
      }
      message = MessageSearch.Message(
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
        let insert = try db.prepare("INSERT INTO message(chat, item, date, text) VALUES(?,?,?,?)")
        let index = try db.prepare("INSERT INTO folded(rowid, text) VALUES(last_insert_rowid(), ?)")
        for (message, text, folded) in rows {
          try db.run(insert, [
            .text(chat.uuidString), .text(message.item), .double(message.date.timeIntervalSince1970), .text(text),
          ])
          try db.run(index, [.text(folded)])
        }
        try db.run(
          "INSERT INTO source(chat, modified, size) VALUES(?,?,?)",
          [.text(chat.uuidString), .double(source.modified), .int(source.size)])
      }
    }
  }

  private func remove(_ chats: Set<UUID>) throws {
    try use { db in
      try db.transaction { for id in chats { try Self.erase(id, in: db) } }
    }
  }

  private static func erase(_ chat: UUID, in db: SQLiteFile) throws {
    let id = [SQLiteFile.Value.text(chat.uuidString)]
    try db.run("DELETE FROM folded WHERE rowid IN (SELECT id FROM message WHERE chat=?)", id)
    try db.run("DELETE FROM message WHERE chat=?", id)
    try db.run("DELETE FROM source WHERE chat=?", id)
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
    do { try use(body) } catch {
      if let failure = error as? SQLiteFile.Failure, Self.isDamage(failure) { discard() }
      NSLog("walrus: could not search messages: %@", String(describing: error))
    }
  }

  // MARK: The file

  private func use(_ body: (SQLiteFile) throws -> Void) throws {
    try lock.withLock {
      let db = try open ?? connect()
      open = db
      try body(db)
    }
  }

  private static func isDamage(_ error: SQLiteFile.Failure) -> Bool {
    error.code == SQLITE_NOTADB || error.code == SQLITE_CORRUPT
  }

  /// Called with the lock not held.
  private func discard() {
    lock.withLock {
      open = nil
      deleteFile()
    }
  }

  private func deleteFile() {
    for end in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + end) }
  }

  private func connect() throws -> SQLiteFile {
    do {
      if let db = try existing() { return db }
    } catch let error as SQLiteFile.Failure where Self.isDamage(error) {
      NSLog("walrus: message index damaged (%@); making it again", error.description)
    }
    deleteFile()
    let db = try openFile()
    try db.run(
      """
      CREATE TABLE message(id INTEGER PRIMARY KEY, chat TEXT NOT NULL, item TEXT NOT NULL, date REAL NOT NULL,
        text TEXT NOT NULL)
      """)
    try db.run("CREATE INDEX message_chat ON message(chat)")
    try db.run("CREATE TABLE source(chat TEXT PRIMARY KEY, modified REAL NOT NULL, size INTEGER NOT NULL)")
    // Folded before it goes in, because the tokenizer on macOS 14 can't ignore accents.
    try db.run("CREATE VIRTUAL TABLE folded USING fts5(text, tokenize='trigram case_sensitive 1')")
    try db.run("PRAGMA user_version=\(Self.version)")
    return db
  }

  /// The index on disk, unless there is none this build can use.
  private func existing() throws -> SQLiteFile? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let db = try openFile()
    var version = 0
    var health = ""
    try db.run("PRAGMA user_version") { version = $0.int(0) }
    guard version == Self.version else { return nil }
    try db.run("PRAGMA quick_check(1)") { health = $0.text(0) }
    return health == "ok" ? db : nil
  }

  private func openFile() throws -> SQLiteFile {
    // Conversations are private. SQLite gives its journal the permissions of the database.
    let files = FileManager.default
    try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !files.fileExists(atPath: url.path) {
      files.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    let db = try SQLiteFile(url.path)
    // The text of a deleted chat is overwritten, not left in the file's free space.
    try db.run("PRAGMA secure_delete=ON")
    return db
  }
}
