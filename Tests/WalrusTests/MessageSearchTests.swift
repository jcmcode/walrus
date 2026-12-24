import Foundation
import WalrusCore

/// A folder of transcripts and an index over them.
private struct Library {
  let store: Store
  let index: MessageIndex
  let url: URL

  init(_ dir: URL) {
    store = makeStore(in: dir)
    url = MessageIndex.url(beside: store.stateURL, isolated: true)!
    index = MessageIndex(url)
  }

  func save(_ thread: ThreadInfo, _ items: [ChatItem]) {
    store.saveTranscript(thread.id, items)
    store.flush()
  }

  @discardableResult
  func sync(_ threads: [ThreadInfo], skipping: Set<UUID> = [], index other: MessageIndex? = nil) throws -> Int {
    let chats = MessageSearch.chats(in: threads, project: nil)
    return try (other ?? index).sync(store.threadsDir, chats: Set(chats.map(\.id)), skipping: skipping)
  }

  func hits(_ query: String, _ threads: [ThreadInfo], project: UUID? = nil, live: [UUID: [ChatItem]] = [:], limit: Int = 8)
    -> [MessageSearch.Hit]
  {
    MessageSearch.hits(
      query, chats: MessageSearch.chats(in: threads, project: project), index: index, live: live, limit: limit)
  }
}

private extension JSONEncoder {
  static var iso: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }
}

private func chat(_ title: String, in project: UUID = UUID()) -> ThreadInfo {
  ThreadInfo(projectID: project, agent: "claude", title: title, cwd: "/tmp/example")
}

private func said(_ id: String, _ text: String, _ kind: ChatItem.Kind = .assistant, at seconds: Double = 0) -> ChatItem {
  ChatItem(id: id, kind: kind, text: text, date: Date(timeIntervalSince1970: 1_700_000_000 + seconds))
}

func messageSearchMatchTests(_ t: T) throws {
  try withDirectory("message-match") { dir in
    let library = Library(dir)
    let a = chat("A")
    let texts = [
      "u": "Why does the Retry-Backoff stall?", "q": #"He said "ship it" twice"#, "star": "glob is src/*.swift here",
      "minus": "pass --no-verify -x", "colon": "title: walrus AND NOT (this OR that)", "accent": "Ein Café in München",
      "cjk": "検索インデックスを作る", "ko": "한국어 검색 기능", "ru": "Поиск по Сообщениям", "emoji": "done 👩‍👩‍👧 party",
      "percent": "100% of_it \\ done", "nul": "before\0after nul",
    ]
    var items = texts.map { said($0.key, $0.value) }
    items += [
      said("err", "Connection refused loudly", .error), said("note", "Switched agents quietly", .info),
      said("think", "secretthought", .thought),
      ChatItem(
        id: "tool", kind: .tool,
        tool: ToolInfo(id: "tool", title: "tooltitle", status: "completed", content: [.text("tooloutput")])),
    ]
    library.save(a, items)
    t.eq(try library.sync([a]), 1)

    /// The saved index, the open chat and the find bar have to agree about every query.
    func check(_ query: String, _ expected: [String], line: UInt = #line) {
      let saved = library.hits(query, [a]), live = library.hits(query, [a], live: [a.id: items])
      t.eq(saved.map(\.count), expected.isEmpty ? [] : [expected.count], line: line)
      t.eq(live.map(\.count), saved.map(\.count), line: line)
      t.expect(saved.allSatisfy { expected.contains($0.item) }, "\(query) → \(saved.map(\.item))", line: line)
      t.eq(
        Set(TranscriptSearch.matches(items: items, query: query).map(\.id)).subtracting(["tool", "think"]), Set(expected),
        line: line)
    }
    check("retry-backoff", ["u"])
    check("try-back", ["u"])  // inside a word
    check("backoff retry", [])  // a phrase, not a set of words
    check(#""ship it""#, ["q"])
    check(#"said ""#, ["q"])
    check("*.swift", ["star"])
    check("retr*", [])
    check("--no-verify", ["minus"])
    check("-x\"", [])
    check("title:", ["colon"])
    check("AND NOT (", ["colon"])
    check("text:walrus", [])
    check("cafe", ["accent"])
    check("MÜNCHEN", ["accent"])
    check("cafe\u{301}", ["accent"])
    check("インデックス", ["cjk"])
    check("検索", ["cjk"])
    check("검색", ["ko"])
    check("сообщениям", ["ru"])
    check("👩‍👩‍👧", ["emoji"])
    check("100%", ["percent"])
    check("of_it \\", ["percent"])
    check("refused", ["err"])
    check("switched", ["note"])
    check("nowhere to be found", [])
    t.eq(library.hits("after nul", [a]).map(\.item), ["nul"])
    // Tool output, tool titles and thinking are not messages.
    for query in ["tooloutput", "tooltitle", "secretthought"] {
      t.eq(library.hits(query, [a]), [])
      t.eq(library.hits(query, [a], live: [a.id: items]), [])
    }
    // Too short to mean anything, except in scripts where two characters are a word.
    for query in ["", "u", "re", "é1"] { t.expect(!MessageSearch.isSearchable(query), query) }
    for query in ["ret", "検索", "검색"] { t.expect(MessageSearch.isSearchable(query), query) }
    t.eq(library.hits("re", [a]), [])
  }
}

func messageSearchRankTests(_ t: T) throws {
  try withDirectory("message-rank") { dir in
    let library = Library(dir)
    let here = UUID(), elsewhere = UUID()
    let old = chat("old", in: here), recent = chat("recent", in: here), other = chat("other", in: elsewhere)
    library.save(old, [said("1", "a lantern", at: 10)])
    // The word itself beats a later word it is only part of; the count has both.
    library.save(recent, [
      said("whole", "one Lantern, lit", at: 100), said("later", "lanterns everywhere", at: 200), said("none", "dark", at: 300),
    ])
    library.save(other, [said("3", "lantern", at: 900), said("4", "the lantern again", at: 901)])
    let all = [old, recent, other]
    try library.sync(all)

    let hits = library.hits("lantern", all, project: here)
    t.eq(hits.map(\.chat.id), [recent.id, old.id, other.id])
    t.eq(hits.map(\.item), ["whole", "1", "4"])
    t.eq(hits.map(\.count), [2, 1, 2])
    t.eq(library.hits("lantern", all, project: elsewhere).map(\.chat.id), [other.id, recent.id, old.id])
    t.eq(library.hits("lantern", all, project: here, limit: 2).map(\.chat.id), [recent.id, old.id])
    // Messages of the same second (a replayed transcript): the one further down is later.
    let replayed = chat("replayed")
    library.save(replayed, (1...3).map { said("r\($0)", "harbour \($0)") })
    try library.sync(all + [replayed])
    t.eq(library.hits("harbour", all + [replayed]).map(\.item), ["r3"])
  }
}

func messageSearchSnippetTests(_ t: T) throws {
  func snippet(_ text: String, _ query: String) throws -> String {
    let hit = MessageSearch.hits(
      query, chats: [.init(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, root: UUID(), current: true, archived: false)],
      index: nil, live: [UUID(uuidString: "00000000-0000-0000-0000-000000000001")!: [said("m", text)]]
    ).first
    return hit?.snippet ?? "(none)"
  }
  t.eq(try snippet("needle", "needle"), "needle")
  t.eq(try snippet("one\n\n  two\tneedle\nthree", "needle"), "one two needle three")
  let words = (1...200).map { "word\($0)" }.joined(separator: " ")
  let long = try snippet(words + " needle " + words, "needle")
  t.expect(long.hasPrefix("…word") && long.hasSuffix("…"), long)
  t.expect(long.count <= 165, "\(long.count)")
  // Near the front, or a narrow row would cut it off.
  t.expect((MessageSearch.range(of: "needle", in: long)?.location ?? .max) <= 34, long)
  // Whole at either end, and in one unbroken run.
  t.expect(try snippet("needle " + words, "needle").hasPrefix("needle word1"))
  t.expect(try snippet(words + " needle", "needle").hasSuffix("word200 needle"))
  let unbroken = try snippet(String(repeating: "x", count: 5000) + "needle" + String(repeating: "y", count: 5000), "needle")
  t.expect(unbroken.contains("needle") && unbroken.count <= 165, unbroken)
  // An emoji on either edge is kept whole.
  let family = "👩‍👩‍👧"
  let edges = try snippet(String(repeating: family, count: 60) + "needle" + String(repeating: family, count: 60), "needle")
  t.expect(edges.filter { $0 != "…" }.replacingOccurrences(of: "needle", with: "").allSatisfy { String($0) == family }, edges)
  // A query longer than a snippet is still shown to its end.
  let query = String(words.prefix(400))
  t.expect(MessageSearch.range(of: query, in: try snippet("intro " + words, query)) != nil)
}

func messageSearchChatTests(_ t: T) throws {
  try withDirectory("message-chats") { dir in
    let library = Library(dir)
    let project = UUID()
    let open = chat("open", in: project)
    var archived = chat("archived", in: project)
    archived.archived = true
    var planner = chat("planner", in: project), status = chat("status", in: project)
    planner.isRamblePlanner = true
    status.isStatusAgent = true
    func child(_ title: String, of parent: ThreadInfo) -> ThreadInfo {
      ThreadInfo(projectID: project, agent: "codex", title: title, cwd: "/tmp/example", parentThreadID: parent.id)
    }
    let sub = child("sub", of: open)
    let nested = child("nested", of: sub), shelved = child("shelved", of: archived), helper = child("helper", of: planner)
    let orphan = child("orphan", of: chat("deleted"))
    let all = [open, archived, planner, status, sub, nested, shelved, helper, orphan]
    for thread in all { library.save(thread, [said("m", "shared phrase from \(thread.title)")]) }
    try library.sync(all)

    let found = Dictionary(uniqueKeysWithValues: library.hits("shared phrase", all, limit: 50).map { ($0.chat.id, $0.chat) })
    t.eq(Set(found.keys), [open.id, archived.id, sub.id, nested.id, shelved.id, orphan.id])
    // Hidden helpers aren't merely filtered out of results: their text is never stored.
    t.eq(library.index.matchCount("phrase from"), 6)
    t.eq(found[nested.id]?.root, open.id)
    t.eq(found[shelved.id]?.root, archived.id)
    t.eq(found[orphan.id]?.root, orphan.id)
    t.eq(Set(found.values.filter(\.archived).map(\.id)), [archived.id, shelved.id])

    // A damaged index of threads can loop.
    var x = chat("x"), y = chat("y")
    x.parentThreadID = y.id
    y.parentThreadID = x.id
    t.eq(MessageSearch.chats(in: [x, y], project: nil).count, 2)
  }
}

func messageSearchUpdateTests(_ t: T) throws {
  try withDirectory("message-update") { dir in
    let library = Library(dir)
    let a = chat("a"), b = chat("b")
    library.save(a, [said("1", "first draft")])
    library.save(b, [said("1", "untouched words")])
    t.eq(try library.sync([a, b]), 2)
    t.eq(try library.sync([a, b]), 0)

    library.save(a, [said("1", "second draft"), said("2", "with an addition")])
    // An open chat that is still writing is searched as it is and read when it settles.
    t.eq(try library.sync([a, b], skipping: [a.id]), 0)
    let typing = [said("1", "second draft"), said("3", "not saved yet")]
    t.eq(library.hits("not saved", [a, b], live: [a.id: typing]).map(\.item), ["3"])
    t.eq(library.hits("first draft", [a, b], live: [a.id: typing]), [])
    // One that is still loading has no messages of its own to go by.
    t.eq(library.hits("first draft", [a, b], live: [a.id: []]).map(\.item), ["1"])
    t.eq(try library.sync([a, b]), 1)
    t.eq(library.hits("first draft", [a, b]), [])
    t.eq(library.hits("addition", [a, b]).map(\.item), ["2"])

    // The index survives a relaunch without reading anything again.
    let again = MessageIndex(library.url)
    t.eq(try library.sync([a, b], index: again), 0)
    t.eq(again.matchCount("untouched"), 1)
    let mode = try FileManager.default.attributesOfItem(atPath: library.url.path)[.posixPermissions] as? Int
    t.eq(mode, 0o600)

    // Deleted from the app, and deleted only on disk. Neither leaves its words in the file.
    t.eq(try library.sync([b]), 1)
    t.eq(library.index.matchCount("addition"), 0)
    library.store.deleteTranscript(b.id)
    library.store.flush()
    t.eq(try library.sync([b]), 1)
    t.eq(library.index.matchCount("untouched"), 0)
    let bytes = try Data(contentsOf: library.url)
    for words in ["untouched words", "with an addition"] { t.expect(bytes.range(of: Data(words.utf8)) == nil, words) }

    // A transcript that can't be read is passed over once, not on every pass, and the rest go on.
    library.save(a, [said("1", "still here")])
    try Data("[{\"kind\":".utf8).write(to: library.store.threadsDir.appendingPathComponent("\(b.id.uuidString).json"))
    t.eq(try library.sync([a, b]), 1)
    t.eq(library.hits("still here", [a, b]).count, 1)
    try Data("[{\"kind\":".utf8).write(to: library.store.threadsDir.appendingPathComponent("\(a.id.uuidString).json"))
    t.eq(try library.sync([a, b]), 0)
    t.eq(library.hits("still here", [a, b]).count, 1)  // what it said before still stands
    library.save(a, [said("1", "whole again")])
    t.eq(try library.sync([a, b]), 1)
    t.eq(library.index.matchCount("still here"), 0)

    // One bad row is only itself.
    let rows = try JSONEncoder.iso.encode([said("1", "good before"), said("2", "good after")])
    var json = try JSONSerialization.jsonObject(with: rows) as! [Any]
    json.insert(["id": "x", "kind": "assistant", "date": "2024-01-01T00:00:00Z"], at: 1)  // no text
    json.insert(["id": "y", "kind": "assistant", "text": "good undated", "date": "yesterday"], at: 1)
    json.insert("not a row", at: 1)
    try JSONSerialization.data(withJSONObject: json)
      .write(to: library.store.threadsDir.appendingPathComponent("\(a.id.uuidString).json"))
    t.eq(try library.sync([a, b]), 1)
    t.eq(library.index.matchCount("good "), 2)

    // Two saves of one size within what a `Double` can tell apart.
    let file = library.store.threadsDir.appendingPathComponent("\(a.id.uuidString).json").path
    func touch(_ nanoseconds: Int) {
      let time = timespec(tv_sec: 1_800_000_000, tv_nsec: nanoseconds)
      utimensat(AT_FDCWD, file, [time, time], 0)
    }
    touch(500_000_000)
    t.eq(try library.sync([a, b]), 1)
    touch(500_000_050)
    t.eq(try library.sync([a, b]), 1)
  }
}

func messageSearchDamageTests(_ t: T) throws {
  try withDirectory("message-damage") { dir in
    let library = Library(dir)
    let chats = (0..<40).map { chat("chat \($0)") }
    for thread in chats { library.save(thread, (0..<20).map { said("\($0)", "sentence \($0) about \(thread.title) turnips") }) }
    try library.sync(chats)
    let whole = try Data(contentsOf: library.url)

    func rebuilt(_ label: String, line: UInt = #line) throws {
      let index = MessageIndex(library.url)
      t.eq(try library.sync(chats, index: index), 40, line: line)
      t.eq(index.matchCount("turnips"), 800, line: line)
    }
    try Data("not a database at all, just some text".utf8).write(to: library.url)
    try rebuilt("garbage")
    try whole.prefix(whole.count / 2).write(to: library.url)
    try rebuilt("cut short")
    var holes = whole
    holes.replaceSubrange(4096..<(holes.count - 4096), with: Data(repeating: 0xA5, count: holes.count - 8192))
    try holes.write(to: library.url)
    try rebuilt("overwritten")
    // Damage only the search table has: every page is well formed.
    var blocks: [Data] = []
    do { try SQLiteFile(library.url.path).run("SELECT block FROM folded_data WHERE id > 10") { blocks.append($0.data(0)) } }
    var bytes = try Data(contentsOf: library.url)
    for block in blocks {
      // A stretch near the start, which is in one page whatever the rest is in.
      guard let at = bytes.range(of: block.prefix(400).suffix(390)) else { continue }
      bytes.replaceSubrange(at, with: Data(repeating: 0xFF, count: at.count))
    }
    try bytes.write(to: library.url)
    let hurt = MessageIndex(library.url)
    _ = hurt.matchCount("turnips")
    try library.sync(chats, index: hurt)
    t.eq(hurt.matchCount("turnips"), 800)
    try Data().write(to: library.url)
    try rebuilt("empty")
    try FileManager.default.removeItem(at: library.url)
    try rebuilt("deleted")
    let db = try SQLiteFile(library.url.path)
    try db.run("PRAGMA user_version=99")
    try rebuilt("from another version")

    // A search that meets the damage first finds nothing, and the next pass repairs it.
    try Data("nonsense".utf8).write(to: library.url)
    let index = MessageIndex(library.url)
    t.eq(index.matchCount("turnips"), 0)
    t.eq(try library.sync(chats, index: index), 40)

    // Deleted under a running app, or made again by another copy of it.
    try FileManager.default.removeItem(at: library.url)
    t.eq(try library.sync(chats, index: index), 40)
    t.eq(index.matchCount("turnips"), 800)

    // Nowhere to put an index, and a SQLite without the search module: said once, tried again
    // only after a while, and nothing half made is left behind. Open chats are still found.
    for (label, url, module) in [
      ("nowhere", library.url.appendingPathComponent("inside-a-file.sqlite"), "fts5"),
      ("no FTS5", dir.appendingPathComponent("no-fts5.sqlite"), "fts5missing"),
    ] {
      nonisolated(unsafe) var log: [String] = []
      nonisolated(unsafe) var clock = Date()
      let index = MessageIndex(url, module: module, now: { clock }, log: { log.append($0) })
      for _ in 0..<5 { t.eq(index.matchCount("turnips"), 0) }
      for _ in 0..<3 { do { try library.sync(chats, index: index) } catch { index.report("could not search messages", error) } }
      t.eq(log.count, 1)
      let live = [chats[0].id: [said("m", "turnips")]]
      t.eq(MessageSearch.hits("turnips", chats: MessageSearch.chats(in: chats, project: nil), index: index, live: live).count, 1)
      if label == "no FTS5" {
        try FileManager.default.removeItem(at: url)
        t.eq(index.matchCount("turnips"), 0)
        t.expect(!FileManager.default.fileExists(atPath: url.path), "tried again at once")
        clock += 601
        t.eq(index.matchCount("turnips"), 0)
        t.expect(FileManager.default.fileExists(atPath: url.path), "never tried again")
        t.eq(log.count, 1)
      }
    }
    // The user's own index is never an isolated run's.
    t.eq(MessageIndex.url(beside: Paths.stateFile, isolated: true), nil)
    t.expect(MessageIndex.url(beside: Paths.stateFile, isolated: false) != nil)
  }
}

func messageSearchCancelTests(_ t: T) throws {
  try withDirectory("message-cancel") { dir in
    let library = Library(dir)
    let chats = (0..<30).map { chat("chat \($0)") }
    for thread in chats { library.save(thread, [said("m", "turnips")]) }
    // A stopped pass keeps what it has read; the next one goes on from there.
    var polls = 0
    let first = try library.index.sync(library.store.threadsDir, chats: Set(chats.map(\.id))) {
      polls += 1
      return polls > 10
    }
    t.eq(first, 10)
    t.eq(try library.sync(chats), 20)

    let known = MessageSearch.chats(in: chats, project: nil)
    polls = 0
    let stopped = MessageSearch.hits("turnips", chats: known, index: library.index) {
      polls += 1
      return polls > 5
    }
    t.eq(stopped, [])
    t.eq(polls, 6)

    // The way the palette does it: the task of a superseded query is cancelled.
    nonisolated(unsafe) var results: [[MessageSearch.Hit]] = []
    MainActor.assumeIsolated {
      let store = MessageSearchStore(url: library.url)
      let superseded = Task { @MainActor in
        while !Task.isCancelled { await Task.yield() }
        results.append(await store.search("turnips", chats: known, live: [:]))
        results.append(await Task { await store.search("turnips", chats: known, live: [:]) }.value)
      }
      superseded.cancel()
    }
    spin { results.count == 2 }
    t.eq(results.map(\.count), [0, 8])
  }
}

/// A deleted chat leaves nothing in the index: not in the search tables, whose own deletes only
/// hide rows, and not in the bytes of any of the files.
func messageSearchScrubTests(_ t: T) throws {
  try withDirectory("message-scrub") { dir in
    let library = Library(dir)
    // Characters no other chat has, so any trigram or stray copy of the text shows.
    let marks = ["龘", "靐"].map { Data($0.utf8) }
    let secret = chat("secret"), second = chat("second")
    let others = (0..<60).map { chat("other \($0)") }
    for (n, thread) in others.enumerated() {
      library.save(thread, (0..<30).map { said("\($0)", "ordinary words \(n) \($0) about nothing much at all") })
    }
    library.save(secret, (0..<80).map { said("\($0)", "the 龘 password is zebra\($0)靐 for now") })
    library.save(second, [said("1", String(repeating: "long 龘靐 text ", count: 4000))])
    let everyone = others + [secret, second]

    func files() throws -> [URL] {
      try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("message-index") }
    }
    func inFiles(_ data: Data) throws -> Bool {
      try files().contains { try Data(contentsOf: $0).range(of: data) != nil }
    }
    func inTables() throws -> Int {
      let db = try SQLiteFile(library.url.path)
      var found = 0
      for query in ["SELECT block FROM folded_data", "SELECT CAST(c0 AS BLOB) FROM folded_content", "SELECT CAST(text AS BLOB) FROM message"] {
        try db.run(query) { row in
          let data = row.data(0)
          if marks.contains(where: { data.range(of: $0) != nil }) { found += 1 }
        }
      }
      return found
    }
    try library.sync(others)
    try library.sync(everyone)
    t.expect(try inTables() > 80 && marks.allSatisfy { try inFiles($0) })

    // What this looks for is really there after an ordinary delete, `secure_delete` or not.
    let plain = dir.appendingPathComponent("plain.sqlite")
    try FileManager.default.copyItem(at: library.url, to: plain)
    let db = try SQLiteFile(plain.path)
    try db.run("PRAGMA secure_delete=ON")
    try db.run("DELETE FROM folded WHERE rowid IN (SELECT id FROM message WHERE chat=?)", [.text(secret.id.uuidString)])
    var left = 0
    try db.run("SELECT block FROM folded_data") { if $0.data(0).range(of: marks[0]) != nil { left += 1 } }
    t.expect(left > 0, "the check can't see what FTS5 leaves")

    // Another copy of the app is reading. Searches here go on meanwhile, though a pass is
    // waiting for it; nothing is half done, and the next pass finishes it.
    let reader = try SQLiteFile(library.url.path)
    try reader.run("BEGIN")
    try reader.run("SELECT count(*) FROM message")
    nonisolated(unsafe) var refused = false
    let waited = DispatchSemaphore(value: 0)
    let everyID = Set(others.map(\.id))
    DispatchQueue.global().async {
      do { try library.index.sync(library.store.threadsDir, chats: everyID) } catch { refused = true }
      waited.signal()
    }
    Thread.sleep(forTimeInterval: 0.3)
    var slowest = 0.0
    for _ in 0..<20 {
      let start = ProcessInfo.processInfo.systemUptime
      t.eq(library.index.matchCount("ordinary words"), 1800)
      slowest = max(slowest, ProcessInfo.processInfo.systemUptime - start)
    }
    t.expect(slowest < 1, "a search waited \(slowest) s")
    waited.wait()
    t.expect(refused, "deleted under a reader")
    try reader.run("COMMIT")
    // One edited before it is deleted, so older versions of its rows are about too.
    library.save(second, [said("1", "shorter 龘")])
    try library.sync(everyone)

    t.eq(try library.sync(others), 2)
    // Gone for searches at once. Its traces are cleaned up after, by whoever gets to it: here
    // the app has quit in between, and another copy is reading at first.
    t.eq(library.index.matchCount("password"), 0)
    t.expect(try inTables() > 0)
    try reader.run("BEGIN")
    try reader.run("SELECT count(*) FROM message")
    let later = MessageIndex(library.url)
    t.expect(later.needsCleaning())
    let start = ProcessInfo.processInfo.systemUptime
    t.expect(try !later.clean(), "cleaned under a reader")
    t.expect(ProcessInfo.processInfo.systemUptime - start < 2, "waited for the reader")
    try reader.run("COMMIT")
    t.expect(later.needsCleaning())
    t.expect(try later.clean())
    t.expect(!later.needsCleaning())
    t.eq(try inTables(), 0)
    for mark in marks { t.expect(try !inFiles(mark), "text left behind") }
    for thread in [secret, second] { t.expect(try !inFiles(Data(thread.id.uuidString.utf8)), "its id is left") }
    t.eq(try files().map(\.lastPathComponent), ["message-index.sqlite"])
    // The rest is as it was, without reading any of it again.
    t.eq(library.index.matchCount("ordinary words"), 1800)
    t.eq(try library.sync(others), 0)

    // A chat nothing was said in leaves nothing to clean, so the file isn't written again.
    let silent = chat("silent")
    library.save(silent, [ChatItem(id: "tool", kind: .tool, tool: ToolInfo(id: "tool", title: "Read", status: "completed"))])
    t.eq(try library.sync(others + [silent]), 1)
    t.eq(try library.sync(others), 1)
    t.expect(!library.index.needsCleaning())
  }
}

func messageSearchStoreTests(_ t: T) throws {
  try withDirectory("message-store") { dir in
    let library = Library(dir)
    let chats = (0..<60).map { chat("chat \($0)") }
    for thread in chats { library.save(thread, (0..<40).map { said("\($0)", "turnips \($0) \(thread.id)") }) }
    let gone = chats[0]
    let store = MainActor.assumeIsolated { MessageSearchStore(url: library.url) }
    // Deleted while the first pass is still reading.
    MainActor.assumeIsolated {
      store.refresh(library.store.threadsDir, chats: Set(chats.map(\.id)))
      store.refresh(library.store.threadsDir, chats: Set(chats.dropFirst().map(\.id)))
    }
    let reader = MessageIndex(library.url)
    let settled = spin(20) { MainActor.assumeIsolated { store.revision > 0 } && reader.matchCount("turnips") == 59 * 40 }
    t.expect(settled, "\(reader.matchCount("turnips"))")
    MainActor.assumeIsolated {
      // The same from a settled index, twice: the last request is the one that counts.
      store.refresh(library.store.threadsDir, chats: Set(chats.map(\.id)))
      store.refresh(library.store.threadsDir, chats: Set(chats.map(\.id)))
      store.refresh(library.store.threadsDir, chats: Set(chats.dropFirst(2).map(\.id)))
    }
    t.expect(spin(20) { reader.matchCount("turnips") == 58 * 40 }, "\(reader.matchCount("turnips"))")
    t.eq(reader.matchCount(gone.id.uuidString.lowercased()), 0)
    MainActor.assumeIsolated { store.refresh(library.store.threadsDir, chats: Set(chats.dropFirst(2).map(\.id))) }
  }
  // Deleted one after another: cleaned up once, soon after the last.
  try withDirectory("message-group") { dir in
    let library = Library(dir)
    let chats = (0..<12).map { chat("chat \($0)") }
    for thread in chats { library.save(thread, [said("m", "turnips 龘 \(thread.id)")]) }
    try library.sync(chats)
    let store = MainActor.assumeIsolated {
      MessageSearchStore(url: library.url, cleaning: (.milliseconds(600), .seconds(10)))
    }
    func traces() -> Bool { (try? Data(contentsOf: library.url).range(of: Data("龘".utf8))) != nil }
    var cleanups = 0
    for n in 1...8 {
      MainActor.assumeIsolated { store.refresh(library.store.threadsDir, chats: Set(chats.dropFirst(n).map(\.id))) }
      t.expect(spin(5) { MessageIndex(library.url).matchCount("turnips") == 12 - n })
      if !MessageIndex(library.url).needsCleaning() { cleanups += 1 }
    }
    t.eq(cleanups, 0)
    t.expect(spin(8) { !MessageIndex(library.url).needsCleaning() }, "never cleaned up")
    // The other four still have the mark; without them nothing does.
    t.expect(traces())
    MainActor.assumeIsolated { store.refresh(library.store.threadsDir, chats: []) }
    t.expect(spin(8) { !traces() }, "traces left")
  }
  // Two copies of the app starting with no index: neither empties the other's.
  for round in 0..<12 {
    try withDirectory("message-race") { dir in
      let library = Library(dir)
      let chats = (0..<6).map { chat("chat \($0)") }
      for thread in chats { library.save(thread, [said("m", "turnips")]) }
      nonisolated(unsafe) var log: [String] = []
      let lock = NSLock()
      let ids = Set(chats.map(\.id))
      DispatchQueue.concurrentPerform(iterations: 4) { _ in
        let index = MessageIndex(library.url, log: { line in lock.withLock { log.append(line) } })
        do { try index.sync(library.store.threadsDir, chats: ids) } catch { lock.withLock { log.append("\(error)") } }
      }
      t.eq(log, [])
      t.eq(MessageIndex(library.url).matchCount("turnips"), 6)
      _ = round
    }
  }
}

func messageSearchPaletteTests(_ t: T) throws {
  func names(_ query: String, _ title: String, _ details: String = "") -> Bool {
    PaletteFilter.names(query, title: title, details: details)
  }
  // Abbreviations people type.
  for (query, title) in [
    ("nt", "New Terminal"), ("newch", "New chat in walrus"), ("newchat", "New chat in walrus"), ("new ch", "New chat in walrus"),
    ("ntd", "New Terminal Drawer Tab"), ("opset", "Open Settings"), ("gitgr", "Git Branch Graph — walrus"),
    ("swag", "Switch Agent…"), ("set", "Open Settings"), ("ettin", "Open Settings"), ("compal", "CommandPalette.swift"),
    ("palette.sw", "CommandPalette.swift"), ("RESUME", "Résumé import"), ("nac", "Node ACP client"), ("fix log", "Log the fix"),
  ] { t.expect(names(query, title), "\(query) → \(title)") }
  // A word from the item's details: a label, an author, a folder, a keyword.
  t.expect(names("bug", "Crash on wake", "walrus · Issue octocat bug"))
  t.expect(names("spreadsheet", "Open CSV File…", " spreadsheet table"))
  // The letters are all there, in order, and that is all.
  for (query, title) in [
    ("log", "Allow big files"), ("err", "Tweak the header for retina"), ("set", "Use the right theme"),
    ("fix", "Forward index"), ("retry", "Restart the tray"), ("newch", "Never watch"),
  ] { t.expect(!names(query, title), "\(query) → \(title)") }
  // Words cut short, on their own and in a row.
  for (query, title) in [
    ("trm", "Show Terminal Drawer"), ("wrk", "Remove Worktree…"), ("wrk", "Recreate Worktree"),
    ("msg", "Insert Terminal Output into Message"), ("msg", "MessageSearch.swift"), ("cfg", "config.json"),
    ("cfg", "Sources/WalrusConfig.swift"), ("cfg", "Reload Terminal Config"), ("idx", "MessageIndex.swift"),
    ("cmd", "CommandPalette.swift"), ("cmdpal", "CommandPalette.swift"), ("newtrm", "New Terminal"),
    ("stgs", "Open Settings"), ("prj", "Switch to project walrus"),
  ] { t.expect(names(query, title), "\(query) → \(title)") }
  for (query, title) in [
    ("log", "A longer lead"), ("set", "Keep the secret"), ("fix", "Flexible index"), ("trm", "Tweak the retry timer"),
    ("cfg", "Cut figures"),
  ] { t.expect(!names(query, title), "\(query) → \(title)") }
  // Files named by the query are found behind any number that only have its letters.
  let config = "Sources/App/Some/Deep/Folder/WalrusConfig.swift"
  let many = (0..<120).map { "ac/bf/dg\($0)" } + [config]
  t.expect(!FileIndex.matches(many, query: "cfg", limit: 8).contains { $0.path == config })
  t.eq(PaletteFilter.files(in: many, query: "cfg", limit: 8).map(\.path), [config])
  t.expect(names("lg", "Allow big files"))  // two letters match as they always have

  // Rows stay put while the same search is repeated, and while the next one runs.
  let ids = (0..<4).map { _ in UUID() }
  func hits(_ texts: [(Int, String)], _ query: String) -> [MessageSearch.Hit] {
    texts.flatMap { n, text in
      MessageSearch.hits(
        query, chats: [.init(id: ids[n], root: ids[n], current: true, archived: false)], index: nil,
        live: [ids[n]: [said("m", text)]])
    }
  }
  var results = MessageResults()
  results.take(hits([(0, "one lantern"), (1, "two lanterns")], "lantern"), for: "lantern")
  results.take(hits([(2, "new lantern"), (1, "two lanterns, lit")], "lantern"), for: "lantern")
  // The first one is gone (deleted, or edited): so is its row. The other stays above the new one.
  t.eq(results.shown(for: "lantern").map(\.chat.id), [ids[1], ids[2]])
  t.eq(results.shown(for: "lantern")[0].snippet, "two lanterns, lit")
  t.eq(results.shown(for: "lanterns").map(\.chat.id), [ids[1]])
  t.eq(results.shown(for: nil), [])
  results.take(hits([(3, "a lamp")], "lamp"), for: "lamp")
  t.eq(results.hits.map(\.chat.id), [ids[3]])

  // The match is marked in the snippet whatever whitespace or Markdown is around it.
  func marked(_ text: String, _ query: String) -> String {
    guard let hit = hits([(0, text)], query).first else { return "(none)" }
    let snippet = hit.snippet as NSString
    return snippet.replacingCharacters(in: hit.match, with: "[" + snippet.substring(with: hit.match) + "]")
  }
  t.eq(marked("a foo  bar b", "foo  bar"), "a [foo bar] b")
  results.take(hits([(0, "a foo  bar b")], "foo  ba"), for: "foo  ba")
  t.eq(results.shown(for: "foo  bar").count, 1)
  t.eq(marked("we should **retry with backoff** and `cap` it", "backoff"), "we should retry with [backoff] and cap it")
  t.eq(marked("**needle**", "needle"), "[needle]")
  t.eq(marked("## Plan\n\n- first\n- the needle\n> quoted", "needle"), "Plan first the [needle] quoted")
  t.eq(marked("glob src/**/*.swift needle 2**3 - 1 and __init__", "needle"), "glob src/**/*.swift [needle] 2**3 - 1 and __init__")
  t.eq(marked("use `--flag` here", "`--flag`"), "use [`--flag`] here")
  t.eq(marked("a **bold needle", "**bold"), "a [**bold] needle")

  // Letters outside the basic plane are letters: only the second is a word of its own.
  let word = MessageSearch.hits(
    "lantern", chats: [.init(id: ids[0], root: ids[0], current: true, archived: false)], index: nil,
    live: [ids[0]: [said("whole", "a lantern"), said("part", "𝐚lantern𝐛")]])
  t.eq(word.map(\.item), ["whole"])
}

/// Transcripts the size of a real library, made up, for `messages.measure`. Not part of a
/// normal run: `WALRUS_MESSAGE_BENCH=<new folder> walrus-tests messages.bench` writes them.
func messageSearchBench(_ t: T) throws {
  guard let path = ProcessInfo.processInfo.environment["WALRUS_MESSAGE_BENCH"] else { return }
  let library = Library(URL(fileURLWithPath: path))
  var random = SystemRandomNumberGenerator()
  let words = (0..<6000).map { _ in String((0..<Int.random(in: 2...10, using: &random)).map { _ in "etaoinshrdlucmfw".randomElement()! }) }
  func prose(_ bytes: Int) -> String {
    var out = ""
    while out.utf8.count < bytes { out += words.randomElement()! + " " }
    return out
  }
  let output = prose(20_000) + "\n\"quoted\" \\ and\ttabs"
  // 155 files: one of 42 MB, a few large ones, most between one and four.
  let sizes = [42.0, 30, 26, 22, 20, 18, 16, 14, 12, 10] + (0..<145).map { _ in Double.random(in: 0.5...4.2) }
  for size in sizes {
    autoreleasepool {
      var items = (0..<max(1, Int(size * 1_048_576 / 20_200))).map { n in
        ChatItem(
          id: "t\(n)", kind: .tool,
          tool: ToolInfo(id: "t\(n)", title: "Read", status: "completed", content: [.text(output)]))
      }
      for n in 0..<34 { items.insert(said("m\(n)", prose(500), n % 4 == 0 ? .user : .assistant), at: n * items.count / 34) }
      library.save(chat("chat"), items)
    }
  }
}

/// How the index does on a folder of real transcripts (`threads`, or the folder it is in). Not
/// part of a normal run: `WALRUS_MESSAGE_SOURCE=<folder> walrus-tests messages.measure`.
///
/// Only reads that folder. The index is made in a temporary one and deleted at the end, also
/// after ⌃C, and only counts, sizes and times are printed.
func messageSearchMeasure(_ t: T) throws {
  guard let path = ProcessInfo.processInfo.environment["WALRUS_MESSAGE_SOURCE"], !path.isEmpty else { return }
  let files = FileManager.default
  var source = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
  let inner = source.appendingPathComponent("threads")
  if files.fileExists(atPath: inner.path) { source = inner }
  var ids: [UUID] = []
  var sizes: [Int] = []
  for file in (try? files.contentsOfDirectory(at: source, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
    guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
    ids.append(id)
    sizes.append(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
  }
  guard !ids.isEmpty else { return t.fail("no transcripts in the folder given") }

  func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return Double(info.phys_footprint) / 1_048_576
  }
  func ms(_ body: () throws -> Void) rethrows -> Double {
    let start = ProcessInfo.processInfo.systemUptime
    try body()
    return (ProcessInfo.processInfo.systemUptime - start) * 1000
  }
  /// Says more than the clock when other work keeps the Mac busy.
  func cpu() -> Double {
    var use = rusage()
    getrusage(RUSAGE_SELF, &use)
    func ms(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
    return ms(use.ru_utime) + ms(use.ru_stime)
  }
  func mb(_ bytes: Int) -> Double { Double(bytes) / 1e6 }

  try withDirectory("message-measure") { dir in
    let interrupts = [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        try? FileManager.default.removeItem(at: dir)
        exit(1)
      }
      source.resume()
      return source
    }
    defer { interrupts.forEach { $0.cancel() } }
    sizes.sort()
    print(String(
      format: "measure: %d transcripts, %.1f MB, median %.2f MB, largest %.1f MB", ids.count,
      mb(sizes.reduce(0, +)), mb(sizes[sizes.count / 2]), mb(sizes.last!)))
    let url = dir.appendingPathComponent("message-index.sqlite")
    // Its messages name the problem, not the text, but aren't needed here either.
    let index = MessageIndex(url, log: { _ in })
    let before = footprint()
    let cpuBefore = cpu()
    nonisolated(unsafe) var peak = before
    let sampler = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
    sampler.schedule(deadline: .now(), repeating: 0.005)
    sampler.setEventHandler { peak = max(peak, footprint()) }
    sampler.resume()
    nonisolated(unsafe) var first = 0.0
    nonisolated(unsafe) var read = 0
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
      first = ms { read = (try? index.sync(source, chats: Set(ids))) ?? -1 }
      done.signal()
    }
    done.wait()
    let cpuUsed = cpu() - cpuBefore
    sampler.cancel()
    var messages = 0
    var bytes = 0
    let db = try SQLiteFile(url.path)
    try db.run("SELECT count(*), coalesce(sum(length(CAST(text AS BLOB))), 0) FROM message") {
      messages = $0.int(0)
      bytes = $0.int(1)
    }
    let size = try files.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
    print(String(
      format: "measure: read %d of them, %d messages, %.2f MB of text; index file %.1f MB", read, messages, mb(bytes), mb(size)))
    print(String(
      format: "measure: first index %.0f ms (%.0f ms of CPU); memory %.0f MB before, %.0f MB at most, %.0f MB after", first, cpuUsed, before, peak, footprint()))
    print(String(format: "measure: pass with little or nothing changed %.1f ms", try ms { try index.sync(source, chats: Set(ids)) }))
    print(String(format: "measure: open and check an existing index %.1f ms", ms { _ = MessageIndex(url).matchCount("zzzz") }))
    let chats = ids.map { MessageSearch.Chat(id: $0, root: $0, current: true, archived: false) }
    for query in ["the", "error", "tion", "e t", "no such words here"] {
      let times = (0..<20).map { _ in ms { _ = MessageSearch.hits(query, chats: chats, index: index) } }.sorted()
      print(String(
        format: "measure: a %d-letter query in %d messages, median %.1f ms, worst %.1f ms", query.count,
        index.matchCount(query), times[10], times[19]))
    }
    let one = ids[0]
    print(String(format: "measure: delete one chat %.0f ms", try ms { try index.sync(source, chats: Set(ids).subtracting([one])) }))
    print(String(format: "measure: clean the file of it %.0f ms", try ms { try index.clean() }))
  }
}
