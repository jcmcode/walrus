import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Every session at once, across projects or in one: a board of what waits, works and rests, or
/// a list by project. Picking a session opens it in its project, the app's other view; the
/// switch at the top of the sidebar (`SidebarModeSwitch`, ⇧⌘K) moves between the two.
struct SessionsView: View {
  static let symbol = "rectangle.split.3x1"

  enum Style: String, CaseIterable {
    case board, list
    var title: String { self == .board ? "Board" : "List" }
    var symbol: String { self == .board ? "rectangle.split.3x1" : "list.bullet" }
  }

  @Environment(AppModel.self) private var model
  let scope: SessionScope
  /// Snapshots pick a style without touching user defaults.
  var styleOverride: Style?
  @AppStorage("sessionsStyle") private var storedStyle = Style.board
  @AppStorage("sidebarVisible") private var sidebarVisible = true
  @State private var filter = ""
  @FocusState private var filterFocused: Bool
  @State private var drag = DragPreview<Int>()
  @State private var renaming: ThreadInfo?
  @State private var title = ""
  private var style: Style { styleOverride ?? storedStyle }
  private var projects: [Project] { model.projects.filter { scope.includes($0.id) } }

  var body: some View {
    let waiting = model.sessionsWaitingOnSubagents
    let status = { (t: ThreadInfo) in waiting.contains(t.id) ? .needsInput : model.status(of: t) }
    VStack(spacing: 0) {
      let columns = SessionOverview.columns(
        projects: projects, threads: projects.flatMap(model.kanbanThreads(in:)), matching: filter,
        status: status)
      header(SessionOverview.counts(threads: projects.flatMap(model.threads(in:)), status: status))
      switch style {
      case .board: board(columns, status: status)
      case .list: SessionList(projects: projects, filter: filter, status: status, onRename: rename)
      }
    }
    .onDisappear { drag.clear() }
    // ⌘F and ⇧⌘F, which otherwise go to the chat or the sidebar.
    .onChange(of: model.sidebarFilterRequested, initial: true) { _, requested in
      guard requested else { return }
      model.sidebarFilterRequested = false
      filterFocused = true
    }
    // Esc clears a filter before it closes the view.
    .background {
      Button("") { if filter.isEmpty { model.sessionScope = nil } else { filter = "" } }
        .keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
    }
    // An automatic card can move to another column while its rename sheet is open.
    .alert(
      "Rename Session",
      isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
      presenting: renaming
    ) { thread in
      TextField("Title", text: $title)
      Button("Cancel", role: .cancel) {}
      Button("Save") {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, let latest = model.threadInfo(for: thread.id), name != latest.title {
          model.renameThread(latest, to: name)
        }
      }
    }
  }

  private func rename(_ thread: ThreadInfo) {
    title = thread.title
    renaming = thread
  }

  private func board(
    _ columns: [SessionKanbanColumn: [ThreadInfo]], status: @escaping (ThreadInfo) -> ThreadStatus
  ) -> some View {
    GeometryReader { geometry in
      let spacing: CGFloat = 12
      let inset: CGFloat = 16
      let width = max(220, (geometry.size.width - 2 * inset - 3 * spacing) / 4)
      ScrollView(.horizontal) {
        HStack(spacing: spacing) {
          ForEach(SessionOverview.columnOrder, id: \.self) { column in
            KanbanLane(
              scope: scope, column: column, threads: columns[column] ?? [], filtered: !filter.isEmpty,
              ordered: filter.isEmpty && projects.count == 1, showsProject: projects.count > 1, status: status, drag: drag,
              onRename: rename
            )
            .frame(width: width)
          }
        }
        .padding(.horizontal, inset).padding(.bottom, inset).padding(.top, 4)
        .frame(height: geometry.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  /// Stands in for the sidebar's project list while that is collapsed.
  private var projectMenu: some View {
    Menu {
      Button("All projects") { model.openSessions() }
      Divider()
      ForEach(model.projects) { project in Button(project.name) { model.openSessions(.project(project.id)) } }
    } label: {
      HStack(spacing: 5) {
        Text(scope.projectID == nil ? "All projects" : projects.first?.name ?? "").lineLimit(1)
        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
      }
      .font(Theme.ui(12, .medium)).foregroundStyle(Theme.textDim)
      .padding(.horizontal, 9).frame(height: 28)
      .outlined(Theme.sidebar, radius: Theme.radius)
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    .frame(maxWidth: 180).fixedSize()
    .accessibilityLabel("Project shown")
  }

  /// The top bar names the view and the project; this says how things stand.
  private func header(_ counts: (needsYou: Int, working: Int)) -> some View {
    let waiting = counts.needsYou, working = counts.working
    return HStack(spacing: 10) {
      Text(waiting == 0 ? "Nothing needs you" : waiting == 1 ? "1 session needs you" : "\(waiting) sessions need you")
        .font(Theme.ui(16, .semibold))
        .foregroundStyle(waiting > 0 ? Theme.amber : Theme.text)
        .lineLimit(1)
        .accessibilityAddTraits(.isHeader)
      Text(working == 0 ? "" : "\(working) working")
        .font(Theme.ui(13)).foregroundStyle(Theme.textMuted).lineLimit(1)
      Spacer(minLength: 8)
      if !sidebarVisible && model.projects.count > 1 { projectMenu }
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
        TextField("Filter sessions", text: $filter)
          .textFieldStyle(.plain).font(Theme.ui(12)).foregroundStyle(Theme.text)
          .focused($filterFocused)
          .onKeyPress(.escape) {
            if filter.isEmpty { model.sessionScope = nil } else { filter = "" }
            return .handled
          }
        if !filter.isEmpty {
          Button { filter = "" } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
          }
          .buttonStyle(.plain).accessibilityLabel("Clear filter")
        }
      }
      .padding(.horizontal, 8).frame(height: 28).frame(minWidth: 110, maxWidth: 220)
      .outlined(Theme.sidebar, radius: Theme.radius)
      HStack(spacing: 1) {
        ForEach(Style.allCases, id: \.self) { choice in
          SegmentButton(title: choice.title, symbol: choice.symbol, active: style == choice) { storedStyle = choice }
        }
      }
      .padding(2)
      .outlined(Theme.sidebar, radius: Theme.radius)
      .fixedSize()
      ChromeIconButton(symbol: "xmark", help: "Back to the project (Esc)", size: 26) { model.sessionScope = nil }
        .accessibilityLabel("Back to the project")
    }
    .padding(.leading, 20).padding(.trailing, 12)
    .frame(height: 52)
  }
}

/// One choice of a two-way switch.
struct SegmentButton: View {
  let title: String
  let symbol: String
  let active: Bool
  var badge = 0
  var fills = false
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: symbol).font(.system(size: 10.5))
        Text(title).font(Theme.ui(12, .medium)).lineLimit(1)
        if badge > 0 { ChromeBadge(text: "\(min(badge, 99))", color: Theme.amber) }
      }
      .foregroundStyle(active ? Theme.text : (hover ? Theme.textDim : Theme.textMuted))
      .padding(.horizontal, 9).frame(maxWidth: fills ? .infinity : nil).frame(height: 24)
      .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .accessibilityLabel(badge > 0 ? "\(title), \(badge) waiting for you" : title)
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

// MARK: - Sidebar

/// The app's two views: one project with its chats, or every session at once.
struct SidebarModeSwitch: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    let sessions = model.sessionScope != nil
    HStack(spacing: 1) {
      SegmentButton(title: "Project", symbol: "folder", active: !sessions, fills: true) { model.sessionScope = nil }
        .help("One project and its chats")
      // The project view can't show what waits in other projects, so the way there does.
      let waiting = model.sessionsWaitingOnSubagents
      let needsYou = sessions ? 0 : SessionOverview.counts(
        threads: model.projects.flatMap(model.threads(in:)),
        status: { waiting.contains($0.id) ? .needsInput : model.status(of: $0) }).needsYou
      SegmentButton(
        title: "Sessions", symbol: SessionsView.symbol, active: sessions, badge: needsYou,
        fills: true
      ) { if !sessions { model.openSessions() } }
      .help("Every project's sessions at once (⇧⌘K)")
    }
    .padding(2)
    .outlined(Theme.bg.opacity(0.5), radius: Theme.radius)
    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
  }
}

/// The sidebar beside the Sessions view: projects to narrow it to, with what each is doing.
struct SessionProjectList: View {
  @Environment(AppModel.self) private var model
  let scope: SessionScope

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 2) {
        let waiting = model.sessionsWaitingOnSubagents
        let activity = { (threads: [ThreadInfo]) in
          let counts = SessionOverview.counts(
            threads: threads, status: { waiting.contains($0.id) ? .needsInput : model.status(of: $0) })
          return ProjectActivity(running: counts.working, needsInput: counts.needsYou)
        }
        let all = model.projects.flatMap(model.threads(in:))
        SessionProjectRow(
          name: "All projects", color: nil, count: all.count, activity: activity(all), active: scope == .all
        ) { model.openSessions() }
        SectionLabel("Projects").padding(.leading, 6).padding(.top, 12).padding(.bottom, 4)
        ForEach(model.projects) { project in
          SessionProjectRow(
            name: project.name, color: Theme.projectColor(project), count: model.threads(in: project).count,
            activity: activity(model.threads(in: project)),
            active: scope.projectID == project.id
          ) { model.openSessions(.project(project.id)) }
          .contextMenu {
            Button("Open Project") { model.jumpToProject(project.id) }
            Divider()
            ProjectContextMenu(project: project)
          }
        }
      }
      .padding(.horizontal, 8).padding(.vertical, 8)
    }
    .scrollBounceBehavior(.basedOnSize)
    .dropDestination(for: URL.self) { urls, _ in
      for u in urls where u.hasDirectoryPath { model.addProject(path: u.path) }
      return true
    }
  }
}

private struct SessionProjectRow: View {
  let name: String
  /// Nil for the row that means every project.
  let color: Color?
  let count: Int
  let activity: ProjectActivity
  let active: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    Button(action: action) {
      HStack(spacing: 8) {
        Group {
          if let color {
            Circle().fill(color).frame(width: 7, height: 7)
          } else {
            Image(systemName: "square.stack").font(.system(size: 11)).foregroundStyle(Theme.textDim)
          }
        }
        .frame(width: 14)
        Text(name)
          .font(Theme.ui(12, active ? .semibold : .regular))
          .foregroundStyle(active || hover ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 4)
        ProjectActivityBadges(activity: activity)
        Text("\(count)").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted)
          .frame(minWidth: 16, alignment: .trailing)
      }
      .padding(.horizontal, 8).frame(height: 30)
      .background(active ? Theme.selected : (hover ? Theme.raised : .clear), in: shape)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Show \(color == nil ? "every project's sessions" : "only \(name)'s sessions")")
    .accessibilityLabel(
      "\(name), \(count) sessions" + (activity.needsInput > 0 ? ", \(activity.needsInput) waiting for you" : ""))
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

// MARK: - Board

private extension SessionKanbanColumn {
  var emptyText: String {
    switch self {
    case .ready: "No idle sessions"
    case .working: "Nothing running"
    case .needsInput: "Nothing needs you"
    case .done: "Nothing finished"
    }
  }

  var title: String {
    switch self {
    case .ready: "Ready"
    case .working: "Working"
    case .needsInput: "Needs you"
    case .done: "Done"
    }
  }

  var tint: Color {
    switch self {
    case .ready: Theme.textMuted
    case .working: Theme.blue
    case .needsInput: Theme.amber
    case .done: Theme.green
    }
  }
}

private extension UTType {
  static let walrusKanbanCard = UTType(exportedAs: "dev.jcmcode.walrus.kanban-card", conformingTo: .data)
}

private struct KanbanCardDrag: Codable, Transferable {
  /// The column a drag started in, so a lane doesn't offer a drop that would do nothing.
  @MainActor static var source: SessionKanbanColumn?
  let id: UUID
  let projectID: UUID
  let column: SessionKanbanColumn

  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusKanbanCard).visibility(.ownProcess)
  }
}

private struct KanbanLane: View, DropDelegate {
  @Environment(AppModel.self) private var model
  let scope: SessionScope
  let column: SessionKanbanColumn
  let threads: [ThreadInfo]
  /// A filter is hiding cards, so a position among those left says nothing about the order.
  let filtered: Bool
  /// The cards are one project's, all of them: only then is there an order of the user's own.
  let ordered: Bool
  let showsProject: Bool
  let status: (ThreadInfo) -> ThreadStatus
  let drag: DragPreview<Int>
  let onRename: (ThreadInfo) -> Void
  @State private var dropID = UUID()
  private let inset: CGFloat = 8
  private let spacing: CGFloat = 8
  private var stride: CGFloat { KanbanCard.height + spacing }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 7) {
        Circle().fill(column.tint).frame(width: 7, height: 7)
        Text(column.title)
          .font(Theme.ui(12.5, .semibold))
          .foregroundStyle(Theme.text)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Text("\(threads.count)")
          .font(Theme.ui(12)).monospacedDigit()
          .foregroundStyle(Theme.textMuted)
          .accessibilityLabel("\(threads.count) sessions")
      }
      .padding(.horizontal, 12)
      .frame(height: 38)
      GeometryReader { viewport in
        ScrollView {
          // The cards have a fixed height. The insertion slot follows the scroll content
          // coordinates and needs no row measurements or changes to the layout during a drag.
          LazyVStack(spacing: spacing) {
            ForEach(threads) { thread in
              KanbanCard(
                column: column, thread: thread, status: thread.archived ? .idle : status(thread), showsProject: showsProject,
                onRename: onRename)
                .draggable({
                  KanbanCardDrag.source = column
                  return KanbanCardDrag(id: thread.id, projectID: thread.projectID, column: column)
                }()) {
                  Text(thread.title)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .padding(10)
                    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
                }
            }
            if threads.isEmpty {
              Text(filtered ? "No matches" : column.emptyText)
                .font(Theme.ui(12))
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 42)
            }
          }
          .padding(.horizontal, inset).padding(.bottom, inset)
          .frame(minHeight: viewport.size.height, alignment: .top)
          .contentShape(Rectangle())
          .overlay(alignment: .top) {
            if ordered, let target = drag.target, target.id == dropID {
              Capsule().fill(Theme.accent)
                .frame(height: 2)
                .padding(.horizontal, inset)
                .offset(y: CGFloat(target.zone) * stride - spacing / 2)
                .allowsHitTesting(false)
            }
          }
          .onDrop(of: [.walrusKanbanCard], delegate: self)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
    }
    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay {
      RoundedRectangle(cornerRadius: Theme.radiusLarge)
        .strokeBorder(drag.target?.id == dropID && (ordered || KanbanCardDrag.source != column) ? Theme.accent.opacity(0.7) : Theme.border)
        .allowsHitTesting(false)
    }
  }

  private func slot(at y: CGFloat) -> Int {
    min(threads.count, max(0, Int((y / stride).rounded())))
  }

  func dropEntered(info: DropInfo) { drag.show(slot(at: info.location.y), on: dropID) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    drag.show(slot(at: info.location.y), on: dropID)
    return DropProposal(operation: .move)
  }
  func dropExited(info: DropInfo) { drag.exit(dropID) }

  func performDrop(info: DropInfo) -> Bool {
    let index = slot(at: info.location.y)
    let anchor = ordered && index < threads.count ? threads[index].id : nil
    let ordered = ordered
    drag.clear()
    guard let item = info.itemProviders(for: [.walrusKanbanCard]).first else { return false }
    _ = item.loadTransferable(type: KanbanCardDrag.self) { result in
      guard case .success(let payload) = result, scope.includes(payload.projectID) else { return }
      Task { @MainActor in
        guard model.sessionScope == scope, ordered || payload.column != column,
          let project = model.projects.first(where: { $0.id == payload.projectID })
        else { return }
        if ordered {
          model.moveKanbanThread(payload.id, in: project, from: payload.column, to: column, before: anchor)
        } else if let thread = model.threadInfo(for: payload.id) {
          // Only the column: placing it would write an order for the whole project.
          model.editSidebar(in: project.id) { $0.pinKanbanThread(thread, to: column) }
        }
      }
    }
    return true
  }
}

private struct KanbanCard: View {
  @Environment(AppModel.self) private var model
  let column: SessionKanbanColumn
  let thread: ThreadInfo
  let status: ThreadStatus
  let showsProject: Bool
  let onRename: (ThreadInfo) -> Void
  @State private var hovered = false
  static let height: CGFloat = 98

  var body: some View {
    let project = model.project(for: thread)
    let pinned = project?.kanban?.overrides[thread.id] != nil
    let activity = sessionActivity(thread, status: status, model: model)
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    Button {
      model.selection = thread.id
    } label: {
      VStack(alignment: .leading, spacing: 0) {
        Text(thread.title)
          .font(Theme.ui(13, .semibold))
          .foregroundStyle(Theme.text)
          .lineLimit(2)
          .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
          .padding(.trailing, 20)
        Text(activity ?? thread.branch ?? " ")
          .font(Theme.ui(11)).foregroundStyle(Theme.textDim)
          .lineLimit(1).truncationMode(.tail)
          .padding(.top, 4)
        Spacer(minLength: 0)
        HStack(spacing: 5) {
          AgentLogo(agent: thread.agent, size: 12)
          if showsProject, let project {
            Circle().fill(Theme.projectColor(project)).frame(width: 6, height: 6)
            Text(project.name).truncationMode(.middle)
          } else {
            Text(model.agentName(thread.agent))
          }
          Spacer(minLength: 4)
          // The column says the rest.
          if let note = statusNote(status) {
            Text(note).foregroundStyle(status == .error ? Theme.red : Theme.textDim).fixedSize()
          }
          Text(CompactAge.text(since: thread.updated)).monospacedDigit().fixedSize()
        }
        .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        .lineLimit(1)
      }
      .padding(10)
      .frame(height: Self.height, alignment: .topLeading)
      .background(hovered ? Theme.raised : Theme.panel, in: shape)
      .overlay {
        shape.strokeBorder(
          status == .needsInput || status == .error ? Theme.amber.opacity(0.45) : (hovered ? Theme.borderStrong : Theme.border))
      }
      .contentShape(Rectangle())
    }
    .help(thread.title)
    .accessibilityLabel(
      [
        thread.title, model.agentName(thread.agent), project?.name, statusNote(status) ?? threadStatusLabel(status), activity,
        "updated \(thread.updated.formatted(.relative(presentation: .named)))",
      ].compactMap { $0 }.joined(separator: ", "))
    .buttonStyle(.plain)
    .accessibilityHint("Opens the session")
    .onHover { hovered = $0 }
    .overlay(alignment: .topTrailing) {
      Menu {
        Button("Rename…") { onRename(thread) }
        Menu("Move to") {
          ForEach(SessionOverview.columnOrder.filter { $0 != column }, id: \.self) { target in
            Button(target.title) {
              if let latest = model.threadInfo(for: thread.id) {
                model.editSidebar(in: thread.projectID) { $0.pinKanbanThread(latest, to: target) }
              }
            }
          }
        }
        if pinned {
          Button("Follow Live Status") {
            model.editSidebar(in: thread.projectID) { $0.followKanbanStatus(thread.id) }
          }
        } else {
          Button("Keep in \(column.title)") {
            if let latest = model.threadInfo(for: thread.id) {
              model.editSidebar(in: thread.projectID) { $0.pinKanbanThread(latest, to: column) }
            }
          }
        }
      } label: {
        Image(systemName: pinned ? "pin.fill" : "ellipsis")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(pinned ? Theme.accent : Theme.textMuted)
          .frame(width: 19, height: 20)
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .padding(5)
      .help(pinned ? "Pinned to \(column.title) · Session actions" : "Session actions")
      .accessibilityLabel(pinned ? "Session actions, pinned to \(column.title)" : "Session actions")
    }
  }

  /// Only what the column doesn't already say.
  private func statusNote(_ status: ThreadStatus) -> String? {
    if thread.archived { return "Archived" }
    if thread.terminalHandoff == true && status == .idle { return "Terminal UI" }
    if status == .error || status == .starting { return threadStatusLabel(status) }
    return SessionKanbanColumn.derived(for: thread, status: status) == column ? nil : threadStatusLabel(status)
  }
}

/// What a session is doing or last said. Nil until it has been opened in this run: reading every
/// transcript from disk to fill in a line would make the view slow to open.
@MainActor
private func sessionActivity(_ thread: ThreadInfo, status: ThreadStatus, model: AppModel) -> String? {
  guard let session = model.existingSession(thread.id), session.status == .needsInput || status != .needsInput
  else { return status == .needsInput ? "A subagent needs you" : nil }
  if session.status == .needsInput {
    // The request itself is read in full on its card in the chat; this only says what it is about.
    guard let tool = session.permission?.tool else { return "Waiting for your answer" }
    return CommandRequest.preview(of: tool) ?? CommandRequest.visible(tool.title)
  }
  return crossSubagentActivityLine(session)
}

// MARK: - List

private struct SessionList: View {
  @Environment(AppModel.self) private var model
  let projects: [Project]
  let filter: String
  let status: (ThreadInfo) -> ThreadStatus
  let onRename: (ThreadInfo) -> Void

  var body: some View {
    let groups = projects.map { project in
      (project: project, rows: SessionOverview.rows(
        in: project, threads: model.threads(in: project), matching: filter, status: status))
    }.filter { !$0.rows.isEmpty }
    ScrollView {
      // Lazy: every row and heading has a fixed height, and there can be hundreds.
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(groups, id: \.project.id) { group in
          HStack(spacing: 7) {
            Circle().fill(Theme.projectColor(group.project)).frame(width: 7, height: 7)
            Text(group.project.name).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            Text("\(group.rows.count)").font(Theme.ui(12)).monospacedDigit().foregroundStyle(Theme.textMuted)
            Spacer(minLength: 0)
            ChromeIconButton(symbol: "plus", help: "New chat in \(group.project.name)", size: 22, iconSize: 11) {
              model.openNewSession(in: group.project)
            }
          }
          .padding(.horizontal, 10).frame(height: 40, alignment: .center)
          .accessibilityElement(children: .contain)
          ForEach(group.rows) { SessionListRow(thread: $0, status: status($0), onRename: onRename) }
        }
        if groups.isEmpty {
          Text(filter.isEmpty ? "No sessions yet" : "No sessions match “\(filter)”")
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .frame(maxWidth: .infinity, minHeight: 120)
        }
      }
      .padding(.horizontal, 10).padding(.bottom, 16)
    }
  }
}

private struct SessionListRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let status: ThreadStatus
  let onRename: (ThreadInfo) -> Void
  @State private var hover = false

  var body: some View {
    Button { model.selection = thread.id } label: {
      HStack(spacing: 10) {
        StatusDot(status: status)
        AgentLogo(agent: thread.agent, size: 13).frame(width: 16)
        Text(thread.title)
          .font(Theme.ui(12, status == .needsInput || status == .error ? .semibold : .medium))
          .foregroundStyle(Theme.text)
          .lineLimit(1)
          .layoutPriority(1)
        Text(sessionActivity(thread, status: status, model: model) ?? "")
          .font(Theme.ui(12)).foregroundStyle(Theme.textMuted).lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        if status != .idle {
          Text(status == .needsInput ? "Needs you" : threadStatusLabel(status))
            .font(Theme.ui(11, .medium)).foregroundStyle(StatusDot.color(for: status)).fixedSize()
        }
        if let branch = thread.branch {
          Text(branch).font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 170, alignment: .trailing)
        }
        Text(CompactAge.text(since: thread.updated))
          .font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted)
          .frame(width: 34, alignment: .trailing)
      }
      .padding(.horizontal, 10).frame(height: 34)
      .background(hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .contextMenu {
      Button("Open") { model.selection = thread.id }
      Button("Rename…") { onRename(thread) }
    }
    .accessibilityHint("Opens the session in its project")
  }
}
