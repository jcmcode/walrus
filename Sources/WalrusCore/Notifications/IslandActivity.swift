import Foundation

/// A projection of existing sessions. Looking at the island must never start an agent.
package struct IslandActivity: Equatable {
  package enum Phase: Equatable {
    case needsInput, starting, working, finished, ready, failed
  }

  package enum Peek: Equatable {
    case permission(Row)
    case completion(Row)

    package var row: Row {
      switch self {
      case .permission(let row), .completion(let row): return row
      }
    }

    package var id: UUID { row.id }
  }

  package struct Row: Identifiable, Equatable {
    package let thread: ThreadInfo
    package let phase: Phase
    package var id: UUID { thread.id }
    fileprivate let date: Date

    fileprivate var priority: Int {
      switch phase {
      case .needsInput: return 0
      case .starting, .working: return 1
      case .finished, .ready, .failed: return 2
      }
    }
  }

  /// Keep recent finishes available in the open list after the compact announcement retracts.
  package static let peekDuration: TimeInterval = 8
  /// Long enough for a quick click, then tucked away so the banner doesn't obscure app tabs.
  package static let permissionPeekDuration: TimeInterval = 12
  package static let recentDuration: TimeInterval = 5 * 60

  package let rows: [Row]
  package let needsInput: Int
  package let running: Int
  package let activePeek: Peek?
  /// For completion-only callers and tests.
  package var peek: Row? {
    if case .completion(let row) = activePeek { return row }
    return nil
  }
  package var permissionPeek: Row? {
    if case .permission(let row) = activePeek { return row }
    return nil
  }

  package init(
    threads: [ThreadInfo],
    completions: [UUID: Date],
    permissionArrivals: [UUID: Date] = [:],
    dismissedPeeks: Set<UUID> = [],
    showPermissionPeek: Bool = true,
    pinnedPeekID: UUID? = nil,
    suppressNewPeek: Bool = false,
    replyingTo: UUID?,
    now: Date,
    lookup: ((UUID) -> ThreadInfo?)? = nil,
    status: (UUID) -> ThreadStatus?
  ) {
    var seen: Set<UUID> = []
    let resolve = lookup ?? { id in threads.first { $0.id == id } }
    rows = threads.compactMap { thread -> Row? in
      guard !thread.isHidden, !thread.archived, thread.terminalHandoff != true,
        let live = status(thread.id) else { return nil }
      let phase: Phase
      var date = thread.updated
      switch live {
      case .needsInput:
        phase = .needsInput
        if let arrived = permissionArrivals[thread.id] { date = arrived }
      case .starting: phase = .starting
      case .working: phase = .working
      case .idle:
        if let finish = completions[thread.id], now.timeIntervalSince(finish) < Self.recentDuration {
          phase = .finished
          date = finish
        } else if replyingTo == thread.id {
          phase = .ready
        } else { return nil }
      case .error:
        guard replyingTo == thread.id else { return nil }
        phase = .failed
      }
      guard seen.insert(thread.id).inserted, Self.owner(of: thread, lookup: resolve) != nil else { return nil }
      return Row(thread: thread, phase: phase, date: date)
    }.sorted {
      if $0.priority != $1.priority { return $0.priority < $1.priority }
      if $0.date != $1.date { return $0.date > $1.date }
      return $0.id.uuidString < $1.id.uuidString
    }
    needsInput = rows.filter { $0.phase == .needsInput }.count
    running = rows.filter { $0.phase == .starting || $0.phase == .working }.count

    // A hovered banner stays pinned until the pointer leaves or its row resolves: never expire or
    // swap another prompt under the cursor.
    if let pinnedPeekID, !dismissedPeeks.contains(pinnedPeekID),
      let pinned = rows.first(where: { $0.id == pinnedPeekID })
    {
      if pinned.phase == .needsInput && showPermissionPeek {
        activePeek = .permission(pinned)
      } else if pinned.phase == .finished && needsInput == 0 {
        activePeek = .completion(pinned)
      } else {
        activePeek = nil
      }
    } else if suppressNewPeek {
      // Resolved elsewhere: wait until the pointer leaves before putting another prompt's action
      // buttons under it.
      activePeek = nil
    } else if showPermissionPeek,
      let permRow = rows.first(where: {
        $0.phase == .needsInput
          && !dismissedPeeks.contains($0.id)
          && permissionArrivals[$0.id].map({ now.timeIntervalSince($0) < Self.permissionPeekDuration }) == true
      })
    {
      activePeek = .permission(permRow)
    } else if needsInput == 0,
      let doneRow = rows.first(where: {
        $0.phase == .finished
          && !dismissedPeeks.contains($0.id)
          && now.timeIntervalSince($0.date) < Self.peekDuration
      })
    {
      activePeek = .completion(doneRow)
    } else {
      activePeek = nil
    }
  }

  package func visible(expanded: Bool, showWhenIdle: Bool) -> Bool {
    expanded || showWhenIdle || running > 0 || needsInput > 0 || activePeek != nil
  }

  /// Chat and terminal panes own their root thread's subagent sheet. Archiving a root retires its
  /// descendants.
  package static func owner(of thread: ThreadInfo, in threads: [ThreadInfo]) -> UUID? {
    owner(of: thread) { id in threads.first { $0.id == id } }
  }

  /// The island visits only loaded sessions, but an ancestor may live solely in the index.
  package static func owner(of thread: ThreadInfo, lookup: (UUID) -> ThreadInfo?) -> UUID? {
    guard !thread.isHidden, !thread.archived, thread.terminalHandoff != true else { return nil }
    var owner = thread
    var ancestors: Set<UUID> = []
    while let parent = owner.parentThreadID {
      guard ancestors.insert(parent).inserted,
        let next = lookup(parent), !next.archived, !next.isHidden
      else { return nil }
      owner = next
    }
    return owner.id
  }

  /// Only unambiguous one-time actions. Persistent (`allow_always` / `reject_always`) or
  /// multi-variant choices are never hidden behind a generic "Allow" or "Deny"; the UI routes those
  /// to Review.
  package static func quickActions(for prompt: PermissionPrompt) -> (allow: PermissionOption?, deny: PermissionOption?) {
    let allowOnce = prompt.options.filter { $0.kind == "allow_once" }
    let rejectOnce = prompt.options.filter { $0.kind == "reject_once" }
    return (
      allow: allowOnce.count == 1 ? allowOnce.first : nil,
      deny: rejectOnce.count == 1 ? rejectOnce.first : nil
    )
  }

  /// Up to `maxInline` buttons, the rest for a "More" menu with the agent's full labels.
  package static func partitionOptions(
    _ options: [PermissionOption],
    maxInline: Int = 3
  ) -> (inline: [(option: PermissionOption, label: String)], overflow: [PermissionOption]) {
    // Prioritize the primary allow and reject so neither decision is hidden off-card.
    var chosen = options
    if options.count > maxInline {
      func primary(_ kind: String) -> PermissionOption? {
        options.first { $0.kind == kind + "_once" } ?? options.first { $0.kind.hasPrefix(kind) }
      }
      chosen = Array([primary("allow"), primary("reject")].compactMap { $0 }.prefix(maxInline))
      for opt in options where chosen.count < maxInline && !chosen.contains(where: { $0.id == opt.id }) {
        chosen.append(opt)
      }
    }
    let chosenIDs = Set(chosen.map(\.id))

    // Shorten labels only if they stay unambiguous.
    let rawShort = chosen.map { shortLabel(for: $0) }
    let hasCollision = Set(rawShort.map { $0.lowercased() }).count != rawShort.count
    var inline: [(PermissionOption, String)] = []
    var overflow = options.filter { !chosenIDs.contains($0.id) }
    if hasCollision {
      for opt in chosen {
        if opt.name.count <= 22 && !inline.contains(where: { $0.1.lowercased() == opt.name.lowercased() }) {
          inline.append((opt, opt.name))
        } else {
          overflow.insert(opt, at: 0)
        }
      }
    } else {
      inline = zip(chosen, rawShort).map { ($0, $1) }
    }
    return (inline, overflow)
  }

  private static func shortLabel(for option: PermissionOption) -> String {
    if option.name.count <= 16 { return option.name }
    switch option.kind {
    case "allow_once": return "Allow once"
    case "allow_always": return "Allow always"
    case "reject_once": return "Deny"
    case "reject_always": return "Always deny"
    default: return String(option.name.prefix(15)) + "…"
    }
  }

  /// Reads only the prompt, never `items`.
  package static func permissionSummary(_ permission: PermissionPrompt?) -> String {
    nonEmptyLine(permission?.tool?.title) ?? "Approval required"
  }

  /// What the island shows of a request.
  package struct PermissionDetail: Equatable, Sendable {
    package var text: String
    package var isCommand: Bool
    /// False when `text` leaves out something of a shell request, so Allow must not sit beside it.
    /// The view also has to find that `text` fits.
    package var whole: Bool
  }

  /// A shell request shows its command, with line breaks and characters that draw nothing spelled
  /// out; a very long one keeps both ends. Anything else shows what the request is called.
  package static func permissionDetail(
    _ permission: PermissionPrompt?, threadCWD: String?, sessionCWD: String? = nil, limit: Int = 600
  ) -> PermissionDetail {
    let summary = permissionSummary(permission)
    guard let tool = permission?.tool else { return PermissionDetail(text: summary, isCommand: false, whole: false) }
    guard let command = NotificationText.command(of: tool), !command.isEmpty else {
      return PermissionDetail(text: summary, isCommand: false, whole: tool.kind != "execute")
    }
    func shown(_ part: Substring) -> String {
      var out = ""
      for scalar in part.unicodeScalars {
        if scalar == "\n" {
          out += " ⏎ "
        } else if NotificationText.isUndisplayed(scalar) {
          out += "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩"
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
      return out
    }
    guard command.count <= limit else {
      let text = shown(command.prefix(limit * 2 / 3)) + " … " + shown(command.suffix(limit / 3))
      return PermissionDetail(text: text, isCommand: true, whole: false)
    }
    return PermissionDetail(
      text: shown(command[...]), isCommand: true,
      whole: NotificationText.isWholeCommand(tool, threadCWD: threadCWD, sessionCWD: sessionCWD))
  }

  /// Doesn't scan full transcripts.
  package static func liveSummary(items: [ChatItem], permission: PermissionPrompt?, phase: Phase) -> String? {
    switch phase {
    case .needsInput:
      return permissionSummary(permission)
    case .starting:
      return "Starting session…"
    case .working:
      let tail = currentTurnTail(items, limit: 16)
      let runningTool = tail.last(where: {
        $0.kind == .tool && ($0.tool?.status == "in_progress" || $0.tool?.status == "pending")
      })?.tool
      if let line = nonEmptyLine(runningTool?.title) { return line }
      guard let last = tail.last else { return nil }
      switch last.kind {
      case .tool: return nonEmptyLine(last.tool?.title)
      case .thought: return "Thinking…"
      case .assistant: return nonEmptyLine(last.text) ?? "Responding…"
      case .plan: return nonEmptyLine(last.plan?.first(where: { $0.status == "in_progress" })?.content) ?? "Planning…"
      default: return nil
      }
    case .finished:
      return nonEmptyLine(currentTurnTail(items, limit: 16).last(where: { $0.kind == .assistant })?.text)
    case .failed:
      return nonEmptyLine(currentTurnTail(items, limit: 8).last(where: { $0.kind == .error })?.text) ?? "Session error"
    case .ready:
      return nil
    }
  }

  private static func nonEmptyLine(_ text: String?) -> String? {
    guard let text else { return nil }
    let line = singleLine(text)
    return line.isEmpty ? nil : line
  }

  private static func currentTurnTail(_ items: [ChatItem], limit: Int) -> ArraySlice<ChatItem> {
    let tail = items.suffix(limit)
    return tail.lastIndex { $0.kind == .user }.map { tail[($0 + 1)...] } ?? tail
  }

  /// Stops after `maxLength` display characters or `maxScan` input characters, so whitespace-heavy
  /// streaming replies stay O(1) on the main thread.
  package static func singleLine(_ text: String, maxLength: Int = 80, maxScan: Int = 512) -> String {
    var i = text.startIndex
    let end = text.endIndex
    var scanned = 0

    func advance() -> Character? {
      guard i < end, scanned < maxScan else { return nil }
      let ch = text[i]
      i = text.index(after: i)
      scanned += 1
      return ch
    }

    while i < end && scanned < maxScan && text[i].isWhitespace { _ = advance() }
    guard i < end && scanned < maxScan else { return "" }

    // Leading markdown heading/quote/bullet markers.
    while i < end && scanned < maxScan {
      let ch = text[i]
      if ch == "#" || ch == ">" || ch == "*" || ch == "-" {
        let next = text.index(after: i)
        if next < end && (text[next] == " " || text[next] == "#" || text[next] == "\t") {
          _ = advance()
          while i < end && scanned < maxScan && (text[i] == " " || text[i] == "\t") {
            _ = advance()
          }
          continue
        }
      }
      break
    }

    var out = ""
    out.reserveCapacity(min(maxLength + 1, 84))
    var count = 0
    var pendingSpace = false
    var truncated = false

    while let ch = advance() {
      if ch.isNewline { break }
      if ch == "`" { continue }
      if ch.isWhitespace {
        if count > 0 { pendingSpace = true }
        continue
      }
      if pendingSpace {
        if count + 1 >= maxLength {
          truncated = true
          break
        }
        out.append(" ")
        count += 1
        pendingSpace = false
      }
      if count >= maxLength {
        truncated = true
        break
      }
      out.append(ch)
      count += 1
    }

    if truncated, !out.isEmpty {
      if out.count >= maxLength { out.removeLast() }
      out.append("…")
    }
    return out
  }
}
