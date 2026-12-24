import AppKit
import SwiftUI
import WalrusCore

// The chat's subagents, drawn as a tree that branches off the chat: Walrus agents (full
// sessions on any agent) and the agent's own subagents. `SubagentSidePanel` sits beside the
// conversation; panes too narrow for it show the same tree in a popover from `SubagentButton`.

// MARK: - State

/// Whether a chat's subagent panel is open. A reference the chat's column never reads, so
/// opening the panel or a subagent starting doesn't re-evaluate the transcript. Kept per chat
/// for the life of the app (`of(_:)`): a pane's view is destroyed when its chat leaves the
/// screen, and closing the panel has to outlast that.
@MainActor
@Observable
final class SubagentPanelState {
  nonisolated static let panelWidth: CGFloat = 288
  /// The panel opens beside the chat only while the conversation keeps a readable width.
  nonisolated static let minimumPaneWidth: CGFloat = 460 + panelWidth

  private static var states: [UUID: SubagentPanelState] = [:]

  static func of(_ thread: UUID) -> SubagentPanelState {
    if let state = states[thread] { return state }
    let state = SubagentPanelState()
    states[thread] = state
    return state
  }

  /// The user's own choice for this chat; nil follows `activated`.
  var choice: Bool?
  /// A subagent has run while this chat was open. It stays set when they finish, so results
  /// don't slide away as they land; a chat whose subagents all finished long ago opens closed.
  var activated = false

  /// `active` (a subagent is running now) counts at once, before `activated` is recorded, so a
  /// chat that opens with one running is laid out once, with the panel.
  func isOpen(wide: Bool, active: Bool) -> Bool { wide && (choice ?? (activated || active)) }
}

/// One subagent's state, the same for both kinds.
enum SubagentPhase: Int {
  case waiting, running, failed, stopped, done

  init(_ status: SubagentInfo.Status) {
    self = switch status {
    case .running: .running
    case .done: .done
    case .failed: .failed
    case .stopped: .stopped
    }
  }

  init(_ status: ThreadStatus) {
    self = switch status {
    case .starting, .working: .running
    case .needsInput: .waiting
    case .idle: .done
    case .error: .failed
    }
  }

  var isActive: Bool { self == .running || self == .waiting }

  /// `tint` is the running color: the subagent's own agent color.
  func color(_ tint: Color) -> Color {
    switch self {
    case .running: tint
    case .waiting: Theme.amber
    case .failed: Theme.red
    case .stopped: Theme.textFaint
    case .done: Theme.green
    }
  }

  var symbol: String? {
    switch self {
    case .running: nil
    case .waiting: "exclamationmark"
    case .failed: "xmark"
    case .stopped: "stop.fill"
    case .done: "checkmark"
    }
  }

  var label: String {
    switch self {
    case .running: "Running"
    case .waiting: "Needs your input"
    case .failed: "Failed"
    case .stopped: "Stopped"
    case .done: "Done"
    }
  }
}

/// Both kinds of subagent of one chat, with their states.
@MainActor
struct SubagentRoster {
  let walrus: [ThreadInfo]
  let native: [SubagentEntry]
  let phases: [SubagentPhase]

  init(_ session: ThreadSession, model: AppModel) {
    walrus = model.childThreads(of: session.thread.id)
    native = session.recentSubagents
    phases = walrus.map { SubagentPhase(model.existingSession($0.id)?.status ?? .idle) }
      + native.map { SubagentPhase($0.info.status) }
  }

  var isEmpty: Bool { phases.isEmpty }
  func count(_ phase: SubagentPhase) -> Int { phases.count { $0 == phase } }
  var active: Int { phases.count { $0.isActive } }

  /// "1 needs you, 2 running, 3 done"
  var summary: String {
    let parts: [(SubagentPhase, String)] = [
      (.waiting, count(.waiting) == 1 ? "needs you" : "need you"), (.running, "running"),
      (.failed, "failed"), (.stopped, "stopped"), (.done, "done"),
    ]
    return parts.compactMap { phase, word in
      let n = count(phase)
      return n == 0 ? nil : "\(n) \(word)"
    }.joined(separator: ", ")
  }
}

// MARK: - Button (header) and detail sheet

/// The chat header's subagent control: how many there are and how many are running. It opens
/// the side panel, or a popover with the same tree where the panel doesn't fit. It also
/// presents the detail sheet for whatever the chat's cards and tree open, so it stays mounted
/// (drawing nothing) while there are no subagents.
struct SubagentButton: View {
  let session: ThreadSession
  /// False inside the detail sheet itself, where a pick pushes onto the open stack.
  var presentsSheet = true
  /// This chat's side panel; nil where there is none.
  var panel: SubagentPanelState?
  /// The pane has room for `panel`.
  var wide = false
  @Environment(AppModel.self) private var model
  @State private var listShown = false
  /// Holds the detail sheet for one run loop tick while the popover finishes closing.
  @State private var deferringSheet = false
  @State private var hover = false
  private var nav: SubagentNavigator { SubagentNavigator.shared }

  var body: some View {
    let roster = SubagentRoster(session, model: model)
    let _ = nav.path  // observe so the sheet reacts when a card or row is clicked
    let _ = nav.ownerThreadID
    HStack(spacing: 0) {
      Color.clear.frame(width: 0, height: 0)
      if !roster.isEmpty { button(roster) }
    }
    .onChange(of: roster.isEmpty) { _, empty in if empty { listShown = false } }
    // The panel took over (the pane got wider): don't leave the same tree open twice.
    .onChange(of: panelOpen(roster)) { _, open in if open { listShown = false } }
    // A row in the popover opened a subagent: close the popover first, then open the sheet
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
              || FileViewer.of(target.absolutePath) != nil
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

  /// Shown when this button's session owns the open subagent sheet.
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

  private func panelOpen(_ roster: SubagentRoster) -> Bool {
    panel?.isOpen(wide: wide, active: roster.active > 0) ?? false
  }

  private func button(_ roster: SubagentRoster) -> some View {
    let open = panelOpen(roster) || listShown
    let total = roster.phases.count
    let waiting = roster.count(.waiting)
    let title = total == 1 ? "1 subagent" : "\(total) subagents"
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    return Button {
      if let panel, wide { panel.choice = !panelOpen(roster) } else { listShown.toggle() }
    } label: {
      ViewThatFits(in: .horizontal) {
        label(title, roster: roster, waiting: waiting)
        label("\(total)", roster: roster, waiting: waiting)
      }
      .padding(.horizontal, 8).frame(height: 24)
      .background(open ? Theme.selected : (hover ? Theme.raised : .clear), in: shape)
      .overlay { shape.strokeBorder(waiting > 0 ? Theme.amber.opacity(0.6) : Theme.border, lineWidth: 1) }
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(open ? "Hide subagents" : "Show subagents: \(roster.summary)")
    .accessibilityLabel("\(title), \(roster.summary)")
    .popover(isPresented: $listShown, arrowEdge: .bottom) {
      SubagentTree(session: session, inSheet: !presentsSheet)
        .frame(width: SubagentPanelState.panelWidth)
        .frame(maxHeight: 460)
        .fixedSize(horizontal: false, vertical: true)
        .environment(model)
    }
  }

  private func label(_ title: String, roster: SubagentRoster, waiting: Int) -> some View {
    HStack(spacing: 6) {
      if roster.active > 0 {
        StatusDot(status: waiting > 0 ? .needsInput : .working, scale: 0.85)
      } else {
        Image(systemName: "arrow.triangle.branch")
          .font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.textMuted)
      }
      Text(title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.textDim).lineLimit(1)
    }
    .fixedSize()
  }
}

// MARK: - Side panel

/// A chat and the panel at its trailing edge. Not an `HStack`: to divide its width a stack
/// measures each child at several widths, which lays out the whole transcript every time (it
/// made switching chats about 15% slower). The panel knows its width, so the chat is asked once.
struct ChatBesidePanel: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 600, height: 400))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let panel = subviews[1].sizeThatFits(ProposedViewSize(width: nil, height: bounds.height)).width
    let chat = max(0, bounds.width - panel)
    subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: chat, height: bounds.height))
    subviews[1].place(
      at: CGPoint(x: bounds.minX + chat, y: bounds.minY),
      proposal: ProposedViewSize(width: panel, height: bounds.height))
  }

  // No guides of its own. The default asks every child for theirs, which lays the whole
  // transcript out again whenever a container around the chat aligns it.
  func explicitAlignment(
    of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) -> CGFloat? { nil }
  func explicitAlignment(
    of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) -> CGFloat? { nil }
}

/// The trailing edge of a chat: nothing, or the open panel. Its own view so subagents coming,
/// working and going only re-evaluate this, never the transcript beside it.
struct SubagentSidePanel: View {
  let session: ThreadSession
  let panel: SubagentPanelState
  let wide: Bool
  @Environment(AppModel.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let roster = SubagentRoster(session, model: model)
    let open = panel.isOpen(wide: wide, active: roster.active > 0) && !roster.isEmpty
    // The width changes at once and only the panel's contents slide: animating the width would
    // lay out the whole transcript again on every frame.
    HStack(spacing: 0) {
      Color.clear.frame(width: 0)
      if open {
        SubagentTree(session: session) { panel.choice = false }
          .frame(width: SubagentPanelState.panelWidth - 8)
          .frame(maxHeight: .infinity, alignment: .top)
          .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
          .overlay { RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.border, lineWidth: 1) }
          .padding(.trailing, 8).padding(.vertical, 8)
          .transition(reduceMotion ? .opacity : .offset(x: 28).combined(with: .opacity))
      }
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.1), value: open)
    .onChange(of: roster.active > 0, initial: true) { _, active in
      if active { panel.activated = true }
    }
  }
}

// MARK: - Tree

/// The heading, progress and tree, shared by the side panel and the popover.
struct SubagentTree: View {
  let session: ThreadSession
  var inSheet = false
  var onClose: (() -> Void)?
  @Environment(AppModel.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let roster = SubagentRoster(session, model: model)
    let owner = session.thread.id
    let motion: Animation? = reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14)
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Text("Subagents").font(Theme.ui(13, .semibold)).foregroundStyle(Theme.text)
          Spacer(minLength: 4)
          if let onClose {
            ChromeIconButton(symbol: "xmark", help: "Hide subagents", size: 22, iconSize: 10, action: onClose)
              .accessibilityLabel("Hide subagents")
          }
        }
        .frame(height: 22)
        SubagentProgress(phases: roster.phases)
        Text(roster.summary)
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).monospacedDigit()
          .contentTransition(.numericText())
      }
      .padding(.leading, 14).padding(.trailing, onClose == nil ? 14 : 8)
      .padding(.top, 10).padding(.bottom, 12)
      Hairline()
      ScrollView {
        // Eager: rows change height as agents work, and a chat has at most tens of them.
        VStack(alignment: .leading, spacing: 0) {
          root
          if !roster.walrus.isEmpty {
            SubagentGroupLabel(title: "Walrus agents", last: false)
              .help("Full sessions on any agent. Open one to read along or message it.")
            ForEach(roster.walrus) { child in
              WalrusSubagentNode(
                thread: child, owner: owner, inSheet: inSheet,
                last: roster.native.isEmpty && child.id == roster.walrus.last?.id)
                .transition(arrival)
            }
          }
          if !roster.native.isEmpty {
            SubagentGroupLabel(title: "Inside \(session.spec.name)", last: false)
              .help("Subagents \(session.spec.name) runs within its own session")
            ForEach(roster.native) { entry in
              NativeSubagentNode(
                entry: entry, agent: session.thread.agent, owner: owner, sheetOwner: owner, inSheet: inSheet,
                last: entry.id == roster.native.last?.id)
                .transition(arrival)
            }
          }
        }
        .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 10)
        .animation(motion, value: roster.walrus.map(\.id))
        .animation(motion, value: roster.native.map(\.id))
        .animation(motion, value: roster.phases)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  private var arrival: AnyTransition {
    reduceMotion ? .opacity : .offset(y: -10).combined(with: .opacity)
  }

  /// The chat itself: what every branch grows from.
  private var root: some View {
    HStack(spacing: 8) {
      SubagentTile(agent: session.thread.agent, phase: nil)
      VStack(alignment: .leading, spacing: 1) {
        Text(session.spec.name).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text)
        Text("This chat").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

/// One segment per subagent, colored by state: the whole group at a glance.
private struct SubagentProgress: View {
  let phases: [SubagentPhase]

  var body: some View {
    // Finished first, so the bar fills from the left as subagents report back.
    let sorted = phases.sorted { $0.rawValue > $1.rawValue }
    // The gaps alone would outgrow the panel with very many.
    HStack(spacing: sorted.count > 24 ? 0 : 3) {
      ForEach(Array(sorted.enumerated()), id: \.offset) { _, phase in
        Capsule().fill(phase.color(Theme.blue).opacity(phase == .running ? 0.55 : 1))
          .frame(height: 4)
      }
    }
    .animation(.easeOut(duration: 0.3), value: phases)
    .accessibilityHidden(true)
  }
}

private enum TreeMetrics {
  static let tile: CGFloat = 26
  /// Row padding above the tile.
  static let top: CGFloat = 8
  /// Where a branch leaves the trunk: under the middle of the parent's tile.
  static let trunk: CGFloat = tile / 2
  static let gutter: CGFloat = 26
}

private struct SubagentGroupLabel: View {
  let title: String
  let last: Bool

  var body: some View {
    SectionLabel(title)
      .padding(.leading, TreeMetrics.gutter).padding(.top, 14).padding(.bottom, 2)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(alignment: .leading) {
        TreeBranch(turns: false, continues: !last, flow: nil, line: Theme.borderStrong, animate: false).frame(width: TreeMetrics.gutter)
      }
  }
}

/// A subagent on its branch, with room below for subagents of its own.
private struct SubagentNode<Trailing: View, Accessory: View, RowMenu: View, Nested: View>: View {
  let agent: String
  let name: String
  let caption: String
  let activity: String?
  let phase: SubagentPhase
  let last: Bool
  let hasNested: Bool
  let help: String
  let open: () -> Void
  @ViewBuilder let trailing: () -> Trailing
  /// Beside the row's button, for a control of its own.
  @ViewBuilder let accessory: () -> Accessory
  /// For this row only: a menu on the whole node would also answer for the nested rows, and
  /// offer to delete the parent from its child.
  @ViewBuilder let menu: () -> RowMenu
  @ViewBuilder let nested: () -> Nested
  @State private var hover = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let tint = Theme.agentColor(agent)
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 0) {
        Button(action: open) {
          HStack(alignment: .top, spacing: 8) {
            SubagentTile(agent: agent, phase: phase)
            VStack(alignment: .leading, spacing: 2) {
              Text(name)
                .font(Theme.ui(12, phase.isActive ? .semibold : .medium))
                .foregroundStyle(phase.isActive || hover ? Theme.text : Theme.textDim)
                .lineLimit(phase.isActive ? 2 : 1).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
              HStack(spacing: 5) {
                Text(caption).lineLimit(1).truncationMode(.tail)
                trailing()
              }
              .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
              if phase == .waiting {
                Text(phase.label).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.amber)
              } else if phase == .running || phase == .failed, let activity {
                Text(activity)
                  .font(Theme.ui(11))
                  .foregroundStyle(phase == .failed ? Theme.red : Theme.textDim)
                  .lineLimit(1).truncationMode(.tail)
                  .id(activity)
                  .transition(reduceMotion ? .opacity : .push(from: .bottom))
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: activity)
          }
          .padding(.vertical, TreeMetrics.top).padding(.trailing, 8)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("\(name), \(caption), \(phase.label)")
        accessory().padding(.top, TreeMetrics.top)
      }
      .background(alignment: .topLeading) {
        // Joins the tile to the branches below it.
        if hasNested {
          Rectangle().fill(Theme.borderStrong).frame(width: 1.25)
            .padding(.top, TreeMetrics.top + TreeMetrics.tile).padding(.leading, TreeMetrics.trunk - 0.625)
        }
      }
      .background { shape.fill(hover ? Theme.raised : .clear).padding(.leading, -2).padding(.vertical, 2) }
      .onHover { hover = $0 }
      .contentShape(Rectangle())
      .contextMenu { menu() }
      nested()
    }
    .padding(.leading, TreeMetrics.gutter)
    .background(alignment: .leading) {
      TreeBranch(
        turns: true, continues: !last, flow: phase.isActive ? phase.color(tint) : nil, line: Theme.borderStrong,
        animate: AppActivity.shared.isForeground && !reduceMotion)
        .frame(width: TreeMetrics.gutter)
    }
  }
}

/// A Walrus agent: a session of its own, which can have both kinds of subagent under it.
private struct WalrusSubagentNode: View {
  let thread: ThreadInfo
  /// The chat whose sheet opens the picked subagent.
  let owner: UUID
  let inSheet: Bool
  let last: Bool
  @Environment(AppModel.self) private var model

  var body: some View {
    let live = model.existingSession(thread.id)
    let phase = SubagentPhase(live?.status ?? .idle)
    let agentName = model.config.agent(thread.agent)?.name ?? thread.agent
    let tools = live?.summary.toolCount ?? 0
    let children = model.childThreads(of: thread.id)
    // Its finished native subagents are in its own transcript; here they would only add rows.
    let running = live?.subagents.filter(\.info.isRunning) ?? []
    SubagentNode(
      agent: thread.agent, name: crossSubagentName(thread),
      caption: agentName + (model.deviceLabel(thread).map { " on \($0)" } ?? "") + (tools > 0 ? (tools == 1 ? ", 1 tool" : ", \(tools) tools") : ""),
      activity: crossSubagentActivityLine(live), phase: phase, last: last,
      hasNested: !children.isEmpty || !running.isEmpty,
      help: "Open this \(agentName) session", open: open
    ) {
      EmptyView()
    } accessory: {
      if let page = model.browsers.page(thread: thread.id) {
        ShowBrowserButton(page: page, compact: true).padding(.trailing, 6)
      }
    } menu: {
      menuItems(live)
    } nested: {
      ForEach(children) { child in
        WalrusSubagentNode(
          thread: child, owner: owner, inSheet: inSheet,
          last: running.isEmpty && child.id == children.last?.id)
      }
      ForEach(running) { entry in
        NativeSubagentNode(
          entry: entry, agent: thread.agent, owner: thread.id, sheetOwner: owner, inSheet: inSheet,
          last: entry.id == running.last?.id)
      }
    }
  }

  @ViewBuilder private func menuItems(_ live: ThreadSession?) -> some View {
    Button("Open", action: open)
    Button("Open in Split Pane") { model.placeThread(thread.id, beside: owner, edge: .trailing) }
    if live?.isBusy == true { Button("Stop Subagent") { live?.cancel() } }
    Divider()
    Button("Copy Subagent ID") { copySubagentID(thread.id) }
    if thread.isWorktree, !model.isRemote(thread) {
      Button("Reveal Worktree in Finder") {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.effectiveWorktreePath)
      }
    }
    WorktreeMenuItems(thread: thread)
    Divider()
    Button("Delete Subagent", role: .destructive) {
      Task {
        // No question asked, unless there is something to lose track of.
        guard await model.unmergedSubagentWork(deleting: [thread.id])?.isEmpty == true else {
          model.threadDeleteRequest = thread.id
          return
        }
        if SubagentNavigator.shared.path.contains(.session(threadID: thread.id)) {
          SubagentNavigator.shared.close()
        }
        model.deleteThread(thread)
      }
    }
  }

  private func open() {
    SubagentNavigator.shared.select(.session(threadID: thread.id), inSheet: inSheet, owner: owner)
  }
}

/// A subagent the agent runs inside its own session.
private struct NativeSubagentNode: View {
  let entry: SubagentEntry
  let agent: String
  /// The session whose transcript holds the subagent.
  let owner: UUID
  /// The chat whose sheet opens it.
  let sheetOwner: UUID
  let inSheet: Bool
  let last: Bool

  var body: some View {
    let info = entry.info
    SubagentNode(
      agent: agent, name: subagentName(info), caption: info.agentType ?? "Subagent",
      activity: subagentActivityLine(info), phase: SubagentPhase(info.status), last: last, hasNested: false,
      help: info.prompt.map(subagentFirstLine) ?? "Open this subagent's transcript"
    ) {
      SubagentNavigator.shared.select(
        .native(toolID: entry.id, ownerThreadID: owner), inSheet: inSheet, owner: sheetOwner)
    } trailing: {
      Spacer(minLength: 4)
      ElapsedText(info: info, size: 10.5, color: Theme.textMuted)
    } accessory: {
      EmptyView()
    } menu: {
      Button("Open") {
        SubagentNavigator.shared.select(
          .native(toolID: entry.id, ownerThreadID: owner), inSheet: inSheet, owner: sheetOwner)
      }
    } nested: {
      EmptyView()
    }
  }
}

/// An agent's logo in a round tile: a sweeping arc while it runs, a badge for how it ended.
private struct SubagentTile: View {
  let agent: String
  /// Nil for the chat at the root.
  let phase: SubagentPhase?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let tint = Theme.agentColor(agent)
    ZStack {
      Circle().fill(Theme.raised)
      Circle().strokeBorder(phase == .waiting ? Theme.amber : Theme.border, lineWidth: 1)
      if phase == .running {
        OrbitArc(color: tint, animate: AppActivity.shared.isForeground && !reduceMotion)
          .transition(.opacity)
      }
      AgentLogo(agent: agent, size: 13)
        .opacity(phase == .stopped ? 0.5 : 1)
    }
    .frame(width: TreeMetrics.tile, height: TreeMetrics.tile)
    .overlay(alignment: .bottomTrailing) {
      if let phase, let symbol = phase.symbol {
        Image(systemName: symbol)
          .font(.system(size: 6.5, weight: .black))
          .foregroundStyle(phase.color(tint).contrastingInk)
          .frame(width: 12, height: 12)
          .background(phase.color(tint), in: Circle())
          .overlay { Circle().stroke(Theme.sidebar, lineWidth: 1.5) }
          .offset(x: 3, y: 3)
          .id(phase)
          .transition(reduceMotion ? .opacity : .scale(scale: 0.2).combined(with: .opacity))
      }
    }
    .accessibilityHidden(true)
  }
}

// MARK: - Core Animation pieces

/// The arc around a running subagent's tile. Like `StatusHalo`, the loop is a layer animation
/// that the render server runs, so a subagent working for an hour costs the main thread nothing.
private struct OrbitArc: NSViewRepresentable {
  let color: Color
  let animate: Bool

  func makeNSView(context: Context) -> ArcView { ArcView() }
  func updateNSView(_ view: ArcView, context: Context) { view.show(NSColor(color), animate: animate) }

  final class ArcView: NSView {
    private let arc = CAShapeLayer()
    private var animate = false

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      arc.fillColor = nil
      arc.lineWidth = 1.75
      arc.lineCap = .round
      arc.strokeEnd = 0.3
      arc.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "strokeColor": NSNull()]
      layer?.addSublayer(arc)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      arc.bounds = bounds
      arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
      arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 0.875, dy: 0.875), transform: nil)
    }

    func show(_ color: NSColor, animate: Bool) {
      arc.strokeColor = color.cgColor
      guard animate != self.animate else { return }
      self.animate = animate
      restart()
    }

    /// A layer drops its animations when it leaves the window, so each arrival starts one.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      restart()
    }

    private func restart() {
      arc.removeAnimation(forKey: "orbit")
      guard window != nil, animate else { return }
      let turn = CABasicAnimation(keyPath: "transform.rotation.z")
      turn.fromValue = 0
      turn.toValue = -2 * Double.pi
      turn.duration = 1.3
      turn.repeatCount = .infinity
      arc.add(turn, forKey: "orbit")
    }
  }
}

/// One row's part of the tree's lines: the trunk, and a curved branch to the row's tile. The
/// branch draws itself in when the row arrives, and a pulse travels along it while the
/// subagent works. Both run as layer animations (see `OrbitArc`).
struct TreeBranch: NSViewRepresentable {
  /// The row hangs a tile off the trunk (a group heading doesn't).
  let turns: Bool
  /// More rows follow on this trunk.
  let continues: Bool
  /// The pulse's color while the subagent is active.
  let flow: Color?
  /// Passed in, like the pulse's state, rather than read in `updateNSView`: a theme switch or
  /// the app leaving the foreground then always reaches the layers (see `StatusHalo`).
  let line: Color
  let animate: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeNSView(context: Context) -> BranchView { BranchView() }

  func updateNSView(_ view: BranchView, context: Context) {
    view.show(
      turns: turns, continues: continues, line: NSColor(line), flow: flow.map { NSColor($0) },
      animate: animate, drawIn: !reduceMotion)
  }

  final class BranchView: NSView {
    private let trunk = CAShapeLayer()
    private let branch = CAShapeLayer()
    private let pulse = CAShapeLayer()
    private var turns = false, continues = false, flowing = false, animate = false
    private var drawIn = false, drawn = false

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      for l in [trunk, branch, pulse] {
        l.fillColor = nil
        l.lineWidth = 1.25
        l.lineCap = .round
        l.actions = [
          "path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(), "strokeStart": NSNull(), "strokeEnd": NSNull(),
        ]
        layer?.addSublayer(l)
      }
      pulse.lineWidth = 1.75
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    /// Checked by the layout soak.
    var isFlowing: Bool { pulse.animation(forKey: "flow") != nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(turns: Bool, continues: Bool, line: NSColor, flow: NSColor?, animate: Bool, drawIn: Bool) {
      trunk.strokeColor = line.cgColor
      branch.strokeColor = line.cgColor
      if let flow { pulse.strokeColor = flow.cgColor }
      self.drawIn = drawIn
      if self.turns != turns || self.continues != continues {
        self.turns = turns
        self.continues = continues
        needsLayout = true
      }
      pulse.isHidden = flow == nil
      if flowing != (flow != nil) || self.animate != animate {
        flowing = flow != nil
        self.animate = animate
        restart()
      }
    }

    override func layout() {
      super.layout()
      let x = TreeMetrics.trunk, y = TreeMetrics.top + TreeMetrics.tile / 2, r: CGFloat = 8
      let line = CGMutablePath()
      if continues {
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: bounds.height))
      }
      trunk.path = line
      let curve = CGMutablePath()
      if turns {
        curve.move(to: CGPoint(x: x, y: 0))
        curve.addLine(to: CGPoint(x: x, y: y - r))
        curve.addQuadCurve(to: CGPoint(x: x + r, y: y), control: CGPoint(x: x, y: y))
        curve.addLine(to: CGPoint(x: bounds.width - 1, y: y))
      }
      branch.path = curve
      pulse.path = curve
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil, !drawn {
        drawn = true
        if drawIn, turns {
          let draw = CABasicAnimation(keyPath: "strokeEnd")
          draw.fromValue = 0
          draw.toValue = 1
          draw.duration = 0.4
          draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
          branch.add(draw, forKey: "draw")
        }
      }
      restart()
    }

    /// Holding still (in the background, or with Reduce Motion) the whole branch stays lit.
    private func restart() {
      pulse.removeAnimation(forKey: "flow")
      guard window != nil, flowing, animate else { return }
      let head = CAKeyframeAnimation(keyPath: "strokeEnd")
      head.values = [0, 1, 1]
      head.keyTimes = [0, 0.6, 1]
      let tail = CAKeyframeAnimation(keyPath: "strokeStart")
      tail.values = [0, 0, 1, 1]
      tail.keyTimes = [0, 0.25, 0.8, 1]
      let flow = CAAnimationGroup()
      flow.animations = [head, tail]
      flow.duration = 1.7
      flow.repeatCount = .infinity
      flow.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      pulse.add(flow, forKey: "flow")
    }
  }
}
