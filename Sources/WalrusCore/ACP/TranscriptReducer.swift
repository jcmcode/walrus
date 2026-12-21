import Foundation

/// Non-transcript consequences of a `session/update`.
public enum SessionEffect: Hashable, Sendable {
  case mode(String)
  case configOptions(JSON)
  case commands([SessionChoice])
  case usage(used: Int?, size: Int?)
  case rateLimits([UsageGauge])
  case title(String)
}

/// Turns `session/update` notifications into transcript mutations. A value
/// type: feed updates with `apply`, read `items`.
public struct TranscriptReducer: Sendable {
  private var storage: [ChatItem]
  private var toolIndices: [String: Int] = [:]
  private var planIndex: Int?

  public var items: [ChatItem] {
    get { storage }
    set {
      // Wholesale replacement: re-derive the indices, keep merge/fold state.
      storage = newValue
      reindex()
    }
  }
  /// messageId of the last streamed chunk (when the agent provides one), so two
  /// distinct consecutive messages of the same kind don't get merged.
  private var lastMessageID: String?
  /// Set by `breakMerge()` so the next chunk always opens a new item.
  private var mergeBroken = false
  /// Tool calls absorbed into another card (codex "Complete subagent").
  private var foldedToolIDs: Set<String> = []
  /// Ids of user rows still waiting in their session's queue (`ThreadSession`). A follow-up
  /// queued mid-turn is appended at once but hidden until it is sent, so streamed output
  /// merges past such rows at the end instead of splitting the reply around them, and they
  /// don't end the current plan.
  package var waitingIDs: Set<String> = []

  public init(items: [ChatItem] = []) {
    storage = items
    reindex()
  }

  private mutating func reindex() {
    toolIndices.removeAll(keepingCapacity: true)
    planIndex = nil
    for (i, item) in storage.enumerated() { index(item, at: i) }
  }

  private mutating func index(_ item: ChatItem, at i: Int) {
    switch item.kind {
    case .tool: if let id = item.tool?.id { toolIndices[id] = i }
    case .user: if !waitingIDs.contains(item.id) { planIndex = nil }
    case .plan: planIndex = i
    default: break
    }
  }

  /// Force the next chunk to start a new item (e.g. after a turn ends).
  public mutating func breakMerge() { mergeBroken = true }

  /// A prompt reached the agent: a plan it sends from now on is a new card.
  package mutating func endPlan() { planIndex = nil }

  /// The row streamed text merges into: the last one, past any queued follow-ups after it.
  private var mergeTarget: Int? {
    var i = storage.count - 1
    while i >= 0, storage[i].kind == .user, waitingIDs.contains(storage[i].id) { i -= 1 }
    return i >= 0 ? i : nil
  }

  /// A streamed mirror edit retains the row's identity, kind and tool index.
  mutating func replacePresentationItem(_ item: ChatItem, at index: Int) {
    storage[index] = item
  }

  public mutating func append(_ item: ChatItem) {
    index(item, at: storage.count)
    storage.append(item)
    if !(item.kind == .user && waitingIDs.contains(item.id)) { lastMessageID = nil }
  }

  package enum ContentUpdate: String {
    case assistant = "agent_message_chunk", thought = "agent_thought_chunk", user = "user_message_chunk"
    case tool = "tool_call", toolUpdate = "tool_call_update", plan
  }

  /// What one content update did to `items`, so a batched flush can publish
  /// just the changed rows.
  package enum Edit: Equatable {
    case none
    /// Exactly this index was edited in place, or appended (index == old count).
    /// A subagent child event / codex fold reports the top-level card it changed.
    case row(Int)
    /// Anything else (or not sure): the caller must re-sync all rows.
    case unknown
  }

  package mutating func apply(_ kind: ContentUpdate, _ update: JSON, now: Date) -> Edit {
    let before = storage.count
    let i: Int?
    switch kind {
    case .assistant: i = chunk(.assistant, update, now)
    case .thought: i = chunk(.thought, update, now)
    case .user: i = chunk(.user, update, now)
    case .tool, .toolUpdate: i = upsertTool(update, now)
    case .plan: i = plan(update, now)
    }
    // Content updates only edit one row in place or append one; anything else
    // (removal, multi-append) is reported as unknown so the UI rebuilds.
    switch storage.count {
    case before: return i.map { $0 < before ? .row($0) : .unknown } ?? .none
    case before + 1: return i == before ? .row(before) : .unknown
    default: return .unknown
    }
  }

  @discardableResult
  public mutating func apply(_ update: JSON, now: Date = Date()) -> [SessionEffect] {
    guard let kind = update["sessionUpdate"]?.string else { return [] }
    if let content = ContentUpdate(rawValue: kind) {
      _ = apply(content, update, now: now)
      return []
    }
    switch kind {
    case "current_mode_update":
      if let m = update["currentModeId"]?.string { return [.mode(m)] }
    case "config_option_update":
      if let o = update["configOptions"] { return [.configOptions(o)] }
    case "available_commands_update":
      return [.commands(Self.commands(update["availableCommands"]))]
    case "usage_update":
      var fx: [SessionEffect] = [.usage(used: update["used"]?.int, size: update["size"]?.int)]
      let gauges = Self.rateLimitGauges(update["_meta"]?["_claude/rateLimit"])
      if !gauges.isEmpty { fx.append(.rateLimits(gauges)) }
      return fx
    case "session_info_update":
      if let t = update["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
        return [.title(t)]
      }
    default: break
    }
    return []
  }

  // MARK: Chunks

  private mutating func chunk(_ kind: ChatItem.Kind, _ u: JSON, _ now: Date) -> Int? {
    // A prompt that carried an agent switch's handoff comes back with it in front; the
    // transcript shows the user's own words only (and replays line up against them).
    let raw = Self.text(of: u["content"])
    let text = kind == .user ? AgentHandoff.strip(raw) : raw
    let mid = u["messageId"]?.string
    defer {
      lastMessageID = mid
      mergeBroken = false
    }
    if !mergeBroken, let last = mergeTarget, storage[last].kind == kind,
      mid == nil || lastMessageID == nil || mid == lastMessageID
    {
      guard !text.isEmpty else { return nil }
      storage[last].text += text
      return last
    }
    guard !text.isEmpty || kind != .assistant else { return nil }
    append(ChatItem(kind: kind, text: text, date: now))
    return storage.count - 1
  }

  /// Text for an ACP ContentBlock.
  public static func text(of block: JSON?) -> String {
    guard let b = block else { return "" }
    switch b["type"]?.string {
    case "text": return b["text"]?.string ?? ""
    case "image": return "[image]"
    case "audio": return "[audio]"
    case "resource_link":
      return "[\(b["name"]?.string ?? b["uri"]?.string ?? "resource")](\(b["uri"]?.string ?? ""))"
    case "resource":
      if let t = b["resource"]?["text"]?.string { return t }
      return "[\(b["resource"]?["uri"]?.string ?? "resource")]"
    default: return b["text"]?.string ?? ""
    }
  }

  // MARK: Tools

  /// Returns the top-level index that changed (see `Edit`).
  private mutating func upsertTool(_ u: JSON, _ now: Date) -> Int? {
    guard let id = u["toolCallId"]?.string else { return nil }
    lastMessageID = nil
    // The index also tells us when a plain top-level call is new. Searching
    // backward for every missing id makes replaying many calls quadratic.
    let parent = u["_meta"]?["claudeCode"]?["parentToolUseId"]?.string
    let completesSubagent = u["rawInput"]?["activityKind"]?.string == "completed"
    guard !foldedToolIDs.contains(id) else { return nil }
    if parent == nil || parent == id, !completesSubagent {
      if let i = toolIndices[id] {
        Self.merge(u, into: &storage[i].tool!)
        Self.trackSubagent(u, in: &storage[i].tool!, now: now)
        return i
      }
      append(Self.newToolItem(id, update: u, now: now))
      return storage.count - 1
    }
    // Subagent-aware: child events nest under their parent (see Subagents.swift).
    let before = storage.count
    let i = Self.upsertTool(u, into: &storage, folded: &foldedToolIDs, now: now)
    for j in before..<storage.count { index(storage[j], at: j) }
    return i
  }

  /// Build a ToolInfo from a ToolCall object (e.g. inside request_permission).
  public static func tool(from j: JSON) -> ToolInfo? {
    guard let id = j["toolCallId"]?.string else { return nil }
    var t = ToolInfo(id: id, title: "")
    merge(j, into: &t)
    if t.title.isEmpty { t.title = j["name"]?.string ?? "Tool call" }
    return t
  }

  /// Apply the fields present in a tool_call / tool_call_update. Absent fields
  /// are left unchanged; present collections replace.
  public static func merge(_ u: JSON, into t: inout ToolInfo) {
    if let s = u["title"]?.string, !s.isEmpty { t.title = s }
    if let s = u["kind"]?.string { t.kind = s }
    if let s = u["status"]?.string { t.status = s }
    if let c = u["content"]?.array { t.content = c.compactMap(toolContent) }
    if let l = u["locations"]?.array {
      t.locations = l.compactMap { loc in
        guard let p = loc["path"]?.string else { return nil }
        if let line = loc["line"]?.int { return "\(p):\(line)" }
        return p
      }
    }
    if let raw = u["rawInput"] ?? u["args"], !raw.isNull {
      if let o = raw.object, o.isEmpty {
        // claude streams the input: initial `{}` carries nothing
      } else {
        t.rawInput = raw.string ?? raw.pretty
      }
    }
    // codex streams command output in _meta (we advertise terminal=false).
    if let delta = u["_meta"]?["terminal_output_delta"]?["data"]?.string {
      if t.rawOutput == nil { t.rawOutput = "" }
      t.rawOutput! += delta
    }
    if let out = u["rawOutput"], !out.isNull {
      if let s = out.string {
        t.rawOutput = s
      } else if let o = out.object, Set(o.keys).isSubset(of: ["exit_code", "exitCode", "signal"]) {
        // codex: {exit_code} after streamed output. Keep the output; note failures.
        let code = (o["exit_code"] ?? o["exitCode"])?.int
        if t.rawOutput == nil || t.rawOutput!.isEmpty {
          t.rawOutput = code.map { "exit code \($0)" } ?? out.pretty
        } else if let code, code != 0 {
          t.rawOutput! += (t.rawOutput!.hasSuffix("\n") ? "" : "\n") + "[exit code \(code)]"
        }
      } else if out.object?.isEmpty == true || out.array?.isEmpty == true {
        // agy sends `{}` on completion: nothing to show
      } else if u["_meta"]?["terminal_output_delta"] == nil {
        t.rawOutput = out.pretty
      }
    }
  }

  static func toolContent(_ c: JSON) -> ToolContent? {
    switch c["type"]?.string {
    case "content":
      let s = text(of: c["content"])
      return s.isEmpty ? nil : .text(s)
    case "diff":
      guard let path = c["path"]?.string else { return nil }
      return .diff(path: path, oldText: c["oldText"]?.string, newText: c["newText"]?.string ?? "")
    case "terminal":
      return c["terminalId"]?.string.map { .terminal(id: $0) }
    default:
      return nil
    }
  }

  // MARK: Plan

  private mutating func plan(_ u: JSON, _ now: Date) -> Int? {
    let entries: [PlanEntry] = (u["entries"]?.array ?? []).map {
      PlanEntry(
        content: $0["content"]?.string ?? "", status: $0["status"]?.string ?? "pending",
        priority: $0["priority"]?.string)
    }
    // Plans are sent whole: update this turn's plan in place.
    lastMessageID = nil
    if let i = planIndex {
      storage[i].plan = entries
      return i
    }
    append(ChatItem(kind: .plan, plan: entries, date: now))
    return storage.count - 1
  }

  // MARK: Session state helpers

  public static func commands(_ j: JSON?) -> [SessionChoice] {
    (j?.array ?? []).compactMap { c in
      guard let name = c["name"]?.string else { return nil }
      return SessionChoice(id: name, name: name, detail: c["description"]?.string)
    }
  }

  /// Claude's `_meta["_claude/rateLimit"]` → gauges (percent 0–100).
  public static func rateLimitGauges(_ j: JSON?) -> [UsageGauge] {
    guard let j else { return [] }
    func gauge(_ name: String, _ w: JSON) -> UsageGauge? {
      guard let u = w["utilization"]?.double else { return nil }
      return UsageGauge(
        label: windowLabel(name), percent: u * 100,
        resetsAt: w["resetsAt"]?.double.map { Date(timeIntervalSince1970: $0) })
    }
    if let windows = j["unifiedWindows"]?.object {
      return windows.sorted(by: { $0.key < $1.key }).compactMap { gauge($0.key, $0.value) }
    }
    if let type = j["rateLimitType"]?.string, let g = gauge(type, j) { return [g] }
    return []
  }

  public static func windowLabel(_ name: String) -> String {
    switch name {
    case "five_hour": return "5h"
    case "seven_day": return "7d"
    case "seven_day_opus": return "7d opus"
    case "seven_day_sonnet": return "7d sonnet"
    default:
      return name.replacingOccurrences(of: "seven_day", with: "7d")
        .replacingOccurrences(of: "five_hour", with: "5h")
        .replacingOccurrences(of: "_", with: " ")
    }
  }
}

extension TranscriptReducer {
  /// Combine our cached transcript with a `session/load` replay.
  ///
  /// The cache is authoritative (it has tool calls/diffs agents don't replay).
  /// But if the replay has more user turns than the cache (the conversation
  /// continued elsewhere, e.g. in the agent's own TUI), the extra turns are
  /// appended after the cache. Turns are aligned by user-message text order.
  public static func mergeReplay(cache: [ChatItem], replay: [ChatItem]) -> [ChatItem] {
    if cache.isEmpty { return replay }
    func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    let cachedUsers = cache.filter { $0.kind == .user }.map { norm($0.text) }
    let replayUserIdx = replay.indices.filter { replay[$0].kind == .user }
    let replayUsers = replayUserIdx.map { norm(replay[$0].text) }
    guard replayUsers.count > cachedUsers.count else { return cache }
    if cachedUsers.isEmpty { return cache + replay }  // cache held only notices
    // Index (into replayUsers) of the last cached user turn found in the replay.
    let matched = replayUsers.prefix(cachedUsers.count).elementsEqual(cachedUsers)
      ? cachedUsers.count - 1 : replayUsers.lastIndex(of: cachedUsers[cachedUsers.count - 1])
    guard let m = matched, m + 1 < replayUserIdx.count else { return cache }
    return cache + replay[replayUserIdx[m + 1]...]
  }
}

/// The pickers derived from an agent's `modes` / `models` / `configOptions`.
public struct SessionOptions: Hashable, Sendable {
  public var modes: [SessionChoice] = []
  public var currentMode: String?
  public var models: [SessionChoice] = []
  public var currentModel: String?
  /// When set, the model is changed with `session/set_config_option` on this id
  /// (claude only exposes it this way; for codex/agy it pairs with a separate
  /// effort option). Otherwise `session/set_model`.
  public var modelConfigID: String?
  public var settings: [SessionSetting] = []

  public init() {}

  public init(modes: JSON?, models: JSON?, configOptions: JSON?) {
    if let m = modes {
      self.modes = (m["availableModes"]?.array ?? []).compactMap { Self.choice($0, idKey: "id") }
      currentMode = m["currentModeId"]?.string
    }
    if let m = models {
      self.models = (m["availableModels"]?.array ?? []).compactMap { Self.choice($0, idKey: "modelId") }
      currentModel = m["currentModelId"]?.string
    }
    apply(configOptions: configOptions)
  }

  /// Merge a (full) configOptions list.
  public mutating func apply(configOptions: JSON?) {
    guard let opts = configOptions?.array else { return }
    var settings: [SessionSetting] = []
    for o in opts {
      guard let id = o["id"]?.string, (o["type"]?.string ?? "select") == "select" else { continue }
      if Self.hiddenSettingIDs.contains(id) { continue }
      let category = o["category"]?.string
      let choices = Self.flatten(o["options"])
      let current = o["currentValue"]?.string
      if category == "mode" || id == "mode" {
        if modes.isEmpty { modes = choices }
        if let current { currentMode = current }
        continue
      }
      if category == "model" || id == "model" {
        models = choices
        currentModel = current
        modelConfigID = id
        continue
      }
      settings.append(
        SessionSetting(
          id: id, name: o["name"]?.string ?? id, current: current, choices: choices,
          category: category, detail: o["description"]?.string))
    }
    self.settings = settings
  }

  /// Config options never shown as pickers. claude-agent-acp's `agent` picks a
  /// main-thread persona from the user's installed subagents; it is rarely what
  /// anyone wants mid-thread and just clutters the composer.
  static let hiddenSettingIDs: Set<String> = ["agent"]

  static func choice(_ j: JSON, idKey: String) -> SessionChoice? {
    guard let id = j[idKey]?.string else { return nil }
    return SessionChoice(id: id, name: j["name"]?.string ?? id, detail: j["description"]?.string)
  }

  /// Options may be flat `{value,name}` or grouped `{group,name,options:[…]}`.
  static func flatten(_ j: JSON?) -> [SessionChoice] {
    var out: [SessionChoice] = []
    for o in j?.array ?? [] {
      if let sub = o["options"]?.array {
        out += flatten(.array(sub))
      } else if let v = o["value"]?.string {
        out.append(SessionChoice(id: v, name: o["name"]?.string ?? v, detail: o["description"]?.string))
      }
    }
    return out
  }
}
