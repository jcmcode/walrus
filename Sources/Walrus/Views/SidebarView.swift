import AppKit
import SwiftUI
import WalrusCore

/// Subtle per-agent identity: glyph + tint (delegates to Theme tokens).
enum AgentStyle {
  static func color(_ agent: String) -> Color { Theme.agentColor(agent) }
  static func symbol(_ agent: String) -> String { Theme.agentSymbol(agent) }
}

struct SidebarView: View {
  @Environment(AppModel.self) private var model
  @State private var filter = ""
  @State private var renaming: UUID?
  @State private var renameText = ""
  @State private var pendingDelete: ThreadInfo?
  @State private var showArchived = false
  @AppStorage("sidebarAllProjects") private var allProjectsStored = false
  /// Snapshots force a mode without touching user defaults.
  var allProjectsOverride: Bool?

  init(allProjectsOverride: Bool? = nil) { self.allProjectsOverride = allProjectsOverride }
  private var allProjects: Bool {
    get { allProjectsOverride ?? allProjectsStored }
    nonmutating set { allProjectsStored = newValue }
  }
  @FocusState private var filterFocused: Bool

  private var filtering: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty }

  private func visibleThreads(_ project: Project) -> [ThreadInfo] {
    let all = model.threads(in: project)
    guard filtering else { return all }
    let q = filter.lowercased()
    return all.filter {
      $0.title.lowercased().contains(q) || $0.agent.lowercased().contains(q)
        || ($0.branch ?? "").lowercased().contains(q)
        || project.name.lowercased().contains(q)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      if !model.projects.isEmpty { ProjectSwitcher() }
      filterBar
      sectionHeader
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          if model.projects.isEmpty {
            emptyProjectsView
          } else if allProjects || filtering {
            groupedProjects  // a filter searches every project
          } else if let project = model.activeProject {
            activeProjectThreads(project)
          }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
      }
      .onDeleteCommand {
        if let t = model.selectedThread { pendingDelete = t }
      }
      .dropDestination(for: URL.self) { urls, _ in
        for u in urls where u.hasDirectoryPath { model.addProject(path: u.path) }
        return true
      }

      if !model.projects.isEmpty {
        Hairline()
        // Terminals and notes stay in view below the (scrolling) thread list.
        ScrollView {
          ScratchSidebarSection()
            .padding(.horizontal, 8).padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 190)
        .fixedSize(horizontal: false, vertical: true)
      }
      Hairline()
      UsagePanel()
    }
    .themedSurface(.sidebar)
    .onChange(of: model.filterFocusTick) { _, _ in filterFocused = true }
    .confirmationDialog(
      "Delete “\(pendingDelete?.title ?? "")”?",
      isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
      titleVisibility: .visible
    ) {
      Button("Delete Thread", role: .destructive) {
        if let t = pendingDelete { model.deleteThread(t) }
        pendingDelete = nil
      }
      if pendingDelete?.archived == false {
        Button("Archive Instead") {
          if let t = pendingDelete { model.archiveThread(t) }
          pendingDelete = nil
        }
      }
      Button("Cancel", role: .cancel) { pendingDelete = nil }
    } message: {
      if let t = pendingDelete, t.isWorktree, !t.isSubagent {
        Text(
          "This removes the transcript, its terminal sessions and its worktree. "
            + "The branch\(t.branch.map { " “\($0)”" } ?? "") is kept. "
            + "Any uncommitted changes are first saved to a new walrus-wt-delete branch.")
      } else {
        Text("This removes the transcript and its terminal sessions.")
      }
    }
  }

  /// Default view: only the active project's threads (the switcher above is the header).
  @ViewBuilder private func activeProjectThreads(_ project: Project) -> some View {
    let threads = visibleThreads(project)
    if threads.isEmpty {
      if filtering {
        Text("No matching threads in \(project.name)")
          .font(Theme.ui(11.5)).foregroundStyle(Theme.textFaint)
          .padding(.horizontal, 10).padding(.vertical, 8)
      } else {
        newThreadButton(project).padding(.top, 2)
      }
    } else {
      threadRows(threads)
    }
    let archived = model.archivedThreads.filter { $0.projectID == project.id }
    if !filtering && !archived.isEmpty {
      archivedSection(archived).padding(.top, 12)
    }
  }

  /// "All projects": every project with its threads, grouped (the pre-spaces sidebar).
  @ViewBuilder private var groupedProjects: some View {
    ForEach(model.projects) { project in
      let threads = visibleThreads(project)
      let expanded = filtering || !model.collapsedProjects.contains(project.id)
      if !filtering || !threads.isEmpty {
        ProjectHeader(
          project: project,
          threadCount: threads.count,
          expanded: expanded,
          active: project.id == model.activeProjectID,
          toggle: {
            withAnimation(Theme.snappy) {
              model.setCollapsed(project, expanded)
            }
          }
        )
        .padding(.top, 6)

        if expanded {
          if threads.isEmpty {
            newThreadButton(project)
          } else {
            threadRows(threads)
          }
        }
      }
    }
    if !filtering && !model.archivedThreads.isEmpty {
      archivedSection(model.archivedThreads).padding(.top, 12)
    }
  }

  private func newThreadButton(_ project: Project) -> some View {
    Button {
      model.newThreadProject = project  // creating the thread switches project
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "plus").font(.system(size: 9.5))
        Text("New thread").font(Theme.ui(11.5))
      }
      .foregroundStyle(Theme.textFaint)
      .padding(.horizontal, 14).padding(.vertical, 5)
    }
    .buttonStyle(.plain)
  }

  private func threadRows(_ threads: [ThreadInfo]) -> some View {
    ForEach(threads) { thread in
      ThreadRow(
        thread: thread,
        selected: model.selection == thread.id,
        isRenaming: renaming == thread.id,
        text: $renameText,
        select: { model.selection = thread.id },
        commit: { commitRename(thread) },
        cancel: { renaming = nil },
        beginRename: { beginRename(thread) }
      )
      .contextMenu { threadMenu(thread) }
    }
  }

  private var filterBar: some View {
    HStack(spacing: 6) {
      Image(systemName: "line.3.horizontal.decrease")
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.textMuted)
      TextField("Filter threads", text: $filter)
        .textFieldStyle(.plain)
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.text)
        .focused($filterFocused)
        .onKeyPress(.escape) {
          filter = ""
          filterFocused = false
          return .handled
        }
      if filtering {
        Button { filter = "" } label: {
          Image(systemName: "xmark")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
      } else if !filterFocused {
        KeyHint("⌘F")
      }
    }
    .padding(.horizontal, 7)
    .frame(height: 24)
    .themedSurface(.field, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radiusSmall)
        .stroke(filterFocused ? Theme.accent.opacity(0.6) : Theme.border, lineWidth: 1)
    )
    .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 4)
  }

  private var sectionHeader: some View {
    HStack(spacing: 4) {
      Text(allProjects ? "ALL PROJECTS" : "THREADS")
        .font(Theme.mono(9.5, .medium))
        .tracking(0.6)
        .foregroundStyle(Theme.textFaint)
      Spacer()
      ChromeIconButton(
        symbol: "square.stack", help: allProjects ? "Show only this project" : "Show all projects",
        active: allProjects, size: 20, iconSize: 10.5
      ) {
        withAnimation(Theme.snappy) { allProjects.toggle() }
      }
      .disabled(model.projects.isEmpty)
      ChromeIconButton(symbol: "plus", help: "New thread (⌘N)", size: 20, iconSize: 10.5) {
        model.newThreadProject = model.newThreadTarget
      }
      .disabled(model.projects.isEmpty)
      ChromeIconButton(symbol: "folder.badge.plus", help: "Add project (⌘O)", size: 20, iconSize: 10.5) {
        ProjectPicker.present(model)
      }
    }
    .padding(.leading, 14).padding(.trailing, 8)
    .frame(height: 24)
  }

  private var emptyProjectsView: some View {
    VStack(spacing: 10) {
      Image(systemName: "folder.badge.plus")
        .font(.system(size: 22, weight: .light))
        .foregroundStyle(Theme.textFaint)
      Text("No projects yet")
        .font(Theme.ui(12, .medium))
        .foregroundStyle(Theme.textMuted)
      Text("Drop a folder here or add one")
        .font(Theme.ui(11))
        .foregroundStyle(Theme.textFaint)
      Button { ProjectPicker.present(model) } label: {
        Text("Add Project…")
          .font(Theme.ui(11.5, .medium))
          .foregroundStyle(Theme.onAccent)
          .padding(.horizontal, 10).padding(.vertical, 5)
          .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
      }
      .buttonStyle(.plain)
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 48)
  }

  private func archivedSection(_ archived: [ThreadInfo]) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Button {
        withAnimation(Theme.snappy) { showArchived.toggle() }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(showArchived ? 90 : 0))
            .frame(width: 10)
          Image(systemName: "archivebox")
            .font(.system(size: 10))
            .foregroundStyle(Theme.textMuted)
          Text("Archived")
            .font(Theme.ui(11, .medium))
            .foregroundStyle(Theme.textMuted)
          Text("\(archived.count)")
            .font(Theme.mono(10))
            .foregroundStyle(Theme.textFaint)
          Spacer()
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if showArchived {
        ForEach(archived) { thread in
          HStack(spacing: 7) {
            AgentLogo(agent: thread.agent, size: 10)
              .opacity(0.6)
              .frame(width: 12)
            Text(thread.title)
              .font(Theme.ui(11.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
            Spacer(minLength: 4)
            Button("Restore") { model.unarchiveThread(thread) }
              .font(Theme.ui(10.5, .medium))
              .foregroundStyle(Theme.accent)
              .buttonStyle(.plain)
          }
          .padding(.horizontal, 8).padding(.vertical, 4)
          .background(
            model.selection == thread.id ? Theme.selected.opacity(0.7) : .clear,
            in: RoundedRectangle(cornerRadius: Theme.radius)
          )
          .contentShape(Rectangle())
          .onTapGesture { model.selection = thread.id }
          .contextMenu {
            Button("Restore Thread") { model.unarchiveThread(thread) }
            Button("Delete Thread…", role: .destructive) { pendingDelete = thread }
          }
        }
      }
    }
  }

  private func beginRename(_ thread: ThreadInfo) {
    renameText = thread.title
    renaming = thread.id
  }

  private func commitRename(_ thread: ThreadInfo) {
    let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty, t != thread.title { model.renameThread(thread, to: t) }
    renaming = nil
  }

  @ViewBuilder
  private func threadMenu(_ thread: ThreadInfo) -> some View {
    SessionSplitMenu(thread: thread)
    Button("Rename…") { beginRename(thread) }
    if let project = model.project(for: thread) {
      Button("New Thread in Same Folder") {
        model.createThread(
          in: project, agent: thread.agent, cwd: thread.cwd, branch: thread.branch,
          isWorktree: thread.isWorktree)
      }
    }
    Button("Open Terminal") {
      model.selection = thread.id
      model.showTerminal = true
    }
    Button("Copy Directory Path") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(thread.cwd, forType: .string)
    }
    Button("Reveal in Finder") {
      NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.cwd)
    }
    Divider()
    if thread.archived {
      Button("Restore") { model.unarchiveThread(thread) }
    } else {
      Button("Archive") { model.archiveThread(thread) }
    }
    Button("Delete Thread…", role: .destructive) { pendingDelete = thread }
  }
}

private struct ThreadDropZone: View {
  @Environment(AppModel.self) private var model
  let target: ThreadInfo
  let after: Bool
  @State private var targeted = false

  var body: some View {
    Color.clear
      .contentShape(Rectangle())
      .overlay(alignment: after ? .bottom : .top) {
        if targeted { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      .dropDestination(for: SessionDrag.self) { sessions, _ in
        guard sessions.count == 1, let source = sessions.first,
          let index = model.projects.firstIndex(where: { $0.id == target.projectID }),
          model.projects[index].moveThread(
            source.id, relativeTo: target.id, after: after, threads: model.threads)
        else { return false }
        model.persist()
        return true
      } isTargeted: { targeted = $0 }
  }
}

struct ProjectHeader: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let threadCount: Int
  let expanded: Bool
  var active = false
  let toggle: () -> Void
  @State private var hover = false

  var body: some View {
    HStack(spacing: 5) {
      Button(action: toggle) {
        HStack(spacing: 5) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: 10)
          Circle().fill(Theme.projectColor(project)).frame(width: 6, height: 6)
          Text(project.name)
            .font(Theme.ui(11.5, .semibold))
            .foregroundStyle(active ? Theme.text : Theme.textDim)
            .truncationMode(.middle)
            .lineLimit(1)
          if !expanded && threadCount > 0 {
            Text("\(threadCount)")
              .font(Theme.mono(9.5))
              .foregroundStyle(Theme.textMuted)
              .padding(.horizontal, 4).padding(.vertical, 0.5)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Spacer(minLength: 4)

      GitHubSidebarBadge(project: project)

      Button {
        model.switchProject(project.id)
        model.newThreadProject = project
      } label: {
        Image(systemName: "plus")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(hover ? Theme.text : Theme.textMuted)
          .frame(width: 20, height: 20)
          .background(hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      }
      .buttonStyle(.plain)
      .help("New thread in \(project.name)")
    }
    .padding(.horizontal, 6).padding(.vertical, 3)
    .onHover { hover = $0 }
    .contextMenu { ProjectContextMenu(project: project) }
  }
}

struct ThreadRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var selected = false
  var isRenaming = false
  @Binding var text: String
  var select: () -> Void = {}
  var commit: () -> Void = {}
  var cancel: () -> Void = {}
  var beginRename: () -> Void = {}
  @FocusState private var fieldFocused: Bool
  @State private var hover = false

  var body: some View {
    let status = model.status(of: thread)
    let compact = Theme.compact
    HStack(spacing: 8) {
      StatusDot(status: status)
      VStack(alignment: .leading, spacing: compact ? 1 : 2) {
        if isRenaming {
          TextField("Title", text: $text)
            .textFieldStyle(.plain)
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner(4)).stroke(Theme.accent, lineWidth: 1))
            .focused($fieldFocused)
            .onSubmit(commit)
            .onChange(of: fieldFocused) { wasFocused, nowFocused in
              if wasFocused && !nowFocused { commit() }
            }
            .onKeyPress(.escape) {
              cancel()
              return .handled
            }
            .onAppear { fieldFocused = true }
        } else {
          HStack(spacing: 4) {
            Text(thread.title)
              .font(Theme.ui(12, selected ? .medium : .regular))
              .foregroundStyle(selected ? Theme.text : Theme.textDim)
              .lineLimit(1)
            Spacer(minLength: 4)
            Text(thread.updated, format: .relative(presentation: .named, unitsStyle: .narrow))
              .font(Theme.mono(9.5))
              .foregroundStyle(Theme.textFaint)
          }
        }
        HStack(spacing: 4) {
          AgentLogo(agent: thread.agent, size: 9)
          Text(model.config.agent(thread.agent)?.name ?? thread.agent)
            .font(Theme.ui(10.5))
            .foregroundStyle(Theme.textMuted)
          if let ref = thread.linkedItem {
            GitHubRefChip(ref: ref)
          }
          if let b = thread.branch {
            Text("·").foregroundStyle(Theme.textFaint)
            Image(systemName: "arrow.triangle.branch")
              .font(.system(size: 8.5))
              .foregroundStyle(Theme.textFaint)
            Text(b)
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.leading, 8).padding(.trailing, 8)
    .padding(.vertical, compact ? 3 : 5)
    .background(
      selected ? Theme.selected : (hover ? Theme.raised.opacity(0.6) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
    )
    .overlay(alignment: .leading) {
      if selected {
        Rectangle()
          .fill(Theme.accent)
          .frame(width: 2, height: compact ? 14 : 18)
      }
    }
    .overlay {
      if !isRenaming {
        VStack(spacing: 0) {
          ThreadDropZone(target: thread, after: false)
          ThreadDropZone(target: thread, after: true)
        }
        .accessibilityHidden(true)
      }
    }
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(count: 2, perform: beginRename)
    .onTapGesture(perform: select)
    .sessionDragSource(thread, enabled: !isRenaming)
  }
}

struct StatusDot: View {
  let status: ThreadStatus
  @State private var pulse = false

  private var isAnimated: Bool { status == .working || status == .needsInput }

  var body: some View {
    ZStack {
      if isAnimated {
        Circle()
          .fill(color.opacity(pulse ? 0.08 : 0.35))
          .frame(width: pulse ? 14 : 9, height: pulse ? 14 : 9)
          .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: pulse)
      }
      Circle()
        .fill(color)
        .frame(width: 7, height: 7)
        .opacity(status == .idle ? 0.35 : 1)
    }
    .frame(width: 12, height: 12)
    .onAppear {
      if isAnimated { pulse = true }
    }
    .onChange(of: isAnimated) { _, animated in
      pulse = false
      if animated {
        DispatchQueue.main.async { pulse = true }
      }
    }
    .help(status.rawValue)
  }

  private var color: Color {
    switch status {
    case .idle: Theme.textMuted
    case .starting: Theme.textDim
    case .working: Theme.blue
    case .needsInput: Theme.amber
    case .error: Theme.red
    }
  }
}
