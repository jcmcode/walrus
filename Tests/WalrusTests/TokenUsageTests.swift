import Foundation
import WalrusCore

func tokenUsageTests(_ t: T) throws {
  func near(_ a: Double?, _ b: Double, line: UInt = #line) { t.expect(abs((a ?? -1) - b) < 1e-9, "\(a ?? -1) != \(b)", line: line) }
  let m = 1_000_000

  // Prices: each kind of token at its own rate.
  let now = Date(timeIntervalSince1970: 1_797_940_800)  // 2026-12-22 12:00 UTC
  let opus = ModelPrice.of("claude-opus-5-6", on: now)
  near(opus?.cost(TokenCounts(input: m)), 4)
  near(opus?.cost(TokenCounts(cached: m)), 0.2)
  near(opus?.cost(TokenCounts(cacheWrite: m)), 5)
  near(opus?.cost(TokenCounts(cacheWriteHour: m)), 8)
  near(opus?.cost(TokenCounts(output: m)), 20)
  near(opus?.cost(TokenCounts(input: m, output: m), fast: true), 48)
  // Long prompts: only past the model's own threshold.
  let haiku = ModelPrice.of("claude-haiku-5-5", on: now), sol = ModelPrice.of("gpt-6.2-sol", on: now)
  near(haiku?.cost(TokenCounts(input: m, cached: m, output: m)), 0.61)
  near(haiku?.cost(TokenCounts(input: m, cached: m, output: m), promptAbove: 100_000), 3.05)
  near(sol?.cost(TokenCounts(input: m, output: m), promptAbove: 200_000), 12)
  near(sol?.cost(TokenCounts(input: m, output: m), promptAbove: 272_000), 19)
  near(ModelPrice.of("gpt-5.5", on: now)?.cost(TokenCounts(input: m), fast: true), 12.5)
  near(ModelPrice.of("gemini-3.8-flash", on: now)?.cost(TokenCounts(input: m)), 0.75)
  near(ModelPrice.of("gemini-3.8-flash", on: now.addingTimeInterval(20 * 86400))?.cost(TokenCounts(input: m)), 1.5)
  t.expect(ModelPrice.of("codex-auto-review", on: now) == nil)

  // Names
  t.eq(TokenUsageText.model("claude-opus-5-5"), "Claude Opus 5.5")
  t.eq(TokenUsageText.model("claude-opus-5"), "Claude Opus 5")
  t.eq(TokenUsageText.model("gpt-6.3-astra"), "GPT-6.3 Astra")
  t.eq(TokenUsageText.model("gemini-4-neon"), "Gemini 4 Neon")
  t.eq(TokenLogs.canonical("claude-haiku-4-5-20251001"), "claude-haiku-4-5")
  t.eq(TokenLogs.canonical("claude-opus-5-5-high", dropEffort: true), "claude-opus-5-5")
  t.eq(TokenLogs.canonical("gpt-5.1-codex-max"), "gpt-5.1-codex-max")
  t.eq(TokenUsageText.tokens(950), "950")
  t.eq(TokenUsageText.tokens(12_340), "12.3K")
  t.eq(TokenUsageText.tokens(999_960), "1.0M")
  t.eq(TokenUsageText.tokens(51_200_000_000), "51.2B")
  t.eq(TokenUsageText.dollars(0), "$0.00")
  t.eq(TokenUsageText.dollars(0.004), "<$0.01")
  t.eq(TokenUsageText.dollars(12.346), "$12.35")
  t.eq(TokenUsageText.dollars(12_345.6), "$12,346")
  t.eq(TokenUsageText.project("/Users/dev/Projects/site"), "site")
  t.eq(TokenUsageText.project("/Users/dev/Projects/site.worktrees/fix/web"), "site")
  t.eq(TokenUsageText.project("/Users/dev/Projects/site/.claude/worktrees/fix"), "site")
  t.eq(TokenUsageText.project(Paths.home), "Home folder")

  // Report
  var cal = Calendar(identifier: .gregorian)
  cal.timeZone = TimeZone(identifier: "UTC")!
  func day(_ back: Int) -> Date { cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: now))! }
  let rows = [
    TokenUsageRow(day: day(0), agent: "codex", model: "gpt-6.2-sol", project: "a", tokens: .init(input: m)),
    TokenUsageRow(day: day(0), agent: "claude", model: "claude-opus-5-6", project: "a", tokens: .init(output: m)),
    TokenUsageRow(day: day(6), agent: "agy", model: "claude-opus-5-6", project: "b", tokens: .init(input: m)),
    TokenUsageRow(day: day(7), agent: "codex", model: "codex-auto-review", project: "b", tokens: .init(input: 5 * m)),
    TokenUsageRow(day: day(400), agent: "claude", model: "claude-opus-5", project: "c", tokens: .init(input: m)),
  ]
  let week = TokenUsageReport(rows, range: .week, now: now, calendar: cal)
  near(week.cost, 26)
  t.eq(week.tokens.total, 3 * m)
  t.eq(week.unpriced, [])
  t.eq(week.bars.filter { $0.start == day(0) }.map(\.agent), week.agents.filter { $0 != "agy" })
  t.eq(week.groups(by: .model).map(\.id), ["claude-opus-5-6", "gpt-6.2-sol"])
  t.eq(week.groups(by: .model).first?.agent, "agy")  // a tie goes by name, so rows don't flicker
  t.eq(week.groups(by: .project).map(\.id), ["a", "b"])
  t.eq(week.span.lowerBound, day(6))
  let month = TokenUsageReport(rows, range: .month, now: now, calendar: cal)
  near(month.cost, 26)  // the unpriced model adds tokens but no cost
  t.eq(month.unpriced, ["codex-auto-review"])
  t.eq(month.groups(by: .model).last?.cost, nil)
  t.eq(month.unit, .day)
  t.eq(TokenUsageReport(rows, range: .quarter, now: now, calendar: cal).unit, .weekOfYear)
  let all = TokenUsageReport(rows, range: .all, now: now, calendar: cal)
  t.eq(all.unit, .month)
  near(all.cost, 31)
  t.expect(TokenUsageReport([], range: .all, now: now, calendar: cal).isEmpty)
}

func tokenImportTests(_ t: T) throws {
  try withDirectory("tokens") { dir in
    let home = dir.appendingPathComponent("home")
    let claude = home.appendingPathComponent(".claude/projects/p"), codex = home.appendingPathComponent(".codex/sessions/2026")
    let agy = home.appendingPathComponent(".gemini/antigravity-cli/conversations")
    for d in [claude, codex, agy] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    func write(_ url: URL, _ lines: [String], end: String = "\n") throws {
      try (lines.joined(separator: "\n") + end).write(to: url, atomically: false, encoding: .utf8)
    }
    let ledger = try TokenLedger(dir.appendingPathComponent("support/usage.sqlite"))
    var importer = TokenImporter(home: home, zstd: nil)
    func tokens(_ agent: String) throws -> TokenCounts {
      try ledger.rows().filter { $0.agent == agent }.reduce(into: TokenCounts()) { $0 += $1.tokens }
    }

    // Claude: one answer on two lines with growing output, and a copy in a resumed session.
    func answer(_ id: String, output: Int, cwd: String = "/x/site", model: String = "claude-opus-5-6") -> String {
      """
      {"type":"assistant","cwd":"\(cwd)","timestamp":"2026-12-20T10:00:00.123Z","message":{"id":"\(id)","model":"\(model)",\
      "usage":{"input_tokens":2,"cache_creation_input_tokens":30,"cache_read_input_tokens":100,"output_tokens":\(output),\
      "cache_creation":{"ephemeral_1h_input_tokens":10,"ephemeral_5m_input_tokens":20}}}}
      """
    }
    let first = claude.appendingPathComponent("one.jsonl")
    try write(first, [
      #"{"type":"user","cwd":"/x/site","message":{"content":"\"usage\" \"assistant\""}}"#,
      answer("m1", output: 1), answer("m1", output: 50, cwd: "/x/site/deep"), answer("m0", output: 9, model: "<synthetic>"),
      "not json \"usage\" \"assistant\"",
    ])
    try write(claude.appendingPathComponent("two.jsonl"), [answer("m1", output: 50), answer("m2", output: 5)])
    t.eq(try importer.run(ledger), .init())
    t.eq(try tokens("claude"), TokenCounts(input: 4, cached: 200, cacheWrite: 40, cacheWriteHour: 20, output: 55))
    t.eq(Set(try ledger.rows().map(\.project)), ["site"])

    // A half-written line waits for the rest, and nothing is counted twice.
    let more = answer("m3", output: 7)
    let handle = try FileHandle(forWritingTo: first)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(more.prefix(80).utf8))
    _ = try importer.run(ledger)
    t.eq(try tokens("claude").output, 55)
    try handle.write(contentsOf: Data((more.dropFirst(80) + "\n").utf8))
    try handle.close()
    _ = try importer.run(ledger)
    t.eq(try tokens("claude").output, 62)
    // Usage outlives the log it came from.
    try FileManager.default.removeItem(at: first)
    _ = try importer.run(ledger)
    t.eq(try tokens("claude").output, 62)

    // Codex: repeated totals in an old log; records win in a new one that has both.
    let meta = #"{"timestamp":"2026-12-20T10:00:00Z","type":"session_meta","payload":{"cwd":"/x/api"}}"#
    let turn = #"{"timestamp":"2026-12-20T10:00:00Z","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}"#
    func usage(_ n: Int) -> String {
      #"{"input_tokens":\#(n),"cached_input_tokens":\#(n / 2),"cache_write_input_tokens":0,"output_tokens":10,"total_tokens":\#(n + 10)}"#
    }
    func count(_ n: Int, total: Int) -> String {
      #"{"timestamp":"2026-12-20T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":\#(usage(n)),"total_token_usage":{"total_tokens":\#(total)}}}}"#
    }
    func record(_ n: Int, total: Int) -> String {
      #"{"timestamp":"2026-12-20T10:00:00Z","type":"token_usage_record","payload":{"model":"gpt-6.2-sol","usage":\#(usage(n)),"thread_token_usage":{"total_tokens":\#(total)}}}"#
    }
    let old = codex.appendingPathComponent("rollout-a.jsonl")
    try write(old, [meta, turn, #"{"type":"event_msg","payload":{"type":"token_count","info":null}}"#,
      count(100, total: 110), count(100, total: 110), count(200, total: 320)])
    try write(codex.appendingPathComponent("rollout-b.jsonl"),
      [meta, turn, count(100, total: 110), record(100, total: 110), record(40, total: 160), count(40, total: 155)])
    _ = try importer.run(ledger)
    t.eq(try tokens("codex"), TokenCounts(input: 220, cached: 220, output: 40))
    t.eq(Set(try ledger.rows().filter { $0.agent == "codex" }.map(\.project)), ["api"])

    // A continued session repeats the last count of the one before it: dropped when its total
    // is too large for one response, and taken back when the first record adds to it, even in
    // a later run. An old log with a single response still counts.
    let priority = #"{"timestamp":"2026-12-20T10:00:00Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}"#
    let resumed = codex.appendingPathComponent("rollout-d.jsonl")
    try write(resumed, [meta, turn, count(100, total: 110)])
    try write(codex.appendingPathComponent("rollout-e.jsonl"), [meta, turn, count(100, total: 900), count(20, total: 930)])
    _ = try importer.run(ledger)
    t.eq(try tokens("codex"), TokenCounts(input: 280, cached: 280, output: 60))
    try write(resumed, [meta, turn, count(100, total: 110), priority, record(20, total: 140), count(20, total: 140)])
    _ = try importer.run(ledger)
    t.eq(try tokens("codex"), TokenCounts(input: 240, cached: 240, output: 60))
    t.eq(try ledger.rows().filter(\.fast).map(\.tokens), [TokenCounts(input: 10, cached: 10, output: 10)])
    // A log replaced by a longer one is read from the start.
    try [meta, turn, record(20, total: 30), record(20, total: 60), record(20, total: 90), record(20, total: 120)]
      .joined(separator: "\n").appending("\n").write(to: resumed, atomically: true, encoding: .utf8)
    _ = try importer.run(ledger)
    t.eq(try tokens("codex").output, 100)

    // Codex compresses old logs: one already read needs nothing more, a new one needs zstd.
    try FileManager.default.moveItem(at: old, to: URL(fileURLWithPath: old.path + ".zst"))
    t.eq(try importer.run(ledger).needZstd, 0)
    try Data("x".utf8).write(to: codex.appendingPathComponent("rollout-c.jsonl.zst"))
    t.eq(try importer.run(ledger).needZstd, 1)
    t.eq(try tokens("codex").output, 100)
    // A decompressor that fails is reported and retried, and saves nothing.
    importer.zstd = "/usr/bin/false"
    t.eq(try importer.run(ledger).failed, 2)
    t.eq(try importer.run(ledger).failed, 2)
    t.eq(try tokens("codex").output, 100)

    // Antigravity: protobuf rows in SQLite.
    func varint(_ v: Int) -> [UInt8] { v < 128 ? [UInt8(v)] : [UInt8(v & 127 | 128)] + varint(v >> 7) }
    func num(_ f: Int, _ v: Int) -> [UInt8] { varint(f << 3) + varint(v) }
    func msg(_ f: Int, _ b: [UInt8]) -> [UInt8] { varint(f << 3 | 2) + varint(b.count) + b }
    func hex(_ b: [UInt8]) -> String { "x'" + b.map { String(format: "%02x", $0) }.joined() + "'" }
    let request = msg(1, msg(4, num(2, 600) + num(3, 178) + num(5, 14_000) + num(9, 39)) + msg(19, Array("gemini-4-neon-high".utf8)))
    // In WAL mode and closed, like every conversation that isn't running.
    var db: SQLiteFile? = try SQLiteFile(agy.appendingPathComponent("c.db").path)
    try db?.run("PRAGMA journal_mode=WAL")
    for sql in [
      "CREATE TABLE trajectory_metadata_blob(id TEXT, data BLOB)", "CREATE TABLE steps(idx INTEGER, metadata BLOB)",
      "CREATE TABLE gen_metadata(idx INTEGER, data BLOB)",
      "INSERT INTO trajectory_metadata_blob VALUES('main', \(hex(msg(1, msg(1, Array("file:///x/my%20app".utf8))) + msg(2, num(1, 1_797_700_000)))))",
      "INSERT INTO steps VALUES(4, \(hex(msg(1, num(1, 1_797_800_000)))))",
      "INSERT INTO gen_metadata VALUES(0, \(hex(request + msg(2, [4, 5]))))", "INSERT INTO gen_metadata VALUES(1, x'ffff')",
    ] { try db?.run(sql) }
    db = nil
    // Apple's SQLite leaves these behind, agy's own doesn't.
    for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: agy.appendingPathComponent("c.db").path + end) }
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: agy.path)
    t.eq(try importer.run(ledger).failed, 2)  // still the two compressed logs, not this one
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
    t.eq(try FileManager.default.contentsOfDirectory(atPath: agy.path), ["c.db"])
    let row = try ledger.rows().first { $0.agent == "agy" }
    t.eq(row?.tokens, TokenCounts(input: 600, cached: 14_000, output: 178))
    t.eq(row?.model, "gemini-4-neon")
    t.eq(row?.project, "my app")
    t.eq(row.map { Calendar.current.isDate($0.day, inSameDayAs: Date(timeIntervalSince1970: 1_797_800_000)) }, true)
    // A damaged ledger is set aside and rebuilt.
    let broken = dir.appendingPathComponent("broken/usage.sqlite")
    try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(String(repeating: "not a database ", count: 100).utf8).write(to: broken)
    let rebuilt = try TokenLedger(broken)
    _ = try importer.run(rebuilt)
    t.expect(try !rebuilt.rows().isEmpty)
    t.eq(try FileManager.default.contentsOfDirectory(atPath: broken.deletingLastPathComponent().path).filter { $0.contains("damaged") }.count, 1)
    t.expect(Protobuf(Data([0x0a, 0xff])) == nil && Protobuf(Data([0x09, 1])) == nil, "a cut-off message is refused")
  }
}
