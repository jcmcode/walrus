import Foundation

public enum StatusCategory: String, Codable, CaseIterable, Sendable {
  case needsDecision = "needs_decision"
  case needsWork = "needs_work"
  case blocked

  /// 0 is the most urgent.
  var rank: Int { Self.allCases.firstIndex(of: self)! }

  /// Labels meaning "nothing left". Matched whole, never as substrings, so "incomplete" or
  /// "not_done" stay outstanding.
  static let finishedLabels: Set<String> = ["done", "complete", "completed", "finished", "probably_done", "resolved"]

  /// Items filed as finished are dropped. A known category always wins.
  package static func isFinished(_ raw: String?) -> Bool {
    guard let s = normalize(raw), StatusCategory(rawValue: s) == nil else { return false }
    return finishedLabels.contains(s)
  }

  /// "Needs work" / "needs-work" → "needs_work"; nil when blank.
  static func normalize(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
    return s.isEmpty ? nil : s
  }

  /// Lenient: agents paraphrase ("decision", "waiting", …).
  static func parse(_ raw: String?) -> StatusCategory? {
    guard let s = normalize(raw) else { return nil }
    if let exact = StatusCategory(rawValue: s) { return exact }
    if s.contains("decision") || s.contains("question") || s.contains("input") || s.contains("approval") {
      return .needsDecision
    }
    if s.contains("block") || s.contains("wait") || s.contains("stuck") { return .blocked }
    if s.contains("work") || s.contains("todo") || s.contains("outstanding") || s.contains("remaining") {
      return .needsWork
    }
    return nil
  }

  /// A category from another build reads as needs-work rather than failing the report (and its
  /// project).
  public init(from decoder: Decoder) throws {
    let raw = try? decoder.singleValueContainer().decode(String.self)
    self = Self.parse(raw) ?? .needsWork
  }
}

public struct StatusItem: Codable, Hashable, Identifiable, Sendable {
  public var id: UUID
  public var category: StatusCategory
  /// Nil when the agent named none that we could match.
  public var threadID: UUID?
  /// For display if the thread is gone.
  public var threadTitle: String?
  public var title: String
  public var detail: String?

  public init(
    id: UUID = UUID(), category: StatusCategory, threadID: UUID? = nil, threadTitle: String? = nil,
    title: String, detail: String? = nil
  ) {
    self.id = id
    self.category = category
    self.threadID = threadID
    self.threadTitle = threadTitle
    self.title = title
    self.detail = detail
  }

  /// Keeps a readable description even if the metadata is damaged. An item without one throws, so
  /// the report counts it instead of showing a blank row.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
    category = (try? c.decodeIfPresent(StatusCategory.self, forKey: .category)) ?? .needsWork
    threadID = try? c.decodeIfPresent(UUID.self, forKey: .threadID)
    threadTitle = try? c.decodeIfPresent(String.self, forKey: .threadTitle)
    title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
    detail = try? c.decodeIfPresent(String.self, forKey: .detail)
    if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      guard let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw DecodingError.dataCorruptedError(forKey: .title, in: c, debugDescription: "Missing item description")
      }
      title = detail
      self.detail = nil
    }
  }
}

/// Structured items, or just text when the reply couldn't be parsed.
public struct StatusReport: Codable, Hashable, Sendable {
  public var generated: Date
  public var summary: String?
  public var items: [StatusItem]
  /// The agent's plain-text reply, or why the list is incomplete.
  public var fallbackText: String?
  /// Listed in the run's digest.
  public var threadCount: Int
  /// Open threads that could have been reviewed; the thread limit or digest size can leave some
  /// out. Nil in older reports.
  public var eligibleCount: Int?
  /// Entries in the list that couldn't be read.
  public var skippedItems: Int?
  /// "Claude · sonnet", for the footer.
  public var source: String?
  /// When the run read the transcripts: later activity may not be reflected. Nil in older reports
  /// (use `generated`).
  public var readAt: Date?

  /// Shown instead of an unreadable saved report, so it never looks like an all-clear.
  public static let unreadableNote = "This saved report couldn't be read. Run \(StatusFeature.name) again to refresh it."
  /// Shown even when the scanned entries were all marked done.
  public static let partialNote = "Only part of the agent's list was reviewed. More outstanding items may follow."

  /// Counts from state.json are bounded before adding to them, so even the largest saved integer is
  /// safe.
  private static let maxSavedCount = 1_000_000

  public init(
    generated: Date = Date(), summary: String? = nil, items: [StatusItem] = [], fallbackText: String? = nil,
    threadCount: Int = 0, eligibleCount: Int? = nil, skippedItems: Int? = nil, source: String? = nil,
    readAt: Date? = nil
  ) {
    self.generated = generated
    self.summary = summary
    self.items = items
    self.fallbackText = fallbackText
    self.threadCount = threadCount
    self.eligibleCount = eligibleCount
    self.skippedItems = skippedItems
    self.source = source
    self.readAt = readAt
  }

  /// A report from another build (or a hand-edited state.json) keeps what it can instead of failing
  /// its project. One left empty because its list was unreadable says so, rather than reading as
  /// "Nothing outstanding".
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    generated = (try? c.decodeIfPresent(Date.self, forKey: .generated)) ?? .distantPast
    summary = try? c.decodeIfPresent(String.self, forKey: .summary)
    var items: [StatusItem] = []
    var readable = true
    var skipped = 0
    do {
      let saved = try c.decodeIfPresent(Int.self, forKey: .skippedItems) ?? 0
      skipped = min(Self.maxSavedCount, max(0, saved))
    } catch {
      readable = false
    }
    if var list = try? c.nestedUnkeyedContainer(forKey: .items) {
      while !list.isAtEnd {
        if let item = try? list.decode(StatusItem.self) {
          items.append(item)
        } else {
          skipped = min(Self.maxSavedCount, skipped + 1)
          guard (try? list.decode(SkippedElement.self)) != nil else { break }
        }
      }
    } else {
      readable = false
    }
    self.items = items
    do {
      if let text = try c.decodeIfPresent(String.self, forKey: .fallbackText) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { readable = false }
        else { fallbackText = text }
      }
    } catch {
      readable = false
    }
    let reviewed = (try? c.decodeIfPresent(Int.self, forKey: .threadCount)) ?? 0
    threadCount = min(StatusSettings.maxThreadsRange.upperBound, max(0, reviewed))
    eligibleCount = (try? c.decodeIfPresent(Int.self, forKey: .eligibleCount)).flatMap {
      $0 >= 0 ? min($0, Self.maxSavedCount) : nil
    }
    skippedItems = skipped > 0 ? skipped : nil
    source = try? c.decodeIfPresent(String.self, forKey: .source)
    readAt = try? c.decodeIfPresent(Date.self, forKey: .readAt)
    if items.isEmpty && fallbackText == nil && (!readable || skipped > 0) {
      fallbackText = Self.unreadableNote
    }
  }

  /// "40 of 63 open threads", or "5 threads" when every eligible thread was reviewed.
  public var coverage: String? {
    if let e = eligibleCount, e > threadCount { return "\(threadCount) of \(e) open threads" }
    return threadCount > 0 ? "\(threadCount) thread\(threadCount == 1 ? "" : "s")" : nil
  }

  /// An item not tied to a thread counts alone.
  public var openCount: Int { threads.count }

  /// One entry per thread, most urgent first (the agent's order within each). Items not tied to a
  /// thread come last, one each.
  public var threads: [StatusThreadEntry] {
    var entries: [StatusThreadEntry] = []
    var indexByThread: [UUID: Int] = [:]
    for item in items {
      if let id = item.threadID, let i = indexByThread[id] {
        entries[i].items.append(item)
      } else {
        if let id = item.threadID { indexByThread[id] = entries.count }
        entries.append(StatusThreadEntry(threadID: item.threadID, title: item.threadTitle, items: [item]))
      }
    }
    func rank(_ e: StatusThreadEntry) -> Int {
      (e.threadID == nil ? 10 : 0) + e.category.rank
    }
    // Stable: equal ranks keep the agent's order.
    return entries.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
  }
}

public struct StatusThreadEntry: Hashable, Identifiable, Sendable {
  public var threadID: UUID?
  public var title: String?
  public var items: [StatusItem]
  public var id: String { threadID?.uuidString ?? items.first?.id.uuidString ?? "none" }
  /// The most urgent among its items.
  public var category: StatusCategory { items.map(\.category).min { $0.rank < $1.rank } ?? .needsWork }
}

public enum StatusParser {
  /// So a runaway reply can't flood the view.
  public static let maxItems = 60
  /// In characters: an agent that ignores "one short line" can't blow up the view or state.json.
  public static let maxTitle = 200
  public static let maxDetail = 600
  public static let maxSummary = 300
  public static let maxFallback = 4000

  /// Keeps the reply or a note when the list couldn't be read, so only a fully reviewed list can
  /// produce an all-clear. `refs`: digest refs ("T1") → thread.
  public static func parse(
    _ reply: String, refs: [String: StatusDigest.ThreadRef], now: Date = Date(), threadCount: Int = 0,
    eligibleCount: Int? = nil, source: String? = nil
  ) -> StatusReport {
    var report = StatusReport(generated: now, threadCount: threadCount, eligibleCount: eligibleCount, source: source)
    guard let block = FencedBlock.last(
      in: reply, tags: [StatusFeature.fence, "json"],
      accept: { tag, body in tag != "json" || body.contains("\"items\"") }),
      let data = block.body.data(using: .utf8),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      report.fallbackText = fallback(reply) ?? "The agent returned an empty reply."
      return report
    }
    // Else the one sentence the agent wrote before its block.
    let summary = (string(root, "summary") ?? prose(reply, without: block.range)).map { clip($0, maxSummary) }
    // A missing or mistyped `items` is not "nothing outstanding".
    guard let rawItems = root["items"] as? [Any] else {
      report.fallbackText = unreadable(summary: summary, reply: reply)
      return report
    }
    var unreadable = 0
    // The cap counts kept items, so "done" entries can't push a real one out. The raw scan is
    // bounded too.
    var scanned = 0
    for entry in rawItems.prefix(maxScanned) {
      guard report.items.count < maxItems else { break }
      scanned += 1
      // A bare string is a one-line item without the object around it.
      let o: [String: Any]
      if let line = entry as? String {
        o = ["title": line]
      } else if let dict = entry as? [String: Any] {
        o = dict
      } else {
        unreadable += 1
        continue
      }
      let rawCategory = string(o, "category")
      if StatusCategory.isFinished(rawCategory) { continue }
      guard let title = string(o, "title") ?? string(o, "summary") else {
        unreadable += 1
        continue
      }
      let ref = string(o, "thread") ?? string(o, "thread_id") ?? string(o, "ref")
      let thread = resolve(ref, refs: refs)
      report.items.append(
        StatusItem(
          category: StatusCategory.parse(rawCategory) ?? .needsWork,
          threadID: thread?.id, threadTitle: thread?.title ?? unlinkedTitle(ref),
          title: clip(title, maxTitle), detail: (string(o, "detail") ?? string(o, "why")).map { clip($0, maxDetail) }))
    }
    report.skippedItems = unreadable > 0 ? unreadable : nil
    if scanned < rawItems.count {
      report.fallbackText = StatusReport.partialNote
    } else if report.items.isEmpty && unreadable > 0 {
      report.fallbackText = self.unreadable(summary: summary, reply: reply)
      return report
    }
    report.summary = summary
    return report
  }

  /// Raw entries looked at, at most (`maxItems` caps the ones kept).
  package static let maxScanned = 10_000

  private static func prose(_ reply: String, without range: Range<String.Index>) -> String? {
    var s = reply
    s.removeSubrange(range)
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }

  /// A block that parsed as JSON but not as a report: keep its summary visible.
  private static func unreadable(summary: String?, reply: String) -> String? {
    let parts = [summary, fallback(reply)].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }

  /// The reply without its block. A reply that is nothing but a malformed block keeps the raw text.
  static func fallback(_ reply: String) -> String? {
    var s = reply
    if let block = FencedBlock.last(in: reply, tags: [StatusFeature.fence, "json"]) { s.removeSubrange(block.range) }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { s = reply.trimmingCharacters(in: .whitespacesAndNewlines) }
    if s.isEmpty { return nil }
    return clip(s, maxFallback)
  }

  static func clip(_ s: String, _ limit: Int) -> String {
    s.count > limit ? String(s.prefix(max(0, limit - 1))) + "…" : s
  }

  /// "T3", "t3", "[T3]", or a title that matches exactly one thread; an ambiguous title links to
  /// none.
  private static func resolve(_ ref: String?, refs: [String: StatusDigest.ThreadRef]) -> StatusDigest.ThreadRef? {
    guard let ref else { return nil }
    if let hit = refs[refKey(ref)] { return hit }
    let lowered = ref.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let matches = refs.values.filter { $0.title.lowercased() == lowered }
    return matches.count == 1 ? matches[0] : nil
  }

  private static func refKey(_ ref: String) -> String {
    ref.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n\t")).uppercased()
  }

  /// For an item whose thread couldn't be linked: the agent's words, unless just an unknown ref
  /// like "T9".
  private static func unlinkedTitle(_ ref: String?) -> String? {
    guard let ref else { return nil }
    let key = refKey(ref)
    if key.first == "T", key.dropFirst().allSatisfy(\.isNumber) { return nil }
    return clip(ref, maxTitle)
  }

  private static func string(_ o: [String: Any], _ key: String) -> String? { RamblePlanner.string(o, key) }
}

// MARK: - Display labels

extension StatusReport {
  /// What `fallbackText` holds. Each needs its own heading, so a truncated list never reads as a
  /// reply with no list, nor a damaged save as the agent's words.
  public enum Note: Hashable, Sendable {
    /// The scan stopped at the entry limit (`partialNote`): more may exist.
    case partial
    /// The saved list couldn't be decoded (`unreadableNote`), or only a skip count survives.
    case unreadable
    /// The agent's reply as written, because it had no readable list.
    case prose(String)

    public var heading: String {
      switch self {
      case .partial: "Partial list"
      case .unreadable: "Saved report unreadable"
      case .prose: "The agent's reply had no readable list, so here it is as written"
      }
    }

    public var text: String {
      switch self {
      case .partial: StatusReport.partialNote
      case .unreadable: StatusReport.unreadableNote
      case .prose(let s): s
      }
    }
  }

  public var note: Note? {
    switch fallbackText {
    case StatusReport.partialNote?: return .partial
    case StatusReport.unreadableNote?: return .unreadable
    case let text?: return .prose(text)
    case nil: return items.isEmpty && (skippedItems ?? 0) > 0 ? .unreadable : nil
    }
  }

  /// The agent's all-clear, or a run with nothing to read. Only these may say "Nothing
  /// outstanding".
  public var isAllClear: Bool { items.isEmpty && note == nil }

  /// A run that reviewed no threads mustn't claim nothing is outstanding.
  public var reviewedNothing: Bool { isAllClear && threadCount == 0 }

  /// "3 open · partial list", "report unreadable", …, for Settings › Status's project row.
  public var outcomeLabel: String {
    let partial = note == .partial
    if !items.isEmpty { return "\(openCount) open" + (partial ? " · partial list" : "") }
    switch note {
    case .partial: return "partial list"
    case .unreadable: return "report unreadable"
    case .prose: return "reply not structured"
    case nil: return threadCount == 0 ? "no open threads" : "nothing open"
    }
  }

  /// Whatever note the report carries ("more" only when rows are shown).
  public var skippedLabel: String? {
    guard let n = skippedItems, n > 0 else { return nil }
    return "\(n)\(items.isEmpty ? "" : " more") entr\(n == 1 ? "y" : "ies") in the agent's reply couldn't be read."
  }
}
