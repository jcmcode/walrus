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
    t.eq(try library.sync([a, b]), 2)
    t.eq(try library.sync([a, b]), 0)
    t.eq(library.hits("still here", [a, b]).count, 1)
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

    // Nowhere to put an index: a search still answers, from the open chats.
    let nowhere = MessageIndex(library.url.appendingPathComponent("inside-a-file.sqlite"))
    t.eq(nowhere.matchCount("turnips"), 0)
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

/// Timing on made-up data the size of a real library. Not part of a normal run:
/// `WALRUS_MESSAGE_BENCH=/tmp/some-new-folder walrus-tests messages.bench`, once to write the
/// transcripts and again to measure, so writing them doesn't count towards the memory.
func messageSearchBench(_ t: T) throws {
  guard let path = ProcessInfo.processInfo.environment["WALRUS_MESSAGE_BENCH"] else { return }
  let dir = URL(fileURLWithPath: path)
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
  let library = Library(dir)
  guard FileManager.default.fileExists(atPath: library.store.threadsDir.path) else {
    var random = SystemRandomNumberGenerator()
    let words = (0..<6000).map { _ in String((0..<Int.random(in: 2...10, using: &random)).map { _ in "etaoinshrdlucmfw".randomElement()! }) }
    func prose(_ bytes: Int) -> String {
      var out = ""
      while out.utf8.count < bytes { out += words.randomElement()! + " " }
      return out
    }
    let output = prose(20_000) + "\n\"quoted\" \\ and\ttabs"
    // 155 files: one of 42 MB, a few large ones, most between one and two.
    let sizes = [42.0, 30, 26, 22, 20, 18, 16, 14, 12, 10] + (0..<145).map { _ in Double.random(in: 0.5...4.2) }
    try FileManager.default.createDirectory(at: library.store.threadsDir, withIntermediateDirectories: true)
    for (i, size) in sizes.enumerated() {
      autoreleasepool {
        let thread = chat("chat \(i)")
        var items: [ChatItem] = []
        for n in 0..<max(1, Int(size * 1_048_576 / 20_200)) {
          items.append(ChatItem(
            id: "t\(n)", kind: .tool,
            tool: ToolInfo(id: "t\(n)", title: "Read", status: "completed", content: [.text(output)])))
        }
        for n in 0..<34 { items.insert(said("m\(n)", prose(500), n % 4 == 0 ? .user : .assistant), at: n * items.count / 34) }
        library.save(thread, items)
      }
    }
    return
  }
  do {
    try? FileManager.default.removeItem(at: library.url)
    var chats: [ThreadInfo] = []
    var total = 0
    for file in try FileManager.default.contentsOfDirectory(at: library.store.threadsDir, includingPropertiesForKeys: [.fileSizeKey]) {
      guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
      var thread = chat("chat")
      thread.id = id
      chats.append(thread)
      total += try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }
    print(String(format: "bench: %d transcripts, %.0f MB", chats.count, Double(total) / 1e6))
    let before = footprint()
    nonisolated(unsafe) var peak = before
    let sampler = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
    sampler.schedule(deadline: .now(), repeating: 0.005)
    sampler.setEventHandler { peak = max(peak, footprint()) }
    sampler.resume()
    nonisolated(unsafe) var first = 0.0
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
      first = ms { _ = try? library.sync(chats) }
      done.signal()
    }
    done.wait()
    sampler.cancel()
    let size = try FileManager.default.attributesOfItem(atPath: library.url.path)[.size] as? Int ?? 0
    print(String(
      format: "bench: first index %.0f ms, footprint %.0f MB before, %.0f MB peak, %.0f MB after; index file %.1f MB",
      first, before, peak, footprint(), Double(size) / 1e6))
    print(String(format: "bench: pass with nothing changed %.1f ms", try ms { try library.sync(chats) }))
    print(String(format: "bench: reopen and check %.1f ms", ms { _ = MessageIndex(library.url).matchCount("zzzz") }))
    for query in ["eta", "the", "e", "e t", "no such words here", "\"*-:"] {
      let times = (0..<20).map { _ in ms { _ = library.hits(query, chats) } }.sorted()
      print(String(
        format: "bench: %@ in %d messages, median %.1f ms, worst %.1f ms", query.debugDescription,
        library.index.matchCount(query), times[10], times[19]))
    }
    let live = Dictionary(uniqueKeysWithValues: chats.prefix(20).map { ($0.id, library.store.loadTranscript($0.id)) })
    let times = (0..<20).map { _ in ms { _ = library.hits("the", chats, live: live) } }.sorted()
    print(String(format: "bench: \"the\" with 20 open chats, median %.1f ms", times[10]))
  }
}
