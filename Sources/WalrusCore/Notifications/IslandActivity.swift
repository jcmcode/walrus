import Foundation

/// A projection of existing chat sessions. Looking at the island must never start an agent.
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
  /// Keep newly arrived permission banners dropped down long enough for a quick click,
  /// then tuck back into the menu-bar wings so the banner never obscures app tabs forever.
  package static let permissionPeekDuration: TimeInterval = 12
  package static let recentDuration: TimeInterval = 5 * 60

  package let rows: [Row]
  package let needsInput: Int
  package let running: Int
  package let activePeek: Peek?
  /// Compatibility helper for completion-only callers and tests.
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
    status: (UUID) -> ThreadStatus?
  ) {
    var seen: Set<UUID> = []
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
      guard seen.insert(thread.id).inserted, Self.owner(of: thread, in: threads) != nil else { return nil }
      return Row(thread: thread, phase: phase, date: date)
    }.sorted {
      if $0.priority != $1.priority { return $0.priority < $1.priority }
      if $0.date != $1.date { return $0.date > $1.date }
      return $0.id.uuidString < $1.id.uuidString
    }
    needsInput = rows.filter { $0.phase == .needsInput }.count
    running = rows.filter { $0.phase == .starting || $0.phase == .working }.count

    // While the pointer hovers a banner, keep that exact row pinned until the user
    // moves away or the row resolves—never expire or swap another prompt under the cursor.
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
      // A hovered permission resolved elsewhere; wait until the pointer leaves before
      // surfacing a different prompt's action buttons under the same coordinates.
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

  /// Both chat and terminal panes own their root thread's subagent sheet.
  /// Archiving a root also retires its descendants.
  package static func owner(of thread: ThreadInfo, in threads: [ThreadInfo]) -> UUID? {
    guard !thread.isHidden, !thread.archived, thread.terminalHandoff != true else { return nil }
    var owner = thread
    var ancestors: Set<UUID> = []
    while let parent = owner.parentThreadID {
      guard ancestors.insert(parent).inserted,
        let next = threads.first(where: { $0.id == parent }), !next.archived, !next.isHidden
      else { return nil }
      owner = next
    }
    return owner.id
  }

  /// Pick unambiguous one-time allow / deny actions for compact one-click buttons.
  /// Persistent (`allow_always` / `reject_always`) or multi-variant choices are never
  /// hidden behind a generic "Allow" or "Deny" button; the UI routes those to Review.
  package static func quickActions(for prompt: PermissionPrompt) -> (allow: PermissionOption?, deny: PermissionOption?) {
    let allowOnce = prompt.options.filter { $0.kind == "allow_once" }
    let rejectOnce = prompt.options.filter { $0.kind == "reject_once" }
    return (
      allow: allowOnce.count == 1 ? allowOnce.first : nil,
      deny: rejectOnce.count == 1 ? rejectOnce.first : nil
    )
  }

  /// Split permission options into distinct inline buttons (up to `maxInline`) plus any
  /// overflow options for an explicit "More" menu preserving the agent's full labels.
  package static func partitionOptions(
    _ options: [PermissionOption],
    maxInline: Int = 3
  ) -> (inline: [(option: PermissionOption, label: String)], overflow: [PermissionOption]) {
    guard !options.isEmpty else { return ([], []) }

    // When more than `maxInline` options exist, prioritize the primary allow and primary
    // reject so neither decision is silently hidden off-card.
    let chosen: [PermissionOption]
    let remaining: [PermissionOption]
    if options.count <= maxInline {
      chosen = options
      remaining = []
    } else {
      var picked: [PermissionOption] = []
      var pickedIDs: Set<String> = []
      if let primaryAllow = options.first(where: { $0.kind == "allow_once" })
        ?? options.first(where: { $0.kind.hasPrefix("allow") })
      {
        picked.append(primaryAllow)
        pickedIDs.insert(primaryAllow.id)
      }
      if picked.count < maxInline,
        let primaryReject = options.first(where: { $0.kind == "reject_once" })
          ?? options.first(where: { $0.kind.hasPrefix("reject") })
      {
        picked.append(primaryReject)
        pickedIDs.insert(primaryReject.id)
      }
      for opt in options where picked.count < maxInline && !pickedIDs.contains(opt.id) {
        picked.append(opt)
        pickedIDs.insert(opt.id)
      }
      chosen = picked
      remaining = options.filter { !pickedIDs.contains($0.id) }
    }

    // Only shorten labels if they stay unambiguous across the inline buttons.
    let rawShort = chosen.map { shortLabel(for: $0) }
    let hasCollision = Set(rawShort.map { $0.lowercased() }).count != rawShort.count
    var inline: [(PermissionOption, String)] = []
    var overflow = remaining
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

  /// Concise one-line live context for a permission prompt (reads only the prompt, never `items`).
  package static func permissionSummary(_ permission: PermissionPrompt?) -> String {
    if let title = permission?.tool?.title {
      let cleaned = singleLine(title)
      if !cleaned.isEmpty { return cleaned }
    }
    return "Approval required"
  }

  /// Concise one-line live context for a row without scanning full transcripts.
  package static func liveSummary(items: [ChatItem], permission: PermissionPrompt?, phase: Phase) -> String? {
    switch phase {
    case .needsInput:
      return permissionSummary(permission)
    case .starting:
      return "Starting session…"
    case .working:
      // Bound the backwards scan to the current turn (at most 16 recent items).
      let tail = currentTurnTail(items, limit: 16)
      if let runningTool = tail.last(where: {
        $0.kind == .tool && ($0.tool?.status == "in_progress" || $0.tool?.status == "pending")
      })?.tool {
        let cleaned = singleLine(runningTool.title)
        if !cleaned.isEmpty { return cleaned }
      }
      if let last = tail.last {
        switch last.kind {
        case .tool:
          if let title = last.tool?.title {
            let cleaned = singleLine(title)
            if !cleaned.isEmpty { return cleaned }
          }
        case .thought:
          return "Thinking…"
        case .assistant:
          let cleaned = singleLine(last.text)
          if !cleaned.isEmpty { return cleaned }
          return "Responding…"
        case .plan:
          if let active = last.plan?.first(where: { $0.status == "in_progress" }) {
            let cleaned = singleLine(active.content)
            if !cleaned.isEmpty { return cleaned }
          }
          return "Planning…"
        default:
          break
        }
      }
      return nil
    case .finished:
      let tail = currentTurnTail(items, limit: 16)
      if let reply = tail.last(where: { $0.kind == .assistant })?.text {
        let cleaned = singleLine(reply)
        if !cleaned.isEmpty { return cleaned }
      }
      return nil
    case .failed:
      let tail = currentTurnTail(items, limit: 8)
      if let err = tail.last(where: { $0.kind == .error })?.text {
        let cleaned = singleLine(err)
        if !cleaned.isEmpty { return cleaned }
      }
      return "Session error"
    case .ready:
      return nil
    }
  }

  private static func currentTurnTail(_ items: [ChatItem], limit: Int) -> ArraySlice<ChatItem> {
    guard !items.isEmpty else { return items[...] }
    let floor = max(items.startIndex, items.endIndex - limit)
    var start = items.endIndex
    while start > floor {
      let prev = items.index(before: start)
      if items[prev].kind == .user { break }
      start = prev
    }
    return items[start..<items.endIndex]
  }

  /// Single-pass bounded preview extractor: stops reading as soon as `maxLength` display
  /// characters are collected OR `maxScan` input characters are inspected, so whitespace-heavy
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

    // Skip blank leading lines and leading whitespace within the scan budget.
    while i < end && scanned < maxScan {
      let ch = text[i]
      if ch.isWhitespace || ch.isNewline {
        _ = advance()
      } else {
        break
      }
    }
    guard i < end && scanned < maxScan else { return "" }

    // Skip leading markdown heading/quote/bullet markers in one forward pass (no copies).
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
