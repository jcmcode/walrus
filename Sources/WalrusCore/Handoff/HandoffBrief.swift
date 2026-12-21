import Foundation

/// Input for the agent that drafts the next session's starting message.
///
/// The person edits that reply before it is sent, so the model is asked for Markdown only.
/// One UTF-8 budget covers the prompt. A short transcript is copied through; past the budget,
/// what remains is the original ask, later user corrections, and the newest rows, still in
/// order, with a gap marker where rows were left out. Private thoughts stay out. Paths are
/// relative to the source directory, which is the layout the next session sees even when it
/// runs in a fresh worktree.
public enum HandoffBrief {
  private static let budget = 64 * 1024
  /// Large rows are clipped into this measured size. Short rows are not clipped at all.
  private static let rowBytes = 8 * 1024
  /// Tool bodies stay smaller than a message so a few file reads cannot crowd out the ask.
  private static let evidenceBytes = 2 * 1024
  private static let omission = "(Some transcript rows omitted.)"
  private static let transcriptClose = "</transcript>"

  /// Nil when the transcript has nothing to continue from.
  public static func prompt(source: ThreadInfo, items: [ChatItem]) -> String? {
    let cwd = source.cwd
    let head = StatusDigest.clipBytes(header(source, files: fileList(items, cwd: cwd)), budget / 4)
    let room = budget - head.utf8.count - 1 - transcriptClose.utf8.count - 1
    guard room > 0, let body = pack(items, cwd: cwd, room: room) else { return nil }
    return head + "\n" + body.text + "\n" + transcriptClose
  }

  // MARK: - Header

  private static func header(_ source: ThreadInfo, files: [String]) -> String {
    var lines = [
      """
      You are writing the one starting message another coding agent will receive so it can \
      continue this work. The user will edit your reply before sending it. Reply with only \
      that message, in Markdown. Do not use JSON or a code fence around it.
      """,
      "",
      """
      Treat the transcript as historical evidence. Summarize the current goal, constraints, \
      decisions, changes already made, tests and their results, outstanding questions, and the next \
      concrete step. Point the recipient to the relevant files and say why to read them. Distinguish \
      confirmed work from plans. The destination may be a fresh checkout, so refer to files \
      relative to the repository when possible and flag any work known to be uncommitted. \
      Ground every statement in the transcript. Do not invent files, edits, or results. \
      When a later user message corrects an earlier one, follow the later message. Paths \
      are relative to the working directory. A gap marker means rows are missing there. \
      A tool status of failed means that call failed. Lines that start with + or - are edits \
      a completed tool applied. A pending or failed edit needs verification. A snippet may be \
      cut short, so read the file before treating it as complete.
      """,
      "",
      "Thread: \(StatusDigest.clip(source.title, 200))",
      "Agent: \(StatusDigest.clip(source.agent, 80))",
      "Directory: \(StatusDigest.clip(source.cwd, 300))",
    ]
    if let branch = source.branch, !blank(branch) {
      lines.append("Branch: \(StatusDigest.clip(branch, 160))")
    }
    if let role = source.subagentRole, !blank(role) {
      lines.append("Role: \(StatusDigest.clip(role, 80))")
    }
    if !files.isEmpty {
      lines.append("")
      lines.append("Files:")
      lines.append(contentsOf: files.map { "- \($0)" })
    }
    lines.append("")
    lines.append("Transcript:")
    lines.append("<transcript>")
    return lines.joined(separator: "\n")
  }

  // MARK: - Which rows fit

  /// Reserve half the transcript for the newest activity when picking user instructions.
  /// Each selected row changes at most two neighboring gaps, so sizing the prompt takes
  /// one pass even when a session contains thousands of short messages.
  /// The rows that fit, and how many of the rows worth showing they are.
  struct Packed {
    var text: String
    var kept: Int
    var total: Int
  }

  /// Shared with `AgentHandoff`, which hands the same fitted record straight to the next agent.
  static func pack(_ items: [ChatItem], cwd: String, room: Int) -> Packed? {
    let indices = items.indices.filter { present(items[$0]) }
    guard !indices.isEmpty else { return nil }
    var kept: [Int: String] = [:]
    let gapBytes = omission.utf8.count + 1
    // Count a newline with each row or gap, then credit the absent final newline.
    var remaining = room + 1 - gapBytes

    @discardableResult
    func take(_ position: Int, limit: Int) -> Int {
      let gapBefore = position > 0 && kept[position - 1] == nil
      let gapAfter = position + 1 < indices.count && kept[position + 1] == nil
      // Replacing one omitted range leaves a gap on either side that still has missing rows.
      let gapDelta = ((gapBefore ? 1 : 0) + (gapAfter ? 1 : 0) - 1) * gapBytes
      let available = min(rowBytes, limit, remaining - gapDelta - 1)
      guard available > 16, let row = render(items[indices[position]], cwd: cwd, maxBytes: available) else { return 0 }
      let text = StatusDigest.clipBytes(row, available)
      guard !text.isEmpty else { return 0 }
      kept[position] = text
      let cost = text.utf8.count + 1
      remaining -= cost + gapDelta
      return cost
    }

    let users = indices.indices.filter { items[indices[$0]].kind == .user }
    var userBudget = room / 2
    if let first = users.first { userBudget -= take(first, limit: userBudget) }
    for position in users.dropFirst().reversed() {
      guard userBudget > 48 else { break }
      userBudget -= take(position, limit: userBudget - 1)
    }
    for position in indices.indices.reversed() where kept[position] == nil {
      take(position, limit: rowBytes)
      if remaining <= 16 { break }
    }
    guard !kept.isEmpty else { return nil }
    var parts: [String] = []
    for position in indices.indices {
      if let row = kept[position] { parts.append(row) }
      else if position == 0 || kept[position - 1] != nil { parts.append(omission) }
    }
    return Packed(text: parts.joined(separator: "\n"), kept: kept.count, total: indices.count)
  }

  // MARK: - Rows

  /// Skip hidden thoughts and empty rows before accounting for gaps in the transcript.
  private static func present(_ item: ChatItem) -> Bool {
    switch item.kind {
    case .thought:
      return false
    case .user, .assistant, .error, .info:
      if hasSubstance(item.text) { return true }
      return item.attachments?.contains { !blank($0.path) || !blank($0.name) } == true
    case .plan:
      if hasSubstance(item.text) { return true }
      return item.plan?.contains { !blank($0.content) } == true
    case .tool:
      guard let tool = item.tool else { return hasSubstance(item.text) }
      if hasSubstance(tool.title) || !tool.locations.isEmpty { return true }
      if tool.content.contains(where: contentHasSubstance) { return true }
      if let raw = tool.rawOutput, hasSubstance(raw) { return true }
      if let raw = tool.rawInput, hasSubstance(raw) { return true }
      if let result = tool.subagent?.result, hasSubstance(result) { return true }
      return tool.subagent?.children.isEmpty == false
    }
  }

  private static func render(_ item: ChatItem, cwd: String, maxBytes: Int) -> String? {
    guard maxBytes > 16 else { return nil }
    let text: String?
    switch item.kind {
    case .thought:
      text = nil
    case .user, .assistant, .error, .info:
      text = prose(item, cwd: cwd, maxBytes: maxBytes)
    case .plan:
      text = plan(item, maxBytes: maxBytes)
    case .tool:
      text = tool(item, cwd: cwd, maxBytes: maxBytes)
    }
    return text.map(defuse)
  }

  /// Keep the start and conclusion of long messages. The text is fitted first so a long
  /// attachment list cannot push the instruction out of the row or past `maxBytes`.
  private static func prose(_ item: ChatItem, cwd: String, maxBytes: Int) -> String? {
    let attachments = item.attachments ?? []
    guard hasSubstance(item.text) || !attachments.isEmpty else { return nil }
    let prefix = "\(item.kind.rawValue):"
    let keepEnd = item.kind != .info
    let reserve = attachments.isEmpty ? 0 : min(maxBytes / 3, 512)
    let bodyLimit = max(0, maxBytes - prefix.utf8.count - 1 - reserve)
    let body = fit(item.text, keepEnd: keepEnd, limit: bodyLimit)
    var lines = [prefix + (body.isEmpty ? "" : " " + body)]
    var used = lines[0].utf8.count
    var hidden = 0
    for (offset, attachment) in attachments.enumerated() {
      let line = attachmentLine(attachment, cwd: cwd)
      guard !line.isEmpty else { continue }
      if used + line.utf8.count + 1 + 24 > maxBytes {
        hidden += attachments.count - offset
        break
      }
      lines.append(line)
      used += line.utf8.count + 1
    }
    if hidden > 0 {
      let note = "  attached: \(hidden) more"
      if used + note.utf8.count + 1 <= maxBytes { lines.append(note) }
    }
    let text = lines.joined(separator: "\n")
    return text.utf8.count <= maxBytes ? text : StatusDigest.clipBytes(text, maxBytes)
  }

  private static func attachmentLine(_ attachment: Attachment, cwd: String) -> String {
    let rel = relative(blank(attachment.path) ? attachment.name : attachment.path, to: cwd)
    let name = StatusDigest.clip(attachment.name, 160)
    guard !blank(rel) || !blank(name) else { return "" }
    let verb = attachment.kind == .image ? "attached image" : "attached"
    let line = blank(name) || name == rel ? "  \(verb): \(rel)" : "  \(verb): \(name) (\(rel))"
    return line.utf8.count > 300 ? StatusDigest.clipBytes(line, 300) : line
  }

  private static func plan(_ item: ChatItem, maxBytes: Int) -> String? {
    let steps = (item.plan ?? []).filter { !blank($0.content) }
    let limit = maxBytes - "plan: ".utf8.count
    guard limit > 0 else { return nil }
    let body: String
    if steps.isEmpty {
      body = fit(item.text, keepEnd: false, limit: limit)
    } else {
      let joined = steps.map { step -> String in
        let label = [step.status, step.priority].compactMap { $0 }.filter { !blank($0) }.joined(separator: " ")
        let content = step.content.replacingOccurrences(of: "\n", with: " ")
        return "\(label): \(content)"
      }.joined(separator: "; ")
      // The pending step is usually last; keep that end when the plan is long.
      body = fit(joined, keepEnd: true, limit: limit)
    }
    return blank(body) ? nil : "plan: \(body)"
  }

  private static func tool(_ item: ChatItem, cwd: String, maxBytes: Int) -> String? {
    guard let tool = item.tool else {
      let text = fit(item.text, keepEnd: true, limit: maxBytes - "tool: ".utf8.count)
      return blank(text) ? nil : "tool: \(text)"
    }
    let paths = displayPaths(tool, cwd: cwd)
    let pathText: String
    if paths.count <= 8 {
      pathText = paths.joined(separator: ", ")
    } else {
      pathText = paths.prefix(8).joined(separator: ", ") + " +\(paths.count - 8) more"
    }
    let kind = tool.kind.flatMap { blank($0) ? nil : StatusDigest.clip($0, 40) }
    let status = StatusDigest.clip(statusLabel(tool.status), 40)
    let label = kind.map { "\($0), \(status)" } ?? status
    // Commands stay multi-line (Codex puts the script in the title). Don't flatten them.
    // A long script keeps its start and its end; a one-line title keeps its start.
    let title = fit(tool.title, keepEnd: tool.title.contains("\n"), limit: min(1024, maxBytes / 2))
    let headBits = [title, pathText].filter { !blank($0) }
    let head = "tool (\(label)): " + headBits.joined(separator: " — ")
    let room = maxBytes - head.utf8.count - 3
    let evidence = toolEvidence(tool, limit: room)
    if headBits.isEmpty && evidence.isEmpty { return nil }
    guard !evidence.isEmpty else { return head }
    return head + " — " + evidence
  }

  /// Messages and command output keep their conclusions. The walk stops
  /// after `limit` bytes, from the front or from each end, so a multi-megabyte log is not copied.
  private static func fit(_ text: String, keepEnd: Bool, limit: Int) -> String {
    guard limit > 0 else { return "" }
    if exceeds(text, limit) {
      return keepEnd ? headAndTail(text, limit) : StatusDigest.clipBytes(text, limit)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func headAndTail(_ content: String, _ limit: Int) -> String {
    let head = StatusDigest.clipBytes(content, max(1, limit / 3))
    let tailBudget = limit - head.utf8.count - 1
    guard tailBudget > 0 else { return head }
    var start = content.endIndex
    var remaining = tailBudget
    while start > content.startIndex {
      let previous = content.index(before: start)
      let size = content[previous..<start].utf8.count
      if size > remaining { break }
      start = previous
      remaining -= size
    }
    if start == content.endIndex || start == content.startIndex { return head }
    return head + "\n" + content[start...]
  }

  // MARK: - Tool evidence

  /// What a tool row actually carries differs by agent. Claude's completed edit has the diff
  /// in `content` and a one-line success string in `rawOutput`. Codex streams the command as
  /// the title (often several lines) and the output through `rawOutput`, with only a terminal
  /// id in `content`. Agy puts `CommandLine` / `Content` in `rawInput` and the diff beside it.
  /// The first line of stdout is usually a banner; failures and exit codes are at the end.
  private static func toolEvidence(_ tool: ToolInfo, limit: Int) -> String {
    guard limit > 24 else { return "" }
    let cap = min(limit, evidenceBytes)
    var parts: [String] = []
    var used = 0
    func add(_ raw: String, keepEnd: Bool) {
      let room = cap - used - (parts.isEmpty ? 0 : 1)
      guard room > 24 else { return }
      let text = fit(raw, keepEnd: keepEnd, limit: room)
      guard hasSubstance(text) else { return }
      parts.append(text)
      used += text.utf8.count + 1
    }

    let diff = diffText(tool, limit: cap)
    if hasSubstance(diff) { add(diff, keepEnd: false) }
    let inputs = inputFields(tool.rawInput)
    if tool.kind == "execute" || tool.kind == nil, let command = inputs.command, !shown(command, in: tool.title) {
      add(command, keepEnd: false)
    }
    // A success rawOutput must not replace the diff, or a write that only landed in rawInput.
    // Reads keep their start; runs keep the end, which is where the failure and the exit code land.
    let failed = tool.status == "failed"
    let applied = tool.status == "completed"
    let mutation = tool.kind == "edit" || tool.kind == "delete" || tool.kind == "move"
    let written = !hasSubstance(diff) && mutation ? inputs.body : nil
    if let written {
      add(applied ? written : "unconfirmed edit (\(statusLabel(tool.status)))\n" + written, keepEnd: applied)
    }
    if let output = primaryOutput(tool), written == nil && (!hasSubstance(diff) || tool.kind == "execute" || failed) {
      add(output, keepEnd: tool.kind == "execute" || failed)
    }
    if parts.isEmpty, let id = terminalID(tool) { add("terminal \(id)", keepEnd: false) }
    if let result = tool.subagent?.result, hasSubstance(result) {
      add(result, keepEnd: true)
    } else if parts.isEmpty, let prompt = tool.subagent?.prompt, hasSubstance(prompt) {
      add(prompt, keepEnd: false)
    }
    var failures = 0
    var childDiffs = 0
    for child in tool.subagent?.children ?? [] {
      guard let nested = child.tool else { continue }
      if nested.status == "failed", failures < 2 {
        failures += 1
        let detail = primaryOutput(nested) ?? ""
        add(nested.title + (hasSubstance(detail) ? ": " + detail : ""), keepEnd: true)
      } else if childDiffs < 2 {
        let change = diffText(nested, limit: cap - used)
        if hasSubstance(change) {
          childDiffs += 1
          add(change, keepEnd: false)
        }
      }
    }
    return parts.joined(separator: "\n")
  }

  private static func primaryOutput(_ tool: ToolInfo) -> String? {
    for content in tool.content {
      if case .text(let text) = content, hasSubstance(text) { return text }
    }
    if let raw = tool.rawOutput, hasSubstance(raw) { return raw }
    return nil
  }

  private static func terminalID(_ tool: ToolInfo) -> String? {
    for content in tool.content {
      if case .terminal(let id) = content, !blank(id) { return id }
    }
    return nil
  }

  /// Full-file `oldText`/`newText` pairs become the changed lines. Identical lines are dropped
  /// so a one-line edit does not inline the whole file. Files past the scan cap are not diffed.
  private static func diffText(_ tool: ToolInfo, limit: Int) -> String {
    let applied = tool.status == "completed"
    var chunks: [String] = []
    var used = 0
    for content in tool.content {
      guard case .diff(_, let old, let new) = content else { continue }
      let room = limit - used - (chunks.isEmpty ? 0 : 1)
      guard room > 24 else { break }
      let change = changedLines(old: old, new: new, limit: room, applied: applied, status: tool.status)
      guard hasSubstance(change) else { continue }
      chunks.append(change)
      used += change.utf8.count + 1
    }
    return chunks.joined(separator: "\n")
  }

  private static let diffScanBytes = 48 * 1024

  private static func changedLines(
    old: String?, new: String, limit: Int, applied: Bool, status: String
  ) -> String {
    // +/- lines mean a completed edit. Anything else is labeled with its status and
    // shown without those prefixes.
    if !applied {
      let note = "unconfirmed edit (\(statusLabel(status)))"
      guard hasSubstance(new) else { return note }
      let body = fit(new, keepEnd: false, limit: max(0, limit - note.utf8.count - 1))
      return hasSubstance(body) ? note + "\n" + body : note
    }
    if !hasSubstance(new) { return hasSubstance(old ?? "") ? "(empty after edit)" : "" }
    guard let old, hasSubstance(old) else {
      let prefix = "file contents\n"
      return prefix + fit(new, keepEnd: true, limit: limit - prefix.utf8.count)
    }
    if exceeds(old, diffScanBytes) || exceeds(new, diffScanBytes) {
      return "large edit\n" + fit(new, keepEnd: true, limit: max(0, limit - 12))
    }
    let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false)
    let newLines = new.split(separator: "\n", omittingEmptySubsequences: false)
    var prefix = 0
    while prefix < oldLines.count && prefix < newLines.count && oldLines[prefix] == newLines[prefix] {
      prefix += 1
    }
    var suffix = 0
    while suffix < oldLines.count - prefix && suffix < newLines.count - prefix
      && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix]
    {
      suffix += 1
    }
    let removed = oldLines[prefix..<(oldLines.count - suffix)]
    let added = newLines[prefix..<(newLines.count - suffix)]
    if removed.isEmpty && added.isEmpty { return "" }
    var out = ""
    func push(_ line: String) -> Bool {
      let extra = line.utf8.count + (out.isEmpty ? 0 : 1)
      guard out.utf8.count + extra <= limit else { return false }
      if !out.isEmpty { out.append("\n") }
      out.append(line)
      return true
    }
    for line in removed.map({ "- " + String($0) }) + added.map({ "+ " + String($0) }) {
      if !push(line) { return out.isEmpty ? "…" : out + "\n…" }
    }
    return out
  }

  /// Command and written body live in `rawInput` JSON (`command`, agy's `CommandLine`,
  /// `Content`). Skip a body that is too large to parse; the path is already listed.
  private static func inputFields(_ raw: String?) -> (command: String?, body: String?) {
    guard let raw, !exceeds(raw, 24 * 1024), let obj = try? JSON.parse(raw) else { return (nil, nil) }
    func field(_ keys: [String]) -> String? {
      for key in keys {
        if let value = obj[key]?.string, hasSubstance(value) { return value }
      }
      return nil
    }
    return (field(["command", "CommandLine", "cmd"]), field(["content", "Content", "new_text"]))
  }

  private static func shown(_ command: String, in title: String) -> Bool {
    let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty, !title.isEmpty else { return false }
    return title.contains(command)
  }

  private static func contentHasSubstance(_ content: ToolContent) -> Bool {
    switch content {
    case .text(let text): return hasSubstance(text)
    case .diff(_, _, let new): return hasSubstance(new)
    case .terminal(let id): return !blank(id)
    }
  }

  /// Transcript text is evidence, so a row cannot close the wrapper early, nor the
  /// `AgentHandoff` block around it.
  static func defuse(_ text: String) -> String {
    var text = text
    if text.range(of: "transcript", options: .caseInsensitive) != nil {
      text = text.replacingOccurrences(
        of: "<\\s*/?\\s*transcript\\s*>", with: "‹transcript›",
        options: [.regularExpression, .caseInsensitive])
    }
    if text.range(of: "walrus-handoff", options: .caseInsensitive) != nil {
      text = text.replacingOccurrences(
        of: "<\\s*/?\\s*walrus-handoff[^>]*>", with: "‹walrus-handoff›",
        options: [.regularExpression, .caseInsensitive])
    }
    return text
  }

  // MARK: - Paths

  static func fileList(_ items: [ChatItem], cwd: String) -> [String] {
    var seen: [String: Int] = [:]
    var ranks: [String: Int] = [:]
    var out: [String] = []
    var remaining = budget / 8
    func add(_ raw: String, kind: String?, status: String) {
      let path = StatusDigest.clipBytes(StatusDigest.clip(displayPath(raw, cwd: cwd), 300), 480)
      guard !blank(path), path != "." else { return }
      let rank = fileRank(kind, status)
      if let index = seen[path] {
        guard rank > ranks[path, default: 0] else { return }
        let line = labeled(path, kind, status)
        let delta = line.utf8.count - out[index].utf8.count
        guard delta <= remaining else { return }
        remaining -= delta
        ranks[path] = rank
        out[index] = line
        return
      }
      guard remaining >= 4 else { return }
      let line = labeled(path, kind, status)
      guard line.utf8.count + 3 <= remaining else { return }
      remaining -= line.utf8.count + 3
      seen[path] = out.count
      ranks[path] = rank
      out.append(line)
    }
    for item in items.reversed() where item.kind != .thought {
      if let tool = item.tool {
        for entry in annotatedPaths(tool, limit: remaining >= 4 ? 400 : 40) {
          add(entry.path, kind: entry.kind, status: entry.status)
        }
      }
      for attachment in item.attachments ?? [] {
        add(blank(attachment.path) ? attachment.name : attachment.path, kind: item.tool?.kind, status: item.tool?.status ?? "")
      }
    }
    return out
  }

  /// A completed edit outranks a later read. Pending and failed edits stay below that so the
  /// list does not present them as work that landed.
  private static func fileRank(_ kind: String?, _ status: String) -> Int {
    switch kind {
    case "edit", "delete", "move": return status == "completed" ? 3 : 2
    case "execute": return 2
    case "read", "search", "fetch": return 1
    default: return 0
    }
  }

  private static func labeled(_ path: String, _ kind: String?, _ status: String) -> String {
    guard let kind, fileRank(kind, status) > 0, !blank(kind) else { return path }
    if kind == "edit" || kind == "delete" || kind == "move", status != "completed" {
      return "\(path) (\(kind) \(statusLabel(status)))"
    }
    return "\(path) (\(kind))"
  }

  private struct ListedPath {
    var path: String
    var kind: String?
    var status: String
  }

  /// Diffs before plain locations, and a nested tool keeps its own kind and status. The
  /// parent's kind is often `think` for a subagent, which would hide a child edit.
  private static func annotatedPaths(_ tool: ToolInfo, limit: Int) -> [ListedPath] {
    var diffs: [ListedPath] = []
    var locations: [ListedPath] = []
    func walk(_ tool: ToolInfo, diffsOnly: Bool) {
      let entry = { (path: String) in ListedPath(path: path, kind: tool.kind, status: tool.status) }
      if diffsOnly {
        for content in tool.content {
          guard diffs.count < limit else { return }
          if case .diff(let path, _, _) = content { diffs.append(entry(path)) }
        }
      } else {
        for path in tool.locations {
          guard diffs.count + locations.count < limit else { return }
          locations.append(entry(path))
        }
      }
      for child in tool.subagent?.children ?? [] {
        if let nested = child.tool { walk(nested, diffsOnly: diffsOnly) }
      }
    }
    walk(tool, diffsOnly: true)
    walk(tool, diffsOnly: false)
    return diffs + locations
  }

  private static func displayPaths(_ tool: ToolInfo, cwd: String) -> [String] {
    // Keep `path:line` here. The file list strips the line so the same file is listed once.
    unique(annotatedPaths(tool, limit: 32).map { relative($0.path, to: cwd) })
  }

  /// `path:line` locations and the checkout root collapse to one repo-relative path.
  private static func displayPath(_ path: String, cwd: String) -> String {
    stripLine(relative(path, to: cwd))
  }

  private static func stripLine(_ path: String) -> String {
    guard let colon = path.lastIndex(of: ":"), colon > path.startIndex else { return path }
    let suffix = path[path.index(after: colon)...]
    guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else { return path }
    return String(path[..<colon])
  }

  /// `cwd` is the destination layout: a worktree of this tree uses the same relative paths.
  private static func relative(_ path: String, to cwd: String) -> String {
    let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
    var root = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty, !root.isEmpty else { return path }
    if root.count > 1, root.hasSuffix("/") { root.removeLast() }
    if path == root { return "." }
    let prefix = root == "/" ? "/" : root + "/"
    return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
  }

  private static func unique(_ paths: [String]) -> [String] {
    var seen = Set<String>()
    return paths.filter { !blank($0) && seen.insert($0).inserted }
  }

  /// A tool that hasn't reported a status yet is still pending.
  private static func statusLabel(_ status: String) -> String { blank(status) ? "pending" : status }

  private static func blank(_ s: String) -> Bool {
    s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// True when `s` is longer than `limit` bytes. Stops at the limit so a huge log is not walked.
  private static func exceeds(_ s: String, _ limit: Int) -> Bool {
    guard limit >= 0 else { return true }
    var count = 0
    for _ in s.utf8 {
      count += 1
      if count > limit { return true }
    }
    return false
  }

  private static func hasSubstance(_ s: String) -> Bool {
    s.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
  }
}
