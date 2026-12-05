import Foundation

/// A subagent launched by a tool call (see `ToolInfo.subagent`).
///
/// Wire formats (captured, see Tests/Fixtures/acp/{claude,codex}/*subagent*):
/// - claude-agent-acp: the parent emits a tool call with `_meta.claudeCode.toolName`
///   "Agent" (older: "Task"), `rawInput {description, prompt, subagent_type,
///   run_in_background}`. The subagent's own tool calls arrive as ordinary
///   `tool_call`/`tool_call_update`s carrying `_meta.claudeCode.parentToolUseId`
///   = the parent's toolCallId (its text messages are not streamed). Completion:
///   `_meta.claudeCode.toolResponse {status:"completed", agentId, agentType,
///   handbackReport{text}, content, totalDurationMs, totalToolUseCount}` then the
///   parent's `status:"completed"`. Background (async) agents instead complete the
///   parent at once with `toolResponse {status:"async_launched", isAsync, agentId}`
///   and keep streaming child events; they report through a `SubagentHandback`
///   child tool call (`rawInput.message`).
/// - codex-acp: a `tool_call` titled "Start subagent <name>" with `rawInput
///   {agentThreadId, agentPath, activityKind:"started"}`, later a separate
///   "Complete subagent <name>" call with `activityKind:"completed"`. No child
///   events or results are sent.
public struct SubagentInfo: Codable, Hashable, Sendable {
  public enum Status: String, Codable, Sendable {
    case running, done, failed
    /// Interrupted (turn cancelled, agent exited) before it reported back.
    case stopped
  }

  /// e.g. "Explore", "general-purpose" (claude `subagent_type`).
  public var agentType: String?
  /// Short task name (claude `description`, codex agent path name).
  public var name: String
  public var prompt: String?
  public var status: Status
  public var startedAt: Date
  public var endedAt: Date?
  /// Its lifetime is independent of the launching tool call (claude background
  /// agents, codex subagents): the tool completing doesn't end it.
  public var isAsync: Bool
  /// Agent-side id (claude `agentId`, codex `agentThreadId`).
  public var agentID: String?
  public var model: String?
  /// The subagent's final report.
  public var result: String?
  /// Tool-use count reported by the agent at completion (else counted from children).
  public var reportedToolCount: Int?
  public var reportedDurationMs: Int?
  /// The subagent's own transcript (nested tool calls / messages).
  public var children: [ChatItem]

  public init(
    name: String, agentType: String? = nil, prompt: String? = nil, status: Status = .running,
    startedAt: Date = Date(), endedAt: Date? = nil, isAsync: Bool = false, agentID: String? = nil,
    model: String? = nil, result: String? = nil, reportedToolCount: Int? = nil,
    reportedDurationMs: Int? = nil, children: [ChatItem] = []
  ) {
    self.name = name
    self.agentType = agentType
    self.prompt = prompt
    self.status = status
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.isAsync = isAsync
    self.agentID = agentID
    self.model = model
    self.result = result
    self.reportedToolCount = reportedToolCount
    self.reportedDurationMs = reportedDurationMs
    self.children = children
  }

  public var isRunning: Bool { status == .running }

  /// Number of tool calls the subagent made.
  public var toolCount: Int {
    let counted = children.filter { $0.kind == .tool && !Self.isHandback($0.tool) }.count
    return max(reportedToolCount ?? 0, counted)
  }

  /// Children to show (the handback call is shown as the result instead).
  public var visibleChildren: [ChatItem] {
    children.filter { !Self.isHandback($0.tool) }
  }

  /// Elapsed time at `now` (or until it ended).
  public func elapsed(at now: Date = Date()) -> TimeInterval {
    max(0, (endedAt ?? now).timeIntervalSince(startedAt))
  }

  static func isHandback(_ t: ToolInfo?) -> Bool { t?.title == SubagentInfo.handbackTool }
  static let handbackTool = "SubagentHandback"
}

/// A subagent somewhere in a transcript (possibly nested inside another).
public struct SubagentEntry: Identifiable, Hashable, Sendable {
  /// The launching tool call's id.
  public var id: String { tool.id }
  public var tool: ToolInfo
  public var info: SubagentInfo { tool.subagent! }
  /// 0 = launched by the main agent.
  public var depth: Int
}

// MARK: - Reducer support

extension TranscriptReducer {
  /// Insert or update a tool call in `items`, routing subagent child events into
  /// their parent's `subagent.children`. `folded` holds tool ids that were absorbed
  /// into another card (codex "Complete subagent" calls).
  ///
  /// Returns the index in `items` that changed (a nested child edit reports its
  /// top-level ancestor; a fold reports the absorbing card), or nil if nothing did.
  @discardableResult
  static func upsertTool(_ u: JSON, into items: inout [ChatItem], folded: inout Set<String>, now: Date) -> Int? {
    guard let id = u["toolCallId"]?.string else { return nil }
    if folded.contains(id) { return nil }

    // A subagent's own tool call → nest under the parent (when we know it).
    if let parent = u["_meta"]?["claudeCode"]?["parentToolUseId"]?.string, parent != id {
      let found = mutateTool(parent, in: &items) { p in
        guard var sa = p.subagent else { return }
        p.subagent = nil  // avoid copying children on write
        var kids = sa.children
        sa.children = []
        upsertTool(u, into: &kids, folded: &folded, now: now)
        sa.children = kids
        noteChildActivity(u, childID: id, in: &sa, now: now)
        p.subagent = sa
      }
      if let found { return found }
    }

    // codex: "Complete subagent X" ends the matching "Start subagent X" card.
    if let raw = u["rawInput"], raw["activityKind"]?.string == "completed",
      let thread = raw["agentThreadId"]?.string
    {
      let found = mutateSubagent(agentID: thread, in: &items) { sa in
        if sa.status == .running {
          sa.status = u["status"]?.string == "failed" ? .failed : .done
          sa.endedAt = now
        }
      }
      if let found {
        folded.insert(id)
        return found
      }
    }

    if let i = items.lastIndex(where: { $0.kind == .tool && $0.tool?.id == id }) {
      var t = items[i].tool!
      merge(u, into: &t)
      trackSubagent(u, in: &t, now: now)
      items[i].tool = t
      return i
    } else {
      items.append(newToolItem(id, update: u, now: now))
      return items.count - 1
    }
  }

  static func newToolItem(_ id: String, update: JSON, now: Date) -> ChatItem {
    var tool = ToolInfo(id: id, title: "")
    merge(update, into: &tool)
    if tool.title.isEmpty { tool.title = update["name"]?.string ?? "Tool call" }
    trackSubagent(update, in: &tool, now: now)
    return ChatItem(id: "tool-\(id)-\(UUID().uuidString.prefix(8))", kind: .tool, tool: tool, date: now)
  }

  /// Child event bookkeeping on the parent subagent.
  private static func noteChildActivity(_ u: JSON, childID: String, in sa: inout SubagentInfo, now: Date) {
    let toolName = u["_meta"]?["claudeCode"]?["toolName"]?.string ?? u["name"]?.string
    guard toolName == SubagentInfo.handbackTool else { return }
    if let msg = u["rawInput"]?["message"]?.string, !msg.isEmpty { sa.result = msg }
    if u["status"]?.string == "completed", sa.isAsync, sa.status == .running {
      sa.status = .done
      sa.endedAt = now
    }
  }

  /// Create / update `t.subagent` from a launching tool call's update.
  static func trackSubagent(_ u: JSON, in t: inout ToolInfo, now: Date) {
    let cc = u["_meta"]?["claudeCode"]
    let toolName = cc?["toolName"]?.string ?? u["name"]?.string
    let raw = u["rawInput"]

    if t.subagent == nil {
      if toolName == "Agent" || toolName == "Task" {
        t.subagent = SubagentInfo(name: "", startedAt: now)
      } else if raw?["activityKind"]?.string == "started", let thread = raw?["agentThreadId"]?.string {
        // codex
        let path = raw?["agentPath"]?.string ?? ""
        let name = path.split(separator: "/").last.map(String.init)
          ?? t.title.replacingOccurrences(of: "Start subagent ", with: "")
        t.subagent = SubagentInfo(name: name, startedAt: now, isAsync: true, agentID: thread)
        return
      } else {
        return
      }
    }
    guard var sa = t.subagent else { return }
    defer { t.subagent = sa }

    if let r = raw?.object {
      if let d = r["description"]?.string, !d.isEmpty { sa.name = d }
      if let p = r["prompt"]?.string, !p.isEmpty { sa.prompt = p }
      if let a = r["subagent_type"]?.string, !a.isEmpty { sa.agentType = a }
      if r["run_in_background"]?.bool == true { sa.isAsync = true }
    }
    if sa.name.isEmpty, t.title != "Task", t.title != "Agent" { sa.name = t.title }

    if let resp = cc?["toolResponse"], resp.object != nil {
      if let a = resp["agentId"]?.string { sa.agentID = a }
      if let m = resp["resolvedModel"]?.string { sa.model = m }
      if let a = resp["agentType"]?.string, !a.isEmpty { sa.agentType = a }
      if let p = resp["prompt"]?.string, sa.prompt == nil { sa.prompt = p }
      switch resp["status"]?.string {
      case "async_launched":
        sa.isAsync = true
      case "completed":
        if let text = resp["handbackReport"]?["text"]?.string, !text.isEmpty {
          sa.result = text
        } else if sa.result == nil {
          let text = (resp["content"]?.array ?? []).map { TranscriptReducer.text(of: $0) }.joined()
          if !text.isEmpty { sa.result = text }
        }
        if let n = resp["totalToolUseCount"]?.int { sa.reportedToolCount = n }
        if let ms = resp["totalDurationMs"]?.int { sa.reportedDurationMs = ms }
        sa.status = .done
        sa.endedAt = sa.endedAt ?? now
      default: break
      }
    }

    // The launching call's own status ends a foreground subagent.
    if !sa.isAsync, sa.status == .running {
      switch u["status"]?.string {
      case "completed":
        sa.status = .done
        sa.endedAt = now
        if sa.result == nil, let out = t.rawOutput, !out.isEmpty { sa.result = out }
      case "failed":
        sa.status = .failed
        sa.endedAt = now
        if sa.result == nil, let out = t.rawOutput, !out.isEmpty { sa.result = out }
      default: break
      }
    }
  }

  /// Apply `body` to the tool call `id`, searching nested subagent transcripts too.
  /// Returns the index in `items` (the top-level ancestor) that changed.
  @discardableResult
  static func mutateTool(_ id: String, in items: inout [ChatItem], _ body: (inout ToolInfo) -> Void) -> Int? {
    for i in items.indices.reversed() {
      guard items[i].kind == .tool, var t = items[i].tool else { continue }
      if t.id == id {
        // Drop the array's reference too, so a body that edits `subagent.children` (every
        // native child event) mutates them in place instead of copying the whole list
        // whenever the reducer is their only owner (a load replay, for example).
        items[i].tool = nil
        body(&t)
        items[i].tool = t
        return i
      }
      guard var sa = t.subagent, !sa.children.isEmpty else { continue }
      t.subagent = nil
      items[i].tool = nil  // drop extra references so children mutate in place
      var kids = sa.children
      sa.children = []
      let found = mutateTool(id, in: &kids, body)
      sa.children = kids
      t.subagent = sa
      items[i].tool = t
      if found != nil { return i }
    }
    return nil
  }

  /// Returns the index in `items` (the top-level ancestor) that changed.
  @discardableResult
  static func mutateSubagent(agentID: String, in items: inout [ChatItem], _ body: (inout SubagentInfo) -> Void) -> Int? {
    for i in items.indices.reversed() {
      guard items[i].kind == .tool, var t = items[i].tool, var sa = t.subagent else { continue }
      if sa.agentID == agentID {
        body(&sa)
        t.subagent = sa
        items[i].tool = t
        return i
      }
      guard !sa.children.isEmpty else { continue }
      var kids = sa.children
      if mutateSubagent(agentID: agentID, in: &kids, body) != nil {
        sa.children = kids
        t.subagent = sa
        items[i].tool = t
        return i
      }
    }
    return nil
  }

  // MARK: Queries

  /// All subagents in `items`, depth-first in launch order.
  public static func subagents(in items: [ChatItem], depth: Int = 0) -> [SubagentEntry] {
    subagents(in: items[...], depth: depth)
  }

  private static func subagents(in items: ArraySlice<ChatItem>, depth: Int = 0) -> [SubagentEntry] {
    var out: [SubagentEntry] = []
    for item in items {
      guard let t = item.tool, let sa = t.subagent else { continue }
      out.append(SubagentEntry(tool: t, depth: depth))
      out += subagents(in: sa.children, depth: depth + 1)
    }
    return out
  }

  /// Subagents worth showing in the strip: any still running, plus those launched
  /// (at top level) since the last user message.
  public static func recentSubagents(in items: [ChatItem]) -> [SubagentEntry] {
    let start = (items.lastIndex(where: { $0.kind == .user }) ?? -1) + 1
    return recentSubagents(in: items, startingAt: start)
  }

  static func recentSubagents(in items: [ChatItem], startingAt start: Int) -> [SubagentEntry] {
    let recent = subagents(in: items[start...])
    if start == 0 { return recent }
    let recentIDs = Set(recent.map(\.id))
    return subagents(in: items[..<start]).filter { $0.info.isRunning || recentIDs.contains($0.id) } + recent
  }

  /// The tool call `id`, wherever it is (top level or inside a subagent).
  public static func findTool(_ id: String, in items: [ChatItem]) -> ToolInfo? {
    for item in items.reversed() {
      guard let t = item.tool else { continue }
      if t.id == id { return t }
      if let kids = t.subagent?.children, let found = findTool(id, in: kids) { return found }
    }
    return nil
  }

  /// Mark running subagents as stopped (turn cancelled, agent gone). With
  /// `includeAsync == false` only foreground ones (background ones outlive a turn).
  /// Returns true if anything changed.
  @discardableResult
  public static func stopSubagents(in items: inout [ChatItem], includeAsync: Bool, now: Date = Date()) -> Bool {
    var changed = false
    for i in items.indices {
      guard var t = items[i].tool, var sa = t.subagent else { continue }
      var touched = false
      if sa.status == .running, includeAsync || !sa.isAsync {
        sa.status = .stopped
        sa.endedAt = now
        touched = true
      }
      if !sa.children.isEmpty, stopSubagents(in: &sa.children, includeAsync: includeAsync, now: now) {
        touched = true
      }
      if touched {
        t.subagent = sa
        items[i].tool = t
        changed = true
      }
    }
    return changed
  }
}
