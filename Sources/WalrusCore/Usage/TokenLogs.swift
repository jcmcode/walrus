import Foundation

/// What a log reader carries between the lines of a session, saved so reading can resume.
struct TokenLogState: Codable, Equatable {
  /// The folder the session started in. Later `cd`s don't move it to another project.
  var folder: String?
  var model: String?
  /// Codex: the log has per-response records, so its running totals are ignored.
  var hasRecords: Bool?
  /// Codex: the running total of the log's only `token_count` so far.
  var opening: Int?
  /// Codex: responses are being served at the priority tier.
  var fast: Bool?
  /// Tells a log that was replaced from one that grew.
  var fileID: Int?
}

/// Turns each agent's own session log into token events. Everything is read only. Cursor is
/// missing because neither its local files nor its ACP replies carry token counts.
package enum TokenLogs {
  // MARK: Claude

  /// A line of `~/.claude/projects/**/*.jsonl`. Keyed by message id: one answer spans several
  /// lines, and resumed sessions start with a copy of the old ones.
  static func claude(_ line: UnsafeRawBufferPointer, _ state: inout TokenLogState) -> TokenEvent? {
    guard contains(line, "\"usage\""), contains(line, "\"assistant\""), let o = object(line),
      o["type"] as? String == "assistant", let message = o["message"] as? [String: Any],
      let id = message["id"] as? String, let model = message["model"] as? String, model != "<synthetic>",
      let usage = message["usage"] as? [String: Any], let date = date(o["timestamp"])
    else { return nil }
    if state.folder == nil { state.folder = o["cwd"] as? String }
    let writes = int(usage["cache_creation_input_tokens"])
    let hour = int((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"])
    return TokenEvent(
      key: id, date: date, model: canonical(model), project: TokenUsageText.project(state.folder ?? ""),
      fast: usage["speed"] as? String == "fast",
      tokens: TokenCounts(
        input: int(usage["input_tokens"]), cached: int(usage["cache_read_input_tokens"]),
        cacheWrite: max(0, writes - hour), cacheWriteHour: hour, output: int(usage["output_tokens"])))
  }

  // MARK: Codex

  private static let codexKinds: [StaticString] = [
    "\"token_usage_record\"", "\"token_count\"", "\"turn_context\"", "\"session_meta\"", "\"thread_settings_applied\"",
  ]

  /// A line of a Codex rollout. Newer versions write a `token_usage_record` per response;
  /// older ones only repeat a `token_count` with the session's running total. Both are keyed by
  /// that total, so a log that has both counts each response once.
  ///
  /// A session that continues another opens by repeating that one's last `token_count`, which
  /// must not count again. Its total gives it away, or else the first record does by adding to
  /// it; by then it may be saved, so its key goes in `retracted`.
  static func codex(
    _ line: UnsafeRawBufferPointer, session: String, _ state: inout TokenLogState, retracted: inout Set<String>
  ) -> TokenEvent? {
    // The kind is at the front of the line; most lines are large and irrelevant.
    let head = UnsafeRawBufferPointer(rebasing: line.prefix(300))
    guard codexKinds.contains(where: { contains(head, $0) }),
      let o = object(line), let payload = o["payload"] as? [String: Any]
    else { return nil }
    let usage: [String: Any], total: Int
    switch o["type"] as? String {
    case "session_meta":
      if state.folder == nil { state.folder = payload["cwd"] as? String }
      return nil
    case "turn_context":
      state.model = payload["model"] as? String ?? state.model
      return nil
    case "token_usage_record":
      guard let u = payload["usage"] as? [String: Any], let t = payload["thread_token_usage"] as? [String: Any] else { return nil }
      state.model = payload["model"] as? String ?? state.model
      (usage, total) = (u, int(t["total_tokens"]))
      if state.hasRecords != true, let opening = state.opening, opening != total { retracted.insert("\(session):\(opening)") }
      state.hasRecords = true
      state.opening = nil
    case "event_msg":
      if let settings = payload["thread_settings"] as? [String: Any] {
        state.fast = settings["service_tier"] as? String == "priority"
        return nil
      }
      guard payload["type"] as? String == "token_count", state.hasRecords != true, let info = payload["info"] as? [String: Any],
        let u = info["last_token_usage"] as? [String: Any], let t = info["total_token_usage"] as? [String: Any]
      else { return nil }
      (usage, total) = (u, int(t["total_tokens"]))
      if state.hasRecords == nil {
        state.hasRecords = false
        state.opening = total
        guard total == int(u["total_tokens"]) else { return nil }
      } else if total == state.opening {
        return nil
      } else {
        state.opening = nil
      }
    default: return nil
    }
    guard let date = date(o["timestamp"]), let model = state.model, total > 0 else { return nil }
    // Codex counts cached tokens as part of the input.
    let cached = int(usage["cached_input_tokens"]), write = int(usage["cache_write_input_tokens"])
    return TokenEvent(
      key: "\(session):\(total)", date: date, model: canonical(model), project: TokenUsageText.project(state.folder ?? ""),
      fast: state.fast == true,
      tokens: TokenCounts(
        input: max(0, int(usage["input_tokens"]) - cached - write), cached: cached, cacheWrite: write,
        output: int(usage["output_tokens"])))
  }

  // MARK: Antigravity

  /// Every request in one `~/.gemini/antigravity-cli/conversations/*.db`. Its rows are
  /// protobuf without a published schema; the field numbers were worked out from real
  /// conversations (agy 1.5, Dec 2026), and rows that don't fit are skipped.
  static func antigravity(_ path: String) throws -> [TokenEvent] {
    let db = try SQLiteFile(path, readOnly: true)
    try db.run("BEGIN")  // one view of a conversation that may be running
    let conversation = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    var folder = "", created = 0
    try db.run("SELECT data FROM trajectory_metadata_blob LIMIT 1") { r in
      let d = Protobuf(r.data(0))
      folder = d?.message(1)?.string(1).flatMap { URL(string: $0)?.path } ?? ""
      created = d?.message(2)?.int(1) ?? 0
    }
    var times: [Int: Int] = [:]
    try db.run("SELECT idx, metadata FROM steps") { r in
      times[r.int(0)] = Protobuf(r.data(1))?.message(1)?.int(1)
    }
    var events: [TokenEvent] = []
    try db.run("SELECT idx, data FROM gen_metadata") { r in
      guard let row = Protobuf(r.data(1)), let request = row.message(1), let usage = request.message(4),
        let name = request.string(19)
      else { return }
      let step = row.data(2).flatMap { Protobuf.varints($0).first } ?? row.int(2)
      let time = step.flatMap { times[$0] } ?? created
      // Outside 2020-2100 the field isn't the time after all.
      guard (1_577_836_800..<4_102_444_800).contains(time) else { return }
      events.append(TokenEvent(
        key: "\(conversation):\(r.int(0))", date: Date(timeIntervalSince1970: Double(time)),
        model: canonical(name, dropEffort: true), project: TokenUsageText.project(folder),
        tokens: TokenCounts(input: int(usage.int(2)), cached: int(usage.int(5)), output: int(usage.int(3)))))
    }
    return events
  }

  // MARK: Parsing

  private static let effortSuffixes: Set<Substring> = ["minimal", "low", "medium", "high", "xhigh", "max"]

  /// The name prices are listed under: no release date, and for Antigravity no effort level
  /// ("claude-opus-5-5-high").
  package static func canonical(_ model: String, dropEffort: Bool = false) -> String {
    var parts = model.split(separator: "-")
    if parts.count > 1, let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) { parts.removeLast() }
    if dropEffort, parts.count > 1, let last = parts.last, effortSuffixes.contains(last) {
      parts.removeLast()
    }
    return parts.joined(separator: "-")
  }

  private static func contains(_ line: UnsafeRawBufferPointer, _ word: StaticString) -> Bool {
    guard let base = line.baseAddress else { return false }
    return memmem(base, line.count, word.utf8Start, word.utf8CodeUnitCount) != nil
  }

  private static func object(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
    guard let base = line.baseAddress else { return nil }
    let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  /// Counts are never negative, and a wild one must not overflow the sums.
  private static func int(_ v: Any?) -> Int { min(max(0, (v as? NSNumber)?.intValue ?? 0), 1_000_000_000) }

  static func parseISO8601(_ s: String) -> Date? {
    (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
      ?? (try? Date(s, strategy: Date.ISO8601FormatStyle()))
  }

  private static func date(_ v: Any?) -> Date? {
    (v as? String).flatMap(parseISO8601)
  }
}

/// Just enough protobuf to pick numbered fields out of a message.
package struct Protobuf {
  private var ints: [Int: Int] = [:]
  private var blobs: [Int: Data] = [:]

  package init?(_ data: Data) {
    let b = [UInt8](data)
    var i = 0
    while i < b.count {
      guard let tag = Self.varint(b, &i) else { return nil }
      let field = tag >> 3
      switch tag & 7 {
      case 0:
        guard let v = Self.varint(b, &i) else { return nil }
        if ints[field] == nil { ints[field] = v }
      case 1: i += 8
      case 2:
        guard let n = Self.varint(b, &i), n >= 0, n <= b.count - i else { return nil }
        if blobs[field] == nil { blobs[field] = Data(b[i..<(i + n)]) }
        i += n
      case 5: i += 4
      default: return nil
      }
    }
    guard i == b.count else { return nil }
  }

  func int(_ field: Int) -> Int? { ints[field] }
  func data(_ field: Int) -> Data? { blobs[field] }
  func string(_ field: Int) -> String? { blobs[field].flatMap { String(data: $0, encoding: .utf8) } }
  func message(_ field: Int) -> Protobuf? { blobs[field].flatMap { Protobuf($0) } }

  static func varints(_ data: Data) -> [Int] {
    let b = [UInt8](data)
    var i = 0, found: [Int] = []
    while i < b.count, let v = varint(b, &i) { found.append(v) }
    return found
  }

  private static func varint(_ b: [UInt8], _ i: inout Int) -> Int? {
    var v: UInt64 = 0, shift: UInt64 = 0
    while i < b.count, shift < 64 {
      let c = b[i]
      i += 1
      v |= UInt64(c & 127) << shift
      if c < 128 { return Int(truncatingIfNeeded: v) }
      shift += 7
    }
    return nil
  }
}
