import Foundation
import SQLite3

/// A thin wrapper over the system SQLite: enough for the ledger and for reading
/// Antigravity's conversations. Not thread safe; each user serializes its own access.
package final class SQLiteFile {
  struct Failure: Error, CustomStringConvertible {
    package let description: String
    let code: Int32
  }

  private let db: OpaquePointer
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  package init(_ path: String, readOnly: Bool = false) throws {
    var handle: OpaquePointer?
    let flags = readOnly ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
    var name = path
    if readOnly {
      // A database its owner has closed has no -wal file, and SQLite would have to create one
      // to read it. `immutable` reads the file as it is, so nothing is written beside it.
      let live = FileManager.default.fileExists(atPath: path + "-wal")
      name = URL(fileURLWithPath: path).absoluteString + (live ? "" : "?immutable=1")
    }
    guard sqlite3_open_v2(name, &handle, flags | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let handle else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open"
      let code = handle.map(sqlite3_errcode) ?? SQLITE_CANTOPEN
      sqlite3_close_v2(handle)
      throw Failure(description: message, code: code)
    }
    db = handle
    sqlite3_busy_timeout(db, 3000)
  }

  deinit { sqlite3_close_v2(db) }

  package enum Value { case int(Int), double(Double), text(String) }

  package struct Row {
    fileprivate let s: OpaquePointer
    package func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(s, i)) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
    func text(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
    package func data(_ i: Int32) -> Data {
      sqlite3_column_blob(s, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, i))) } ?? Data()
    }
  }

  final class Statement {
    fileprivate let s: OpaquePointer
    fileprivate init(_ s: OpaquePointer) { self.s = s }
    deinit { sqlite3_finalize(s) }
  }

  private func failure() -> Failure { Failure(description: String(cString: sqlite3_errmsg(db)), code: sqlite3_errcode(db)) }

  func prepare(_ sql: String) throws -> Statement {
    var s: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw failure() }
    return Statement(s)
  }

  func run(_ statement: Statement, _ values: [Value] = [], row: (Row) throws -> Void = { _ in }) throws {
    let s = statement.s
    defer {
      sqlite3_reset(s)
      sqlite3_clear_bindings(s)
    }
    for (i, v) in values.enumerated() {
      let n = Int32(i + 1)
      switch v {
      case .int(let x): sqlite3_bind_int64(s, n, Int64(x))
      case .text(let x): sqlite3_bind_text(s, n, x, -1, Self.transient)
      case .double(let x): sqlite3_bind_double(s, n, x)
      }
    }
    while true {
      switch sqlite3_step(s) {
      case SQLITE_ROW: try row(Row(s: s))
      case SQLITE_DONE: return
      default: throw failure()
      }
    }
  }

  package func run(_ sql: String, _ values: [Value] = [], row: (Row) throws -> Void = { _ in }) throws {
    try run(prepare(sql), values, row: row)
  }

  func transaction(_ body: () throws -> Void) throws {
    try run("BEGIN IMMEDIATE")
    do {
      try body()
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }
}

/// Walrus's own record of token usage. It keeps one row per model request, not per file,
/// because agents delete old logs (Claude after 30 days) and copy past requests into the logs
/// of resumed sessions. Holds counts, models and project names only, never any conversation.
package final class TokenLedger: @unchecked Sendable {
  /// How far into a log the ledger has read, and what the reader needs to carry on from there.
  struct Source: Equatable {
    var path: String
    var size: Int
    var modified: Double
    var offset = 0
    var state = TokenLogState()
  }

  private let db: SQLiteFile
  private let lock = NSLock()

  package init(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if try Self.isDamaged(url) {
      // Kept, not deleted: it may hold the only record of logs that are gone.
      let stamp = Int(Date().timeIntervalSince1970)
      try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("damaged-\(stamp)"))
      for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + end) }
    }
    db = try SQLiteFile(url.path)
    try db.run("PRAGMA journal_mode=WAL")
    try db.run("PRAGMA synchronous=NORMAL")
    try db.run(
      """
      CREATE TABLE IF NOT EXISTS requests(key INTEGER PRIMARY KEY, time INTEGER NOT NULL, agent TEXT NOT NULL,
        model TEXT NOT NULL, project TEXT NOT NULL, fast INTEGER NOT NULL, input INTEGER NOT NULL,
        cached INTEGER NOT NULL, write INTEGER NOT NULL, write_hour INTEGER NOT NULL, output INTEGER NOT NULL)
      """)
    try db.run(
      """
      CREATE TABLE IF NOT EXISTS sources(id TEXT PRIMARY KEY, path TEXT NOT NULL, size INTEGER NOT NULL,
        modified REAL NOT NULL, offset INTEGER NOT NULL, state TEXT NOT NULL)
      """)
  }

  private static func isDamaged(_ url: URL) throws -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    do {
      try SQLiteFile(url.path).run("SELECT count(*) FROM sqlite_master")
      return false
    } catch let e as SQLiteFile.Failure where e.code == SQLITE_NOTADB || e.code == SQLITE_CORRUPT {
      return true
    }
  }

  func sources() throws -> [String: Source] {
    try lock.withLock {
      var found: [String: Source] = [:]
      try db.run("SELECT id, path, size, modified, offset, state FROM sources") { r in
        found[r.text(0)] = Source(
          path: r.text(1), size: r.int(2), modified: r.double(3), offset: r.int(4),
          state: (try? JSONDecoder().decode(TokenLogState.self, from: Data(r.text(5).utf8))) ?? TokenLogState())
      }
      return found
    }
  }

  /// Saves a log's requests and how far it was read together, so a crash repeats work
  /// instead of losing or doubling it.
  func save(_ events: [TokenEvent], retracted: Set<String> = [], agent: String, id: String, source: Source) throws {
    let state = String(decoding: try JSONEncoder().encode(source.state), as: UTF8.self)
    try lock.withLock {
      try db.transaction {
        // An answer is logged several times as it streams in, with growing counts.
        let insert = try db.prepare(
          """
          INSERT INTO requests(key, time, agent, model, project, fast, input, cached, write, write_hour, output)
          VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(key) DO UPDATE SET
            input=max(input, excluded.input), cached=max(cached, excluded.cached), write=max(write, excluded.write),
            write_hour=max(write_hour, excluded.write_hour), output=max(output, excluded.output),
            fast=max(fast, excluded.fast)
          """)
        for e in events {
          let t = e.tokens
          try db.run(insert, [
            .int(Self.hash("\(agent):\(e.key)")), .int(Int(e.date.timeIntervalSince1970)), .text(agent), .text(e.model),
            .text(e.project), .int(e.fast ? 1 : 0), .int(t.input), .int(t.cached), .int(t.cacheWrite),
            .int(t.cacheWriteHour), .int(t.output),
          ])
        }
        for key in retracted { try db.run("DELETE FROM requests WHERE key=?", [.int(Self.hash("\(agent):\(key)"))]) }
        try db.run(
          "INSERT OR REPLACE INTO sources(id, path, size, modified, offset, state) VALUES(?,?,?,?,?,?)",
          [.text(id), .text(source.path), .int(source.size), .double(source.modified), .int(source.offset), .text(state)])
      }
    }
  }

  package func rows(calendar: Calendar = .current) throws -> [TokenUsageRow] {
    let tiers = ModelPrice.promptTiers
    let tier = "CASE " + tiers.reversed().map { "WHEN input+cached+write+write_hour > \($0) THEN \($0) " }.joined() + "ELSE 0 END"
    return try lock.withLock {
      var rows: [TokenUsageRow] = []
      var days: [String: Date] = [:]
      try db.run(
        """
        SELECT date(time,'unixepoch','localtime') AS day, agent, model, project, fast, \(tier) AS tier,
          sum(input), sum(cached), sum(write), sum(write_hour), sum(output)
        FROM requests GROUP BY 1,2,3,4,5,6
        """
      ) { r in
        let name = r.text(0)
        let parts = name.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return }
        let day = days[name] ?? calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        guard let day else { return }
        days[name] = day
        rows.append(TokenUsageRow(
          day: day, agent: r.text(1), model: r.text(2), project: r.text(3), fast: r.int(4) == 1, promptAbove: r.int(5),
          tokens: TokenCounts(
            input: r.int(6), cached: r.int(7), cacheWrite: r.int(8), cacheWriteHour: r.int(9), output: r.int(10))))
      }
      return rows
    }
  }

  /// FNV-1a. `Hasher` is seeded per launch, and these are stored.
  private static func hash(_ s: String) -> Int {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
    return Int(Int64(bitPattern: h))
  }
}
