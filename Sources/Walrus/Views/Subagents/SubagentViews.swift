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

  func open(_ target: SubagentTarget, owner: UUID?) {
    ownerThreadID = owner
    path = [target]
  }

  /// A strip chip: inside the sheet it pushes onto the stack, otherwise it opens the sheet.
  func select(_ target: SubagentTarget, inSheet: Bool, owner: UUID?) {
    if inSheet { show(target) } else { open(target, owner: owner) }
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
    let texts = tool.content.compactMap { if case .text(let s) = $0 { s } else { nil } }
    return (texts + [tool.rawOutput, tool.rawInput].compactMap { $0 }).lazy
      .compactMap { extractUUID(named: "subagent_id", in: $0) }.first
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
    Group {
      switch status {
      case .running:
        ProgressView().controlSize(.mini).scaleEffect(0.7).tint(Theme.purple)
      case .done:
        Image(systemName: "checkmark").font(.system(size: size - 0.5, weight: .bold)).foregroundStyle(Theme.green)
      case .failed:
        Image(systemName: "xmark").font(.system(size: size - 0.5, weight: .bold)).foregroundStyle(Theme.red)
      case .stopped:
        Image(systemName: "stop.fill").font(.system(size: size - 2.5)).foregroundStyle(Theme.textMuted)
      }
    }
    .frame(width: size + 4, height: size + 4)
  }
}

struct CrossSubagentStatusIcon: View {
  let status: ThreadStatus
  let agent: String
  var size: CGFloat = 9

  var body: some View {
    Group {
      switch status {
      case .starting, .working:
        ProgressView().controlSize(.mini).scaleEffect(0.65).tint(Theme.agentColor(agent))
      case .needsInput:
        Circle().fill(Theme.amber).frame(width: 6.5, height: 6.5)
      case .idle:
        Image(systemName: "checkmark").font(.system(size: size - 0.5, weight: .bold)).foregroundStyle(Theme.green)
      case .error:
        Image(systemName: "xmark").font(.system(size: size - 0.5, weight: .bold)).foregroundStyle(Theme.red)
      }
    }
    .frame(width: size + 4, height: size + 4)
  }
}

/// "12s", "3m 04s"; ticks every second while running.
///
/// A running subagent's time is an AppKit text layer set on a timer (`LiveElapsedLabel`), not
/// a `TimelineView`: that re-lays out the enclosing transcript card, strip or header every
/// tick for as long as the subagent runs.
struct ElapsedText: View {
  let info: SubagentInfo
  /// Bumped when the label gets wider, so SwiftUI asks for its size again (see `LiveElapsedLabel`).
  @State private var widthRevision = 0
  var size: CGFloat = 10.5
  var color: Color = Theme.textMuted

  var body: some View {
    if info.isRunning {
      LiveElapsedLabel(
        startedAt: info.startedAt, size: size, color: color,
        fontName: ThemeState.shared.resolvedMonoFontName, revision: widthRevision,
        onResize: { widthRevision &+= 1 }
      )
      .accessibilityLabel(Self.format(info.elapsed()))
    } else {
      Text(Self.format(info.reportedDurationMs.map { Double($0) / 1000 } ?? info.elapsed()))
        .font(Theme.mono(size)).foregroundStyle(color).monospacedDigit()
    }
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
private func crossActivityLine(_ session: ThreadSession?) -> String? {
  guard let session else { return nil }
  // `summary`, not `items`: a streaming child would otherwise re-render this card in its
  // parent's transcript on every flush and rescan the child's whole transcript each time.
  let summary = session.summary
  if session.isBusy {
    if let title = summary.lastToolTitle { return title }
    if let prompt = summary.lastUserPrompt { return firstLine(prompt) }
    return "Working…"
  }
  if let err = session.lastError, !err.isEmpty { return firstLine(err) }
  if let reply = summary.replyLine { return firstLine(reply) }
  return summary.lastUserPrompt.map(firstLine)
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

@MainActor
private func copySubagentID(_ id: UUID) { NSPasteboard.copyText(id.uuidString.lowercased()) }

/// The one-line summary under a detail header: whatever is known, in order.
@MainActor
private func subagentMetaLine(_ parts: [String?]) -> some View {
  Text(parts.compactMap { $0 }.joined(separator: "  ·  "))
    .font(Theme.mono(10.5))
    .foregroundStyle(Theme.textMuted)
    .lineLimit(1)
}

/// Small capsule tag: agent name and nested count on a cross-agent card, readiness in setup.
@MainActor
func subagentTag(_ text: String, color: Color) -> some View {
  Text(text)
    .font(Theme.mono(9.5, .medium))
    .foregroundStyle(color)
    .padding(.horizontal, 5).padding(.vertical, 1)
    .background(color.opacity(0.14), in: Capsule())
}

/// "Open ›" / "Inspect ›" at the trailing end of a transcript card.
@MainActor
private func cardOpenHint(_ title: String, hover: Bool) -> some View {
  HStack(spacing: 2) {
    Text(title).font(Theme.ui(10.5, .medium))
    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
  }
  .foregroundStyle(hover ? Theme.text : Theme.textMuted)
}

/// Trail button back to the previous subagent (⌘[).
@MainActor
private func subagentBackButton(_ label: String, action: @escaping () -> Void) -> some View {
  Button(action: action) {
    HStack(spacing: 3) {
      Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
      Text(label).font(Theme.ui(11.5)).lineLimit(1)
    }
    .foregroundStyle(Theme.textDim)
    .padding(.horizontal, 7).padding(.vertical, 3)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
  }
  .buttonStyle(.plain)
  .keyboardShortcut("[", modifiers: .command)
}

@MainActor
private func subagentCloseButton(action: @escaping () -> Void) -> some View {
  Button(action: action) {
    Image(systemName: "xmark")
      .font(.system(size: 10.5, weight: .semibold))
      .foregroundStyle(Theme.textMuted)
      .frame(width: 22, height: 22)
      .contentShape(Rectangle())
  }
  .buttonStyle(.plain)
  .help("Close (⎋)")
}

extension View {
  /// Panel fill, rounded clip and hover border shared by both transcript cards.
  fileprivate func subagentCardChrome(hover: Bool) -> some View {
    background(hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius + 1))
      .clipShape(RoundedRectangle(cornerRadius: Theme.radius + 1))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius + 1)
          .stroke(hover ? Theme.borderStrong : Theme.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
  }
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
      SubagentNavigator.shared.show(.native(toolID: tool.id, ownerThreadID: nil))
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
            cardOpenHint("Open", hover: hover)
          }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
      }
      .subagentCardChrome(hover: hover)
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
    let toolCount = liveSession?.summary.toolCount ?? 0
    let nested = model.childThreads(of: thread.id).count + (liveSession?.subagents.count ?? 0)

    Button {
      SubagentNavigator.shared.show(.session(threadID: thread.id), owner: thread.parentThreadID)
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
            subagentTag(agentName, color: Theme.agentColor(thread.agent))
            if nested > 0 { subagentTag("+\(nested)", color: Theme.purple) }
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
            if let line = crossActivityLine(liveSession) {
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
            cardOpenHint("Inspect", hover: hover)
          }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
      }
      .subagentCardChrome(hover: hover)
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
  /// The unified chat's top-right widget: a small summary that drops down the list, instead
  /// of a strip above the composer. Opens the same detail sheet.
  var compact = false
  @Environment(AppModel.self) private var model
  @State private var listShown = false
  /// Holds the detail sheet for one run loop tick while the popover finishes closing.
  @State private var deferringSheet = false
  private var nav: SubagentNavigator { SubagentNavigator.shared }

  var body: some View {
    let nativeSubs = session.recentSubagents
    let crossSubs = model.childThreads(of: session.thread.id)
    let hasSubagents = !nativeSubs.isEmpty || !crossSubs.isEmpty
    let _ = nav.path  // observe so the sheet reacts when a card/chip is clicked
    let _ = nav.ownerThreadID
    Group {
      if compact {
        // Sits beside the mode switch at the top right; no outer fixedSize so the label
        // can degrade with ViewThatFits in narrow panes.
        HStack(spacing: 0) {
          Color.clear.frame(width: 0, height: 0)
          if hasSubagents { widget(nativeSubs: nativeSubs, crossSubs: crossSubs) }
        }
      } else {
        VStack(spacing: 0) {
          Color.clear.frame(height: 0)
          if hasSubagents { strip(nativeSubs: nativeSubs, crossSubs: crossSubs) }
        }
      }
    }
    .onChange(of: hasSubagents) { _, has in if !has { listShown = false } }
    // A chip in the dropdown opened a subagent: close the popover first, then open the sheet
    // on the next run loop tick so AppKit never presents a sheet over an open popover.
    .onChange(of: nav.path) { _, path in
      guard !path.isEmpty, listShown else { return }
      deferringSheet = true
      listShown = false
      DispatchQueue.main.async { deferringSheet = false }
    }
    .sheet(isPresented: presented) {
      SubagentDetailView(
        session: session,
        onOpenFile: { path, thread in
          if let target = FileReference.resolve(path, cwd: thread.cwd),
            FileReference.isMarkdown(target.absolutePath) || CSVTable.isCSV(target.absolutePath)
              || PromptBuilder.isImage(path: target.absolutePath)
          {
            model.openFile(path, in: thread.id)
          } else {
            model.openFile(path, in: thread.cwd)
          }
        }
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
        guard presentsSheet, !listShown, !deferringSheet, let first = nav.path.first else { return false }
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

  private func widget(nativeSubs: [SubagentEntry], crossSubs: [ThreadInfo]) -> some View {
    let nativeRunning = nativeSubs.filter(\.info.isRunning).count
    let crossRunning = crossSubs.filter { model.existingSession($0.id)?.isBusy == true }.count
    let running = nativeRunning + crossRunning
    let total = nativeSubs.count + crossSubs.count
    // Up to three distinct agents, newest first; native subagents run on the chat's own agent.
    var agents: [String] = []
    for id in crossSubs.reversed().map(\.agent) + (nativeSubs.isEmpty ? [] : [session.thread.agent])
    where !agents.contains(id) && agents.count < 3 { agents.append(id) }

    return Button { listShown.toggle() } label: {
      ViewThatFits(in: .horizontal) {
        widgetLabel(agents: agents, total: total, running: running, showWord: true, showRunningText: true, showLogos: true)
        if running > 0 {
          widgetLabel(agents: agents, total: total, running: running, showWord: true, showRunningText: false, showLogos: true)
        }
        widgetLabel(agents: agents, total: total, running: running, showWord: false, showRunningText: false, showLogos: true)
        widgetLabel(agents: agents, total: total, running: running, showWord: false, showRunningText: false, showLogos: false)
      }
      .padding(.leading, 5).padding(.trailing, 9).padding(.vertical, 4)
      .frame(height: 26)
      .background {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        shape.fill(Theme.panel)
          .overlay(shape.strokeBorder(running > 0 ? Theme.accent.opacity(0.35) : Theme.border, lineWidth: 1))
      }
    }
    .buttonStyle(.plain)
    .help("Subagents of this chat")
    .accessibilityLabel((total == 1 ? "1 subagent" : "\(total) subagents") + (running > 0 ? ", \(running) running" : ""))
    .popover(isPresented: $listShown, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 6) {
        Text("SUBAGENTS")
          .font(Theme.mono(9.5, .semibold))
          .foregroundStyle(Theme.textMuted)
          .padding(.bottom, 2)
        // Fixed-size chips, eager: a chat rarely has more than a handful.
        ScrollView(.vertical) {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(crossSubs) { child in
              CrossSubagentChip(thread: child, inSheet: false, ownerThreadID: session.thread.id)
            }
            ForEach(nativeSubs) { s in
              SubagentChip(entry: s, inSheet: false, ownerThreadID: session.thread.id)
            }
          }
          .padding(1)
        }
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(minWidth: 240, maxWidth: 360, alignment: .leading)
    }
  }

  private func widgetLabel(
    agents: [String], total: Int, running: Int, showWord: Bool, showRunningText: Bool, showLogos: Bool
  ) -> some View {
    HStack(spacing: 6) {
      if showLogos {
        HStack(spacing: -4) {
          ForEach(agents, id: \.self) { agent in
            AgentLogo(agent: agent, size: 10)
              .frame(width: 16, height: 16)
              .background(Theme.panel, in: Circle())
              .overlay(Circle().stroke(Theme.border, lineWidth: 1))
          }
        }
      } else if running == 0 {
        Image(systemName: "point.3.connected.trianglepath.dotted")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(Theme.purple)
      }
      Text(showWord ? (total == 1 ? "1 subagent" : "\(total) subagents") : "\(total)")
        .font(Theme.ui(11.5, .medium))
        .foregroundStyle(Theme.textDim)
        .lineLimit(1)
      if running > 0 {
        HStack(spacing: 4) {
          Circle().fill(Theme.accent).frame(width: 5, height: 5)
          if showRunningText {
            Text("\(running) running").font(Theme.ui(11)).foregroundStyle(Theme.accent).lineLimit(1)
          }
        }
      }
      Image(systemName: "chevron.down")
        .font(.system(size: 8, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .rotationEffect(.degrees(listShown ? 180 : 0))
    }
    .fixedSize()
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
      Button("Copy Subagent ID") { copySubagentID(thread.id) }
      if thread.isWorktree {
        Button("Reveal Worktree in Finder") {
          NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.effectiveWorktreePath)
        }
      }
      WorktreeMenuItems(thread: thread)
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
    SubagentNavigator.shared.select(.session(threadID: thread.id), inSheet: inSheet, owner: ownerThreadID)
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
      SubagentNavigator.shared.select(
        .native(toolID: entry.id, ownerThreadID: ownerThreadID), inSheet: inSheet, owner: ownerThreadID)
    } label: {
      HStack(spacing: 5) {
        SubagentStatusIcon(status: info.status, size: 9)
        Text(displayName(info))
          .font(Theme.ui(11.5, .medium))
          .foregroundStyle(info.isRunning ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: 180, alignment: .leading)
          .fixedSize(horizontal: true, vertical: false)
        ElapsedText(info: info, size: 10, color: Theme.textFaint)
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

/// Where the top and bottom of the transcript sit in the detail scroll view's space. The top
/// moves only when the user scrolls; the bottom also moves when content grows.
private struct DetailMarkers: Equatable {
  var top: CGFloat?
  var bottom: CGFloat?
}

private struct DetailMarkersKey: PreferenceKey {
  static let defaultValue = DetailMarkers()
  static func reduce(value: inout DetailMarkers, nextValue: () -> DetailMarkers) {
    let n = nextValue()
    if let t = n.top { value.top = t }
    if let b = n.bottom { value.bottom = b }
  }
}

/// Last seen content top. A reference type so updating it on every scroll frame redraws nothing.
private final class ScrollMemory { var top: CGFloat? }

/// Detailed view for either a harness-native subagent transcript OR a full interactive
/// Walrus cross-agent subagent session (with its own composer and nested subagents).
struct SubagentDetailView: View {
  let session: ThreadSession
  var onOpenFile: ((String, ThreadInfo) -> Void)? = nil
  /// Snapshot/testing: show this native tool id instead of the navigator's.
  var fixedID: String? = nil
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var promptExpanded = false
  @State private var pinnedToBottom = true
  @State private var viewportHeight: CGFloat = 0
  /// Plain storage, not state: only read in the preference callback, never drawn.
  @State private var memory = ScrollMemory()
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
        if let info = ownerSession.subagentTool(toolID)?.subagent {
          header(info)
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

  private func header(_ info: SubagentInfo) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if fixedID == nil && nav.path.count > 1 {
          subagentBackButton(previousTrailLabel) { nav.back() }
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
          ElapsedText(info: info, size: 11)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(subagentTint(info.status).opacity(0.1), in: Capsule())
        subagentCloseButton { close() }
      }
      subagentMetaLine([
        info.agentType,
        info.model,
        info.toolCount == 1 ? "1 tool call" : "\(info.toolCount) tool calls",
        info.isAsync ? "background" : nil,
        info.startedAt.formatted(date: .omitted, time: .shortened),
      ])
    }
    .padding(.horizontal, 18).padding(.vertical, 12)
    .background(Theme.sidebar)
  }

  private func content(_ info: SubagentInfo, ownerSession: ThreadSession) -> some View {
    let kids = info.visibleChildren
    let thread = ownerSession.thread
    let links = FileLinkContext(baseDir: thread.cwd, owner: "subagent-\(thread.id)", acceptsLine: true) { path in
      onOpenFile?(path, thread)
    }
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
              live: info.isRunning && i == kids.count - 1, onOpenFile: links.open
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
            .background(GeometryReader { g in
              Color.clear.preference(
                key: DetailMarkersKey.self,
                value: DetailMarkers(bottom: g.frame(in: .named("detailScroll")).minY))
            })
        }
        .background(GeometryReader { g in
          Color.clear.preference(
            key: DetailMarkersKey.self,
            value: DetailMarkers(top: g.frame(in: .named("detailScroll")).minY))
        })
        .padding(.horizontal, 22).padding(.top, 16)
        .frame(maxWidth: 760, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .coordinateSpace(name: "detailScroll")
      .background(GeometryReader { g in
        Color.clear.onChange(of: g.size.height, initial: true) { _, h in viewportHeight = h }
      })
      .onPreferenceChange(DetailMarkersKey.self) { m in
        // Unpin only when the content top rises (the user scrolled up): growth at the end
        // moves the bottom marker but never the top. Re-pin once the end is back in view.
        if let top = m.top {
          if let last = memory.top, top > last + 1, pinnedToBottom { pinnedToBottom = false }
          memory.top = top
        }
        if let bottom = m.bottom, bottom <= viewportHeight + 24, !pinnedToBottom {
          pinnedToBottom = true
        }
      }
      // Follow new activity only while the user is at the bottom; scrolling up to read stays put.
      .onChange(of: kids.count) { if pinnedToBottom { proxy.scrollTo("bottom", anchor: .bottom) } }
      .environment(\.fileLinks, links)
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
    .outlined(Theme.panel, radius: Theme.radiusLarge)
  }

  private func resultBox(_ text: String, failed: Bool) -> some View {
    let tint = failed ? Theme.red : Theme.green
    return HStack(spacing: 0) {
      Rectangle().fill(tint.opacity(0.6)).frame(width: 2.5)
      MarkdownView(text: text, selectableProse: true)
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
        let unavailable = model.unavailableAgentMessage(for: session.thread)
        let canCompose = !session.thread.archived && unavailable == nil && !session.handedOff
        VStack(spacing: 0) {
          TranscriptView(session: session)
          // As in `ThreadView`: a subagent whose worktree is gone, or going, says so here too.
          if model.missingWorktrees.contains(session.thread.id) {
            WorktreeRemovedBanner(thread: session.thread)
          } else if model.worktreeWork.contains(session.thread.id) {
            WorktreeRemovingBanner()
          } else if let unavailable, !session.thread.archived {
            AgentUnavailableBanner(message: unavailable)
          }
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
    let toolCount = session?.summary.toolCount ?? 0
    let turns = session?.summary.userTurnCount ?? 0
    let nested = model.childThreads(of: childThread.id).count + (session?.subagents.count ?? 0)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if canGoBack { subagentBackButton(backLabel, action: onBack) }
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

        headerButton(copiedID ? "checkmark" : "doc.on.doc", size: 10, color: copiedID ? Theme.green : Theme.textDim) {
          copySubagentID(childThread.id)
          copiedID = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedID = false }
        }
        .help("Copy subagent ID (\(childThread.id.uuidString.lowercased().prefix(8)))")

        if childThread.isWorktree {
          headerButton("arrow.triangle.branch", size: 10.5) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: childThread.cwd)
          }
          .help("Reveal worktree in Finder: \(childThread.cwd)")
        }

        headerButton("square.split.2x1", size: 11) {
          model.placeThread(childThread.id, beside: rootSession.thread.id, edge: .trailing)
          onClose()
        }
        .help("Open side-by-side in a split pane")

        subagentCloseButton(action: onClose)
      }

      subagentMetaLine([
        session?.currentModel ?? childThread.model,
        session?.currentMode ?? childThread.mode,
        childThread.branch.map { childThread.isWorktree ? "worktree: \($0)" : $0 },
        turns > 0 ? (turns == 1 ? "1 turn" : "\(turns) turns") : nil,
        toolCount > 0 ? (toolCount == 1 ? "1 tool call" : "\(toolCount) tool calls") : nil,
        nested > 0 ? "\(nested) nested" : nil,
        childThread.created.formatted(date: .omitted, time: .shortened),
      ])
    }
    .padding(.horizontal, 18).padding(.vertical, 12)
    .background(Theme.sidebar)
  }

  private func headerButton(
    _ symbol: String, size: CGFloat, color: Color = Theme.textDim, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: size))
        .foregroundStyle(color)
        .frame(width: 22, height: 22)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
    }
    .buttonStyle(.plain)
  }
}

/// A running subagent's elapsed time. Like `TurnElapsedLabel`, the string lives in a text layer
/// that a timer sets once a second, so a tick costs no SwiftUI body pass and no layout. Unlike
/// it, the label hugs its text (it sits in chips and headers of different fonts); its width
/// changes only when the text gets longer ("9s" to "10s", "59s" to "1m 00s"), which is
/// rare, and only then is the intrinsic size invalidated.
struct LiveElapsedLabel: NSViewRepresentable {
  let startedAt: Date
  let size: CGFloat
  let color: Color
  /// The configured mono font, passed in so a Settings change reaches `updateNSView`.
  let fontName: String?
  /// Changes when the label widens; it makes SwiftUI call `updateNSView` and `sizeThatFits`
  /// again, which `invalidateIntrinsicContentSize` alone doesn't promise once `sizeThatFits`
  /// is implemented.
  let revision: Int
  let onResize: () -> Void

  func makeNSView(context: Context) -> LiveView { LiveView(startedAt: startedAt, size: size) }

  func updateNSView(_ view: LiveView, context: Context) {
    view.onResize = onResize
    view.configure(startedAt: startedAt, size: size, color: NSColor(color), fontName: fontName)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveView, context: Context) -> CGSize? {
    nsView.intrinsicContentSize
  }

  final class LiveView: NSView {
    private var startedAt: Date
    private var size: CGFloat
    private var color = NSColor.secondaryLabelColor
    private var timer: Timer?
    private var shown = ""
    var onResize: (() -> Void)?
    private var fontName: String?
    private var textSize = CGSize(width: 1, height: 12)
    private let text = CATextLayer()

    init(startedAt: Date, size: CGFloat) {
      self.startedAt = startedAt
      self.size = size
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      text.alignmentMode = .left
      text.actions = ["contents": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(text)
      applyFont()
      tick()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { textSize }

    func configure(startedAt: Date, size: CGFloat, color: NSColor, fontName: String?) {
      var dirty = false
      if self.fontName != fontName { self.fontName = fontName; applyFont(); dirty = true }
      if self.startedAt != startedAt { self.startedAt = startedAt; dirty = true }
      if self.size != size { self.size = size; applyFont(); dirty = true }
      if self.color != color { self.color = color; dirty = true }
      if dirty { shown = ""; tick() }
    }

    /// The `NSFont` twin of `Theme.mono`.
    private func monoFont(_ size: CGFloat) -> NSFont {
      if let name = fontName, let font = NSFont(name: name, size: size) { return font }
      return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    private func applyFont() {
      let font = monoFont(size)
      text.font = font
      text.fontSize = size
      shown = ""
    }

    /// Only a view in a window ticks: a closed transcript stops its timer.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      timer?.invalidate()
      timer = nil
      guard let window else { return }
      text.contentsScale = window.backingScaleFactor
      tick()
      let next = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.tick() }
      }
      next.tolerance = 0.2
      RunLoop.main.add(next, forMode: .common)
      timer = next
    }

    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      if let window { text.contentsScale = window.backingScaleFactor }
    }

    private func tick() {
      let label = ElapsedText.format(max(0, Date().timeIntervalSince(startedAt)))
      guard label != shown else { return }
      shown = label
      let font = monoFont(size)
      let measured = (label as NSString).size(withAttributes: [.font: font])
      let fit = CGSize(width: ceil(measured.width), height: ceil(measured.height))
      text.foregroundColor = color.cgColor
      text.string = label
      text.frame = CGRect(origin: .zero, size: fit)
      if fit != textSize {
        let grew = fit.width != textSize.width
        textSize = fit
        invalidateIntrinsicContentSize()
        // A wider label must be laid out again. State is changed outside the view update.
        if grew { DispatchQueue.main.async { [weak self] in self?.onResize?() } }
      }
    }
  }
}
