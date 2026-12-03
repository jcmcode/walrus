import AppKit
import SwiftUI
import WalrusCore

/// Either a harness-native subagent tool call (Claude Agent/Task, Codex) or a full
/// interactive Walrus cross-agent subagent session.
enum SubagentTarget: Hashable {
  case native(toolID: String, ownerThreadID: UUID?)
  case session(threadID: UUID)
}

/// Which subagent is open ("jumped into"). A stack, so a subagent launched by a
/// subagent (native or cross-agent, arbitrarily nested) can be opened from inside
/// and backed out of with ⌘[.
@MainActor
@Observable
final class SubagentNavigator {
  static let shared = SubagentNavigator()
  /// Outermost-first navigation stack.
  var path: [SubagentTarget] = []
  /// Root thread whose `SubagentStrip` owns the sheet presentation.
  var ownerThreadID: UUID?

  func show(_ target: SubagentTarget, owner: UUID? = nil) {
    if path.isEmpty { ownerThreadID = owner }
    if let i = path.firstIndex(of: target) {
      path = Array(path.prefix(i + 1))
    } else {
      path.append(target)
    }
  }

  func open(_ target: SubagentTarget, owner: UUID) {
    ownerThreadID = owner
    path = [target]
  }

  /// Backwards-compatible helpers for native subagent cards / chips.
  func show(_ id: String, owner: UUID? = nil) {
    show(.native(toolID: id, ownerThreadID: owner), owner: owner)
  }

  func open(_ id: String, owner: UUID? = nil) {
    ownerThreadID = owner
    path = [.native(toolID: id, ownerThreadID: owner)]
  }

  func back() {
    if !path.isEmpty { path.removeLast() }
    if path.isEmpty { ownerThreadID = nil }
  }

  func close() {
    path = []
    ownerThreadID = nil
  }
}

/// Extracts a Walrus cross-agent `subagent_id` from a `walrus` MCP tool call
/// (`spawn_agent` / `send_to_agent`) so its transcript row links straight to the live session.
enum WalrusSubagentLink {
  static func isWalrusSubagentTool(_ tool: ToolInfo) -> Bool {
    let t = tool.title.lowercased()
    guard t.contains("walrus") else { return false }
    return t.contains("spawn_agent") || t.contains("send_to_agent")
  }

  static func extractThreadID(from tool: ToolInfo) -> UUID? {
    guard isWalrusSubagentTool(tool) else { return nil }
    var candidates: [String] = []
    for c in tool.content {
      if case .text(let s) = c { candidates.append(s) }
    }
    if let out = tool.rawOutput { candidates.append(out) }
    if let inp = tool.rawInput { candidates.append(inp) }
    for text in candidates {
      if let id = extractUUID(named: "subagent_id", in: text) { return id }
    }
    return nil
  }

  private static func extractUUID(named key: String, in text: String) -> UUID? {
    let cleaned = text.replacingOccurrences(of: "\\\"", with: "\"")
    guard let range = cleaned.range(of: "\"\(key)\"") else { return nil }
    let tail = cleaned[range.upperBound...]
    guard let colon = tail.firstIndex(of: ":") else { return nil }
    let afterColon = tail[tail.index(after: colon)...]
    guard let q1 = afterColon.firstIndex(of: "\"") else { return nil }
    let afterQ1 = afterColon[afterColon.index(after: q1)...]
    guard let q2 = afterQ1.firstIndex(of: "\"") else { return nil }
    return UUID(uuidString: String(afterQ1[..<q2]))
  }
}

// MARK: - Shared bits

func subagentTint(_ s: SubagentInfo.Status) -> Color {
  switch s {
  case .running: Theme.purple
  case .done: Theme.green
  case .failed: Theme.red
  case .stopped: Theme.textMuted
  }
}

func subagentStatusLabel(_ s: SubagentInfo.Status) -> String {
  switch s {
  case .running: "Running"
  case .done: "Done"
  case .failed: "Failed"
  case .stopped: "Stopped"
  }
}

func threadStatusTint(_ s: ThreadStatus, agent: String) -> Color {
  switch s {
  case .starting, .working: Theme.agentColor(agent)
  case .needsInput: Theme.amber
  case .idle: Theme.green
  case .error: Theme.red
  }
}

func threadStatusLabel(_ s: ThreadStatus) -> String {
  switch s {
  case .starting: "Starting"
  case .working: "Running"
  case .needsInput: "Needs input"
  case .idle: "Ready"
  case .error: "Error"
  }
}

struct SubagentStatusIcon: View {
  let status: SubagentInfo.Status
  var size: CGFloat = 10

  var body: some View {
    switch status {
    case .running:
      ProgressView().controlSize(.mini).scaleEffect(0.7).tint(Theme.purple)
        .frame(width: size + 4, height: size + 4)
    case .done:
      Image(systemName: "checkmark").font(.system(size: size - 0.5, weight: .bold))
        .foregroundStyle(Theme.green).frame(width: size + 4, height: size + 4)
    case .failed:
      Image(systemName: "xmark").font(.system(size: size - 0.5, weight: .bold))
        .foregroundStyle(Theme.red).frame(width: size + 4, height: size + 4)
    case .stopped:
      Image(systemName: "stop.fill").font(.system(size: size - 2.5))
        .foregroundStyle(Theme.textMuted).frame(width: size + 4, height: size + 4)
    }
  }
}

struct CrossSubagentStatusIcon: View {
  let status: ThreadStatus
  let agent: String
  var size: CGFloat = 9

  var body: some View {
    switch status {
    case .starting, .working:
      ProgressView().controlSize(.mini).scaleEffect(0.65).tint(Theme.agentColor(agent))
        .frame(width: size + 4, height: size + 4)
    case .needsInput:
      Circle().fill(Theme.amber).frame(width: 6.5, height: 6.5)
        .frame(width: size + 4, height: size + 4)
    case .idle:
      Image(systemName: "checkmark").font(.system(size: size - 0.5, weight: .bold))
        .foregroundStyle(Theme.green).frame(width: size + 4, height: size + 4)
    case .error:
      Image(systemName: "xmark").font(.system(size: size - 0.5, weight: .bold))
        .foregroundStyle(Theme.red).frame(width: size + 4, height: size + 4)
    }
  }
}

/// "12s", "3m 04s"; ticks every second while running.
struct ElapsedText: View {
  let info: SubagentInfo
  var font: Font = Theme.mono(10.5)
  var color: Color = Theme.textMuted

  var body: some View {
    if info.isRunning {
      TimelineView(.periodic(from: .now, by: 1)) { ctx in
        label(info.elapsed(at: ctx.date))
      }
    } else {
      label(info.reportedDurationMs.map { Double($0) / 1000 } ?? info.elapsed())
    }
  }

  private func label(_ t: TimeInterval) -> some View {
    Text(Self.format(t)).font(font).foregroundStyle(color).monospacedDigit()
  }

  static func format(_ t: TimeInterval) -> String {
    let s = Int(t.rounded(.down))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
    return String(format: "%dh %02dm", s / 3600, (s % 3600) / 60)
  }
}

private func displayName(_ info: SubagentInfo) -> String {
  info.name.isEmpty ? (info.agentType ?? "Subagent") : info.name
}

private func crossDisplayName(_ thread: ThreadInfo) -> String {
  if let role = thread.subagentRole, !role.isEmpty { return role }
  return thread.title
}

/// What the subagent is doing now (running) or what it concluded.
private func activityLine(_ info: SubagentInfo) -> String? {
  if info.isRunning {
    if let last = info.visibleChildren.last(where: { $0.kind == .tool })?.tool { return last.title }
    return info.prompt.map(firstLine)
  }
  if let r = info.result, !r.isEmpty { return firstLine(r) }
  switch info.status {
  case .stopped: return "Stopped before reporting back"
  case .failed: return "Failed"
  default: return info.prompt.map(firstLine)
  }
}

@MainActor
private func crossActivityLine(thread: ThreadInfo, session: ThreadSession?) -> String? {
  guard let session else { return nil }
  if session.isBusy {
    if let lastTool = session.items.last(where: { $0.kind == .tool })?.tool {
      return lastTool.title
    }
    if let prompt = session.items.last(where: { $0.kind == .user })?.text {
      return firstLine(prompt)
    }
    return "Working…"
  }
  if let err = session.lastError, !err.isEmpty { return firstLine(err) }
  let reply = SubagentCoordinator.latestAssistantOutput(in: session.items, maxChars: 240)
  if !reply.isEmpty { return firstLine(reply) }
  return session.items.last(where: { $0.kind == .user }).map { firstLine($0.text) }
}

/// First non-empty line, with light markdown markup removed (for one-line previews).
private func firstLine(_ s: String) -> String {
  var line = s.split(whereSeparator: \.isNewline)
    .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    .map { String($0).trimmingCharacters(in: .whitespaces) } ?? s
  while let f = line.first, "#->*".contains(f) { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
  for mark in ["**", "__", "`"] { line = line.replacingOccurrences(of: mark, with: "") }
  return line
}

// MARK: - Transcript cards

/// The launching Agent/Task tool call, rendered as a subagent card. Click to open
/// its own transcript.
struct SubagentCard: View {
  let tool: ToolInfo
  @State private var hover = false

  var body: some View {
    let info = tool.subagent!
    let tint = subagentTint(info.status)
    Button {
      SubagentNavigator.shared.show(tool.id)
    } label: {
      HStack(spacing: 0) {
        Rectangle().fill(tint.opacity(info.isRunning ? 0.9 : 0.55)).frame(width: 2.5)
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 7) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(Theme.purple)
            Text(displayName(info))
              .font(Theme.ui(12.5, .semibold))
              .foregroundStyle(Theme.text)
              .lineLimit(1).truncationMode(.tail)
            if let type = info.agentType {
              Text(type)
                .font(Theme.mono(9.5, .medium))
                .foregroundStyle(Theme.purple)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Theme.purple.opacity(0.13), in: Capsule())
            }
            if info.isAsync {
              Image(systemName: "moon.zzz")
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textMuted)
                .help("Runs in the background")
            }
            Spacer(minLength: 6)
            SubagentStatusIcon(status: info.status)
            ElapsedText(info: info)
          }
          HStack(spacing: 6) {
            if let line = activityLine(info) {
              Text(line)
                .font(Theme.ui(11.5))
                .foregroundStyle(info.isRunning ? Theme.textDim : Theme.textMuted)
                .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 6)
            let n = info.toolCount
            Text(n == 1 ? "1 tool" : "\(n) tools")
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textFaint)
            HStack(spacing: 2) {
              Text("Open").font(Theme.ui(10.5, .medium))
              Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(hover ? Theme.text : Theme.textMuted)
          }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
      }
      .background(hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius + 1))
      .clipShape(RoundedRectangle(cornerRadius: Theme.radius + 1))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius + 1)
          .stroke(hover ? Theme.borderStrong : Theme.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Open this subagent's transcript")
  }
}

/// Transcript card for a Walrus cross-agent `spawn_agent` / `send_to_agent` tool call.
/// Clicking jumps straight into the child agent's full interactive session view.
struct CrossSubagentCard: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let tool: ToolInfo
  @State private var hover = false

  var body: some View {
    let liveSession = model.existingSession(thread.id)
    let status = liveSession?.status ?? .idle
    let running = liveSession?.isBusy == true
    let tint = threadStatusTint(status, agent: thread.agent)
    let agentName = model.config.agent(thread.agent)?.name ?? thread.agent
    let toolCount = liveSession?.items.filter { $0.kind == .tool }.count ?? 0
    let nested = model.childThreads(of: thread.id).count + (liveSession?.subagents.count ?? 0)

    Button {
      if let owner = thread.parentThreadID {
        SubagentNavigator.shared.show(.session(threadID: thread.id), owner: owner)
      } else {
        SubagentNavigator.shared.show(.session(threadID: thread.id))
      }
    } label: {
      HStack(spacing: 0) {
        Rectangle().fill(tint.opacity(running ? 0.95 : 0.55)).frame(width: 2.5)
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 7) {
            AgentLogo(agent: thread.agent, size: 12)
            Text(crossDisplayName(thread))
              .font(Theme.ui(12.5, .semibold))
              .foregroundStyle(Theme.text)
              .lineLimit(1).truncationMode(.tail)
            Text(agentName)
              .font(Theme.mono(9.5, .medium))
              .foregroundStyle(Theme.agentColor(thread.agent))
              .padding(.horizontal, 5).padding(.vertical, 1)
              .background(Theme.agentColor(thread.agent).opacity(0.14), in: Capsule())
            if nested > 0 {
              Text("+\(nested)")
                .font(Theme.mono(9.5, .medium))
                .foregroundStyle(Theme.purple)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Theme.purple.opacity(0.14), in: Capsule())
            }
            if thread.isWorktree, let b = thread.branch {
              Text(b)
                .font(Theme.mono(9.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
            }
            Spacer(minLength: 6)
            CrossSubagentStatusIcon(status: status, agent: thread.agent, size: 10)
            Text(threadStatusLabel(status))
              .font(Theme.mono(10))
              .foregroundStyle(running ? tint : Theme.textMuted)
          }
          HStack(spacing: 6) {
            if let line = crossActivityLine(thread: thread, session: liveSession) {
              Text(line)
                .font(Theme.ui(11.5))
                .foregroundStyle(running ? Theme.textDim : Theme.textMuted)
                .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 6)
            if toolCount > 0 {
              Text(toolCount == 1 ? "1 tool" : "\(toolCount) tools")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.textFaint)
            }
            HStack(spacing: 2) {
              Text("Inspect").font(Theme.ui(10.5, .medium))
              Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(hover ? Theme.text : Theme.textMuted)
          }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
      }
      .background(hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius + 1))
      .clipShape(RoundedRectangle(cornerRadius: Theme.radius + 1))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius + 1)
          .stroke(hover ? Theme.borderStrong : Theme.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Open this \(agentName) subagent session")
  }
}

// MARK: - Strip hovering above the composer

/// Unified subagents bar hovering above the chatbar: shows both harness-native subagents
/// and Walrus cross-agent subagent sessions (Claude, Codex, Antigravity, etc.).
/// Click any chip to open its detailed interactive view.
struct SubagentStrip: View {
  let session: ThreadSession
  /// True on top-level panes (presents the sheet). False inside the sheet itself (pushes onto the stack).
  var presentsSheet: Bool = true
  @Environment(AppModel.self) private var model
  private var nav: SubagentNavigator { SubagentNavigator.shared }

  var body: some View {
    let nativeSubs = session.recentSubagents
    let crossSubs = model.childThreads(of: session.thread.id)
    let _ = nav.path  // observe so the sheet reacts when a card/chip is clicked
    let _ = nav.ownerThreadID
    VStack(spacing: 0) {
      Color.clear.frame(height: 0)
      if !nativeSubs.isEmpty || !crossSubs.isEmpty {
        strip(nativeSubs: nativeSubs, crossSubs: crossSubs)
      }
    }
    .sheet(isPresented: presented) {
      SubagentDetailView(
        session: session,
        onOpenFile: { model.openFile($0, in: session.thread.cwd) }
      )
      .environment(model)
      .font(.system(size: model.config.chatFontSize))
      .environment(\.chatFontSize, model.config.chatFontSize)
      .frame(minWidth: 680, idealWidth: 840, minHeight: 520, idealHeight: 720)
    }
  }

  /// Shown when this strip's session owns the open subagent sheet.
  private var presented: Binding<Bool> {
    Binding(
      get: {
        guard presentsSheet, let first = nav.path.first else { return false }
        if let owner = nav.ownerThreadID {
          return owner == session.thread.id
        }
        switch first {
        case .native(let toolID, _):
          return session.subagentTool(toolID) != nil
        case .session(let childID):
          return model.childThreads(of: session.thread.id).contains { $0.id == childID }
        }
      },
      set: { if !$0 { nav.close() } })
  }

  private func strip(nativeSubs: [SubagentEntry], crossSubs: [ThreadInfo]) -> some View {
    let nativeRunning = nativeSubs.filter(\.info.isRunning).count
    let crossRunning = crossSubs.filter { model.existingSession($0.id)?.isBusy == true }.count
    let running = nativeRunning + crossRunning
    let total = nativeSubs.count + crossSubs.count

    return HStack(spacing: 8) {
      HStack(spacing: 5) {
        Image(systemName: "point.3.connected.trianglepath.dotted")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(running > 0 ? Theme.accent : Theme.purple)
        Text(running > 0 ? "\(running) RUNNING" : "SUBAGENTS (\(total))")
          .font(Theme.mono(9.5, .semibold))
          .foregroundStyle(Theme.textMuted)
          .fixedSize()
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(crossSubs) { child in
            CrossSubagentChip(thread: child, inSheet: !presentsSheet, ownerThreadID: session.thread.id)
          }
          ForEach(nativeSubs) { s in
            SubagentChip(entry: s, inSheet: !presentsSheet, ownerThreadID: session.thread.id)
          }
        }
        .padding(.vertical, 1).padding(.horizontal, 1)
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 6)
    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.radiusLarge + 2))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radiusLarge + 2)
        .stroke(running > 0 ? Theme.accent.opacity(0.32) : Theme.border, lineWidth: 1)
    )
    .padding(.horizontal, 26).padding(.top, 4)
    .frame(maxWidth: 832)
    .frame(maxWidth: .infinity)
  }
}

struct CrossSubagentChip: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var inSheet: Bool = false
  var ownerThreadID: UUID
  @State private var hover = false

  var body: some View {
    let liveSession = model.existingSession(thread.id)
    let status = liveSession?.status ?? .idle
    let running = liveSession?.isBusy == true
    let accent = Theme.agentColor(thread.agent)
    let nested = model.childThreads(of: thread.id).count + (liveSession?.subagents.count ?? 0)
    let agentName = model.config.agent(thread.agent)?.name ?? thread.agent

    HStack(spacing: 0) {
      Button(action: openThread) {
        HStack(spacing: 5) {
          AgentLogo(agent: thread.agent, size: 11)
          CrossSubagentStatusIcon(status: status, agent: thread.agent, size: 9)
          Text(crossDisplayName(thread))
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(running ? Theme.text : Theme.textDim)
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: 180, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
          if nested > 0 {
            Text("+\(nested)")
              .font(Theme.mono(9.5, .semibold))
              .foregroundStyle(Theme.purple)
              .padding(.horizontal, 4).padding(.vertical, 0.5)
              .background(Theme.purple.opacity(0.14), in: Capsule())
          }
        }
        .padding(.leading, 7).padding(.trailing, 8).padding(.vertical, 3.5)
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .help("\(agentName) subagent — click to open full interactive view")
      if let page = model.browsers.page(thread: thread.id) {
        ShowBrowserButton(page: page, compact: true)
          .padding(.trailing, 3)
      }
    }
    .background(hover ? Theme.raised : Theme.panel, in: Capsule())
    .overlay(
      Capsule().strokeBorder(
        running ? accent.opacity(0.55) : (hover ? Theme.borderStrong : Theme.border),
        lineWidth: 1)
      .allowsHitTesting(false)
    )
    .onHover { hover = $0 }
    .contextMenu {
      Button("Open Full View", action: openThread)
      Button("Open in Split Pane") {
        model.placeThread(thread.id, beside: ownerThreadID, edge: .trailing)
      }
      if running, let liveSession {
        Button("Stop Subagent") { liveSession.cancel() }
      }
      Divider()
      Button("Copy Subagent ID") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(thread.id.uuidString.lowercased(), forType: .string)
      }
      if thread.isWorktree {
        Button("Reveal Worktree in Finder") {
          NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.effectiveWorktreePath)
        }
      }
      Divider()
      Button("Delete Subagent", role: .destructive) {
        if SubagentNavigator.shared.path.contains(.session(threadID: thread.id)) {
          SubagentNavigator.shared.close()
        }
        model.deleteThread(thread)
      }
    }
  }

  private func openThread() {
    let target = SubagentTarget.session(threadID: thread.id)
    if inSheet {
      SubagentNavigator.shared.show(target)
    } else {
      SubagentNavigator.shared.open(target, owner: ownerThreadID)
    }
  }
}

struct SubagentChip: View {
  let entry: SubagentEntry
  var inSheet: Bool = false
  var ownerThreadID: UUID? = nil
  @State private var hover = false

  var body: some View {
    let info = entry.info
    Button {
      let target = SubagentTarget.native(toolID: entry.id, ownerThreadID: ownerThreadID)
      if inSheet {
        SubagentNavigator.shared.show(target)
      } else if let ownerThreadID {
        SubagentNavigator.shared.open(target, owner: ownerThreadID)
      } else {
        SubagentNavigator.shared.open(entry.id)
      }
    } label: {
      HStack(spacing: 5) {
        SubagentStatusIcon(status: info.status, size: 9)
        Text(displayName(info))
          .font(Theme.ui(11.5, .medium))
          .foregroundStyle(info.isRunning ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: 180, alignment: .leading)
          .fixedSize(horizontal: true, vertical: false)
        ElapsedText(info: info, font: Theme.mono(10), color: Theme.textFaint)
      }
      .padding(.leading, 6).padding(.trailing, 8).padding(.vertical, 3.5)
      .background(hover ? Theme.raised : Theme.panel, in: Capsule())
      .overlay(
        Capsule().stroke(
          info.isRunning ? Theme.purple.opacity(0.45) : (hover ? Theme.borderStrong : Theme.border),
          lineWidth: 1)
      )
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(
      [info.agentType, info.prompt.map(firstLine)].compactMap { $0 }.joined(separator: " — "))
  }
}

// MARK: - Detail ("jump into" a subagent)

/// Detailed view for either a harness-native subagent transcript OR a full interactive
/// Walrus cross-agent subagent session (with its own composer and nested subagents).
struct SubagentDetailView: View {
  let session: ThreadSession
  var onOpenFile: ((String) -> Void)? = nil
  /// Snapshot/testing: show this native tool id instead of the navigator's.
  var fixedID: String? = nil
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var promptExpanded = false
  private var nav: SubagentNavigator { SubagentNavigator.shared }

  private var currentTarget: SubagentTarget? {
    if let fixedID { return .native(toolID: fixedID, ownerThreadID: session.thread.id) }
    return nav.path.last
  }

  var body: some View {
    VStack(spacing: 0) {
      switch currentTarget {
      case .session(let childID):
        if let childThread = model.threadInfo(for: childID) {
          CrossSubagentDetailView(
            childThread: childThread,
            rootSession: session,
            backLabel: previousTrailLabel,
            canGoBack: fixedID == nil && nav.path.count > 1,
            onBack: { nav.back() },
            onClose: { close() }
          )
          .id(childThread.id)
        } else {
          missingView("This subagent session is no longer available.")
        }
      case .native(let toolID, let ownerID):
        let ownerSession = ownerID.flatMap { model.existingSession($0) } ?? session
        if let tool = ownerSession.subagentTool(toolID), let info = tool.subagent {
          header(tool, info)
          Hairline()
          content(info, ownerSession: ownerSession)
        } else {
          missingView("This subagent is no longer in the transcript.")
        }
      case nil:
        missingView("No subagent selected.")
      }
    }
    .background(Theme.bg)
    .onExitCommand { close() }
  }

  private func missingView(_ text: String) -> some View {
    Text(text)
      .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var previousTrailLabel: String {
    guard nav.path.count > 1 else { return "Back" }
    let prev = nav.path[nav.path.count - 2]
    switch prev {
    case .session(let id):
      return model.threadInfo(for: id).map(crossDisplayName) ?? "Back"
    case .native(let toolID, let ownerID):
      let s = ownerID.flatMap { model.existingSession($0) } ?? session
      return s.subagentTool(toolID)?.subagent.map(displayName) ?? "Back"
    }
  }

  private func close() {
    nav.close()
    dismiss()
  }

  private func header(_ tool: ToolInfo, _ info: SubagentInfo) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if fixedID == nil && nav.path.count > 1 {
          Button { nav.back() } label: {
            HStack(spacing: 3) {
              Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
              Text(previousTrailLabel).font(Theme.ui(11.5)).lineLimit(1)
            }
            .foregroundStyle(Theme.textDim)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
          }
          .buttonStyle(.plain)
          .keyboardShortcut("[", modifiers: .command)
        }
        Image(systemName: "point.3.connected.trianglepath.dotted")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(Theme.purple)
        Text(displayName(info))
          .font(Theme.ui(14, .semibold))
          .foregroundStyle(Theme.text)
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 8)
        HStack(spacing: 5) {
          SubagentStatusIcon(status: info.status)
          Text(subagentStatusLabel(info.status))
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(subagentTint(info.status))
          ElapsedText(info: info, font: Theme.mono(11))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(subagentTint(info.status).opacity(0.1), in: Capsule())
        Button { close() } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Close (⎋)")
      }
      HStack(spacing: 6) {
        let meta: [String] = [
          info.agentType,
          info.model,
          info.toolCount == 1 ? "1 tool call" : "\(info.toolCount) tool calls",
          info.isAsync ? "background" : nil,
          info.startedAt.formatted(date: .omitted, time: .shortened),
        ].compactMap { $0 }
        Text(meta.joined(separator: "  ·  "))
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
      }
    }
    .padding(.horizontal, 18).padding(.vertical, 12)
    .background(Theme.sidebar)
  }

  private func content(_ info: SubagentInfo, ownerSession: ThreadSession) -> some View {
    let kids = info.visibleChildren
    return ScrollViewReader { proxy in
      ScrollView {
        // Eager on purpose, like the sidebar (603b094). A live sample of a hung 0.1.77 showed
        // this stack as a LazyVStack spinning the main thread at 100% for half an hour with
        // nothing streaming: its own AllItemsPhaseMutation transactions re-dirtied layout
        // every pass and never settled. A subagent holds tens of mostly collapsed rows.
        VStack(alignment: .leading, spacing: 0) {
          if let prompt = info.prompt, !prompt.isEmpty {
            section("PROMPT")
            promptBox(prompt).padding(.bottom, 18)
          }
          section("ACTIVITY")
          if kids.isEmpty && !info.isRunning {
            Text(
              info.agentID != nil && info.prompt == nil
                ? "This agent doesn't stream its subagents' activity."
                : "No tool calls."
            )
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .padding(.bottom, 8)
          }
          ForEach(Array(kids.enumerated()), id: \.element.id) { i, item in
            ChatItemView(
              item: item, agentID: ownerSession.spec.id, cwd: ownerSession.thread.cwd,
              live: info.isRunning && i == kids.count - 1, onOpenFile: onOpenFile
            )
            .padding(.top, i == 0 ? 0 : (item.kind == .tool && kids[i - 1].kind == .tool ? 3 : 12))
          }
          if info.isRunning {
            WorkingIndicator(agentColor: Theme.purple).padding(.top, 12)
          }
          if let result = info.result, !result.isEmpty {
            section("RESULT").padding(.top, 20)
            resultBox(result, failed: info.status == .failed)
          }
          Color.clear.frame(height: 24).id("bottom")
        }
        .padding(.horizontal, 22).padding(.top, 16)
        .frame(maxWidth: 760, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .onChange(of: kids.count) { proxy.scrollTo("bottom", anchor: .bottom) }
    }
  }

  private func section(_ title: String) -> some View {
    Text(title)
      .font(Theme.mono(9.5, .semibold))
      .foregroundStyle(Theme.textFaint)
      .padding(.bottom, 7)
  }

  private func promptBox(_ prompt: String) -> some View {
    let long = prompt.count > 320 || prompt.filter(\.isNewline).count > 5
    return VStack(alignment: .leading, spacing: 6) {
      Text(prompt)
        .font(Theme.ui(12.5))
        .foregroundStyle(Theme.textDim)
        .lineSpacing(2.5)
        .textSelection(.enabled)
        .lineLimit(promptExpanded || !long ? nil : 5)
        .frame(maxWidth: .infinity, alignment: .leading)
      if long {
        Button(promptExpanded ? "Show less" : "Show more") { promptExpanded.toggle() }
          .buttonStyle(.plain)
          .font(Theme.ui(11, .medium))
          .foregroundStyle(Theme.accent)
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
  }

  private func resultBox(_ text: String, failed: Bool) -> some View {
    let tint = failed ? Theme.red : Theme.green
    return HStack(spacing: 0) {
      Rectangle().fill(tint.opacity(0.6)).frame(width: 2.5)
      MarkdownView(text: text)
        .textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .background(tint.opacity(0.05), in: RoundedRectangle(cornerRadius: Theme.radius + 1))
    .clipShape(RoundedRectangle(cornerRadius: Theme.radius + 1))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius + 1).stroke(tint.opacity(0.25), lineWidth: 1))
  }
}

// MARK: - Full interactive detail view for a Walrus cross-agent subagent

/// Renders a spawned cross-agent subagent as a complete interactive session:
/// full live transcript, nested SubagentStrip above its composer, and its own ComposerView
/// so you can talk to it directly or dock it into a split pane.
private struct CrossSubagentDetailView: View {
  @Environment(AppModel.self) private var model
  let childThread: ThreadInfo
  let rootSession: ThreadSession
  let backLabel: String
  let canGoBack: Bool
  let onBack: () -> Void
  let onClose: () -> Void
  @State private var childSession: ThreadSession?
  @State private var copiedID = false
  @State private var composerDropTargeted = false

  var body: some View {
    let session = (childSession?.thread.id == childThread.id ? childSession : nil)
      ?? model.existingSession(childThread.id)
    VStack(spacing: 0) {
      header(session: session)
      Hairline()
      if let session {
        let canCompose = !session.thread.archived && !session.handedOff
        VStack(spacing: 0) {
          TranscriptView(session: session)
          SubagentStrip(session: session, presentsSheet: false)
          ComposerView(session: session, dropTargeted: $composerDropTargeted)
            .disabled(!canCompose)
        }
        .attachmentDropZone(thread: session.thread.id, enabled: canCompose, composerTargeted: composerDropTargeted)
        // Fresh composer state (draft text, focus, drag) per subagent shown in this sheet.
        .id(session.thread.id)
      } else {
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .task(id: childThread.id) {
      composerDropTargeted = false
      let s = await model.loadSession(for: childThread)
      childSession = s
    }
  }

  private func header(session: ThreadSession?) -> some View {
    let status = session?.status ?? .idle
    let running = session?.isBusy == true
    let tint = threadStatusTint(status, agent: childThread.agent)
    let agentName = model.config.agent(childThread.agent)?.name ?? childThread.agent
    let toolCount = session?.items.filter { $0.kind == .tool }.count ?? 0
    let turns = session?.items.filter { $0.kind == .user }.count ?? 0
    let nested = model.childThreads(of: childThread.id).count + (session?.subagents.count ?? 0)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if canGoBack {
          Button(action: onBack) {
            HStack(spacing: 3) {
              Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
              Text(backLabel).font(Theme.ui(11.5)).lineLimit(1)
            }
            .foregroundStyle(Theme.textDim)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
          }
          .buttonStyle(.plain)
          .keyboardShortcut("[", modifiers: .command)
        }
        AgentLogo(agent: childThread.agent, size: 14)
        Text(crossDisplayName(childThread))
          .font(Theme.ui(14, .semibold))
          .foregroundStyle(Theme.text)
          .lineLimit(1).truncationMode(.tail)
        Text(agentName)
          .font(Theme.mono(10, .medium))
          .foregroundStyle(Theme.agentColor(childThread.agent))
          .padding(.horizontal, 6).padding(.vertical, 1.5)
          .background(Theme.agentColor(childThread.agent).opacity(0.14), in: Capsule())
        Spacer(minLength: 8)
        HStack(spacing: 5) {
          CrossSubagentStatusIcon(status: status, agent: childThread.agent, size: 10)
          Text(threadStatusLabel(status))
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(tint)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(tint.opacity(0.1), in: Capsule())

        if running, let session {
          Button { session.cancel() } label: {
            Image(systemName: "stop.fill")
              .font(.system(size: 9.5))
              .foregroundStyle(Theme.red)
              .frame(width: 22, height: 22)
              .background(Theme.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
          }
          .buttonStyle(.plain)
          .help("Stop this subagent")
        }

        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(childThread.id.uuidString.lowercased(), forType: .string)
          copiedID = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedID = false }
        } label: {
          Image(systemName: copiedID ? "checkmark" : "doc.on.doc")
            .font(.system(size: 10))
            .foregroundStyle(copiedID ? Theme.green : Theme.textDim)
            .frame(width: 22, height: 22)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help("Copy subagent ID (\(childThread.id.uuidString.lowercased().prefix(8)))")

        if childThread.isWorktree {
          Button {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: childThread.cwd)
          } label: {
            Image(systemName: "arrow.triangle.branch")
              .font(.system(size: 10.5))
              .foregroundStyle(Theme.textDim)
              .frame(width: 22, height: 22)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
          }
          .buttonStyle(.plain)
          .help("Reveal worktree in Finder: \(childThread.cwd)")
        }

        Button {
          model.placeThread(childThread.id, beside: rootSession.thread.id, edge: .trailing)
          onClose()
        } label: {
          Image(systemName: "square.split.2x1")
            .font(.system(size: 11))
            .foregroundStyle(Theme.textDim)
            .frame(width: 22, height: 22)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help("Open side-by-side in a split pane")

        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Close (⎋)")
      }

      HStack(spacing: 6) {
        let meta: [String] = [
          session?.currentModel ?? childThread.model,
          session?.currentMode ?? childThread.mode,
          childThread.branch.map { childThread.isWorktree ? "worktree: \($0)" : $0 },
          turns > 0 ? (turns == 1 ? "1 turn" : "\(turns) turns") : nil,
          toolCount > 0 ? (toolCount == 1 ? "1 tool call" : "\(toolCount) tool calls") : nil,
          nested > 0 ? "\(nested) nested" : nil,
          childThread.created.formatted(date: .omitted, time: .shortened),
        ].compactMap { $0 }
        Text(meta.joined(separator: "  ·  "))
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
      }
    }
    .padding(.horizontal, 18).padding(.vertical, 12)
    .background(Theme.sidebar)
  }
}
