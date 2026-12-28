import AppKit
import SwiftUI
import WalrusCore

struct SidebarView: View {
  @Environment(AppModel.self) private var model
  @State private var filter = ""
  @State private var filterShown = false
  @State private var focusNewFilter = false
  private var showsFilter: Bool { filterShown || filtering }
  @State private var renaming: UUID?
  @State private var renameText = ""
  /// One dialog serves both deletions: of two chained on a view, SwiftUI presents only one.
  private enum DeleteRequest {
    case thread(ThreadInfo)
    /// IDs, not records: re-read on draw and delete.
    case archived([UUID])
  }
  @State private var pendingDelete: DeleteRequest?
  /// Pre-fetched before opening (an open dialog won't redraw its message); nil if the check failed.
  @State private var unmergedWork: [UnmergedSubagentWork]? = []
  @State private var deleteCheck: Task<Void, Never>?
  @State private var hover = SidebarHighlight()
  @State private var press = SidebarHighlight()
  @State private var drag = DragPreview<SidebarPlacement>()
  @State private var newGroupButtonID = UUID()
  private var targetingNewGroup: Bool { drag.target?.id == newGroupButtonID }
  @Namespace private var selectionNS
  @AppStorage("sidebarAllProjects") private var allProjectsStored = false
  /// Snapshots force a mode without touching user defaults.
  var allProjectsOverride: Bool?
  var worktreePreview: [WorktreeSummary]?

  init(allProjectsOverride: Bool? = nil, initialFilter: String = "") {
    self.allProjectsOverride = allProjectsOverride
    _filter = State(initialValue: initialFilter)  // snapshots only
  }
  private var threadList: Bool { model.showsThreadList }
  private var allProjects: Bool {
    get { allProjectsOverride ?? allProjectsStored }
    nonmutating set { allProjectsStored = newValue }
  }
  @FocusState private var filterFocused: Bool

  private var filtering: Bool { !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    HStack(spacing: 0) {
      if model.showingCode {
        SideToolStrip()
        Hairline(vertical: true)
      }
      VStack(spacing: 0) {
        switch model.columnTool {
        case .files: CheckoutFilesList()
        case .sourceControl: SourceControlTool()
        case .chats:
          if !model.projects.isEmpty { SidebarModeSwitch() }
          chats
        }
        // Source Control needs the height for its changes and graph.
        if model.columnTool != .sourceControl {
          Hairline()
          // Keep account usage out of sidebar snapshots.
          UsagePanel(overrideSnapshots: Snapshots.requested == nil ? nil : [])
        }
      }
    }
    .themedSurface(.sidebar)
    .onDisappear { drag.clear() }
    .onChange(of: model.threadDeleteRequest, initial: true) { _, id in
      guard let id else { return }
      model.threadDeleteRequest = nil
      // `RootView` asks too, but may only hear of the request after it has been taken here.
      model.showChats()
      if let thread = model.threadInfo(for: id) { requestDelete(.thread(thread)) }
    }
    .confirmationDialog(
      deleteTitle,
      isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
      titleVisibility: .visible
    ) {
      switch pendingDelete {
      case .thread(let thread):
        Button("Delete Thread", role: .destructive) {
          model.deleteThread(thread)
          pendingDelete = nil
        }
        if !thread.archived {
          Button(model.archiveTitle(for: thread, verb: "Archive Instead")) {
            model.archiveThread(thread)
            pendingDelete = nil
          }
        }
      case .archived(let ids):
        Button("Delete All Archived", role: .destructive) {
          model.deleteArchivedThreads(ids)
          pendingDelete = nil
        }
      case nil: EmptyView()
      }
      Button("Cancel", role: .cancel) { pendingDelete = nil }
    } message: {
      switch pendingDelete {
      case .thread(let thread): Text(threadDeleteMessage(thread) + unmergedWarning)
      case .archived(let ids):
        let archived = ArchivedThreads.stillDeletable(ids, in: model.threads)
        Text(
          ThreadDeletion(deletingThreads: archived.map(\.id), from: model.threads, projects: model.projects)
            .bulkMessage(count: archived.count, missingWorktrees: model.missingWorktrees)
            + model.deviceDeletionNote(for: ThreadDeletion(
              deletingThreads: archived.map(\.id), from: model.threads, projects: model.projects).threads)
            + unmergedWarning)
      case nil: EmptyView()
      }
    }
  }

  private var chats: some View {
    VStack(spacing: 0) {
      if !model.projects.isEmpty && !threadList { ProjectSwitcher() }
      newChatButton
      sectionHeader
      if showsFilter { filterBar }
      ScrollView {
        // Eager on purpose: LazyVStack re-enqueues item-phase updates that re-lay out the
        // window, pinning the main thread while sessions work.
        VStack(alignment: .leading, spacing: 2) {
          if model.projects.isEmpty {
            emptyProjectsView
          } else if threadList {
            recentThreads
          } else if allProjects || filtering {
            groupedProjects  // a filter searches every project
          } else if let project = model.activeProject {
            activeProjectThreads(project)
          }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
        // The illustration occupies spare space below the list, even as rows scroll past.
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.palette.artwork == nil ? .clear : Theme.sidebar)
      }
      .background {
        if let motif = Theme.palette.artwork {
          SidebarArtwork(motif: motif, palette: Theme.palette, accent: Theme.accent)
        }
      }
      .background(
        SidebarPointerObserver(
          onPressStart: { press.set(hover.id) },
          onPressEnd: { press.set(nil) }
        )
      )
      .onDeleteCommand {
        if let t = model.selectedThread { requestDelete(.thread(t)) }
      }
      .dropDestination(for: URL.self) { urls, _ in
        for u in urls where u.hasDirectoryPath { model.addProject(path: u.path) }
        return true
      }

      if !model.projects.isEmpty {
        Hairline()
        ScrollView {
          ScratchSidebarSection()
            .padding(.horizontal, 8).padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 190)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .onChange(of: model.sidebarFilterRequested, initial: true) { _, requested in
      if requested {
        openFilter()
        model.sidebarFilterRequested = false
      }
    }
    // Wait for the list to mount before handing the keyboard to its inline editor.
    .onChange(of: model.threadRenameRequest, initial: true) { _, id in
      guard let id else { return }
      model.threadRenameRequest = nil
      guard let thread = model.threadInfo(for: id), !thread.archived else { return }
      revealForRename(thread)
      beginRename(thread)
    }
  }

  private func requestDelete(_ request: DeleteRequest) {
    let ids = switch request {
    case .thread(let thread): [thread.id]
    case .archived(let ids): ids
    }
    deleteCheck?.cancel()
    deleteCheck = Task {
      let work = await model.unmergedSubagentWork(deleting: ids)
      guard !Task.isCancelled else { return }
      unmergedWork = work
      pendingDelete = request
    }
  }

  private var unmergedWarning: String { UnmergedSubagentWork.warning(unmergedWork).map { "\n\n" + $0 } ?? "" }

  private var deleteTitle: String {
    switch pendingDelete {
    case .thread(let thread): return "Delete “\(thread.title)”?"
    case .archived(let ids): return archivedDeleteTitle(ArchivedThreads.stillDeletable(ids, in: model.threads))
    case nil: return ""
    }
  }

  private func threadDeleteMessage(_ t: ThreadInfo) -> String {
    // Must match AppModel.deleteThreads; skip worktrees already removed from disk.
    let deletion = ThreadDeletion(deletingThread: t.id, from: model.threads, projects: model.projects)
    let all = deletion.worktrees().filter { !model.isRemote($0) }
    let targets = all.filter { !model.missingWorktrees.contains($0.id) }
    let there = model.deviceDeletionNote(for: deletion.threads)
    guard !targets.isEmpty else {
      return "This removes the transcript and its terminal sessions."
        + (all.contains(where: \.isSubagent) ? " " + ThreadDeletion.subagentBranchNote : "") + there
    }
    let own = targets.first { $0.id == t.id }
    let subagentCount = targets.filter(\.isSubagent).count
    let ownText =
      own.map { o in
        o.isSubagent
          ? "Uncommitted work in its worktree is saved to a walrus-wt-delete branch; its branch is deleted unless it has unmerged work. "
          : "The branch\(o.branch.map { " “\($0)”" } ?? "") is kept. Staged changes, working edits and untracked "
            + "files are saved to a walrus-wt-delete branch. "
      } ?? ""
    let childText =
      own?.isSubagent == true || subagentCount == 0
        ? ""
        : "\(subagentCount) subagent worktree\(subagentCount == 1 ? "" : "s") \(subagentCount == 1 ? "is" : "are") "
          + "removed too: uncommitted work is saved to a walrus-wt-delete branch, and a subagent’s branch is deleted unless it has unmerged work. "
    return "This removes the transcript, its terminal sessions and \(targets.count == 1 ? "its worktree" : "\(targets.count) worktrees"). "
      + ownText + childText + "Ignored untracked files are deleted with a removed worktree." + there
  }

  /// Names the project when the list holds only one, so the scope of "all" is never a guess.
  private func archivedDeleteTitle(_ archived: [ThreadInfo]) -> String {
    let noun = archived.count == 1 ? "1 archived thread" : "all \(archived.count) archived threads"
    let owners = Set(archived.map(\.projectID))
    if model.projects.count > 1, owners.count == 1, let name = model.projects.first(where: { owners.contains($0.id) })?.name {
      return "Delete \(noun) in “\(name)”?"
    }
    return "Delete \(noun)?"
  }

  @ViewBuilder private var recentThreads: some View {
    let threads = ThreadList.recent(model.threads, projects: model.projects, matching: filter)
    let archived = filtering ? ArchivedThreads.matching(model.archivedThreads, filter: filter, projects: model.projects) : []
    ForEach(threads) { thread in
      threadRow(thread, project: model.projects.count > 1 ? model.project(for: thread) : nil)
    }
    if threads.isEmpty && archived.isEmpty {
      Text(filtering ? "No threads match “\(filter)”" : "No open threads")
        .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 6).padding(.vertical, 5)
    }
    if !archived.isEmpty {
      archivedSearchSection(archived, namesProjects: true).padding(.top, threads.isEmpty ? 0 : 10)
    }
  }

  @ViewBuilder private func activeProjectThreads(_ project: Project) -> some View {
    let threads = model.threads(in: project)
    RambleSidebarSection(project: project)
    sectionRows(project.sidebarSections(ordered: threads, matching: ""), in: project)
    if threads.isEmpty {
      Text("No chats in \(project.name) yet")
        .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 6).padding(.vertical, 5)
    }
    projectArchive(project, archived: archivedThreads(in: project))
  }

  private func archivedThreads(in project: Project) -> [ThreadInfo] {
    let own = model.archivedThreads.filter { $0.projectID == project.id }
    return filtering ? ArchivedThreads.matching(own, filter: filter, projects: [project]) : own
  }

  /// The row of icons under a project's chats. A filter lists archived matches in place instead.
  @ViewBuilder private func projectArchive(_ project: Project, archived: [ThreadInfo]) -> some View {
    if filtering {
      if !archived.isEmpty { archivedSearchSection(archived, namesProjects: false).padding(.top, 10) }
    } else {
      // No spacing, so an empty Worktrees slot leaves no gap; the buttons pad themselves.
      HStack(spacing: 0) {
        if !project.isRemote { WorktreeSection(project: project, preview: worktreePreview) }
        if !archived.isEmpty {
          ArchivedTool(
            project: project, threads: archived,
            select: { model.selection = $0.id },
            delete: { requestDelete(.thread($0)) },
            deleteAll: { requestDelete(.archived(archived.map(\.id))) })
        }
        if !project.isRemote {
          MCPServerSection(project: project)
          SkillSection(project: project)
        }
        Spacer(minLength: 0)
      }
      .padding(.top, 8)
      .id(project.id)
    }
  }

  @ViewBuilder private var groupedProjects: some View {
    ForEach(model.projects) { project in
      let expanded = filtering || !model.collapsedProjects.contains(project.id)
      let threads = model.threads(in: project)
      let sections = expanded ? project.sidebarSections(ordered: threads, matching: filter) : []
      let count = filtering ? sections.reduce(0) { $0 + $1.threads.count } : threads.count
      let archived = expanded ? archivedThreads(in: project) : []
      if !filtering || !sections.isEmpty || !archived.isEmpty {
        ProjectHeader(
          project: project,
          threadCount: count,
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
          if !filtering { RambleSidebarSection(project: project) }
          sectionRows(sections, in: project)
            .padding(.leading, project.threadGroups?.isEmpty == false ? 8 : 0)
          if count == 0 && !filtering { newThreadButton(project) }
          projectArchive(project, archived: archived)
            .padding(.leading, 8)
        }
      }
    }
  }

  @ViewBuilder private func sectionRows(_ sections: [SidebarThreadSection], in project: Project) -> some View {
    ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
      if let group = section.group {
        ThreadGroupBubble(project: project, group: group, count: section.threads.count,
          filtering: filtering, previousSection: index > 0 ? sections[index - 1].id : nil,
          nextSection: index + 1 < sections.count ? sections[index + 1].id : nil, onDragStart: drag.trackDrag) {
          ForEach(section.threads) { thread in
            threadRow(thread)
              .background {
                // Only measure while dragging; otherwise every layout pass republishes member frames.
                if drag.active {
                  GeometryReader { proxy in
                    Color.clear.preference(key: SidebarMemberFrames.self,
                      value: [thread.id: proxy.frame(in: .named(group.id))])
                  }
                }
              }
          }
        }
        .modifier(SidebarDropTarget(projectID: project.id, section: section, drag: drag))
        .padding(.vertical, 2)
      } else if let thread = section.threads.first {
        threadRow(thread, pinned: project.isPinned(thread.id))
          .modifier(SidebarDropTarget(projectID: project.id, section: section, drag: drag))
      }
    }
  }

  private func newThreadButton(_ project: Project) -> some View {
    Button {
      model.newThreadProject = project  // creating the thread switches project
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "plus").font(.system(size: 9.5))
        Text(model.config.unifiedByDefault ? "New chat" : "New agent session").font(Theme.ui(11.5))
      }
      .foregroundStyle(Theme.textFaint)
      .padding(.horizontal, 14).padding(.vertical, 5)
    }
    .buttonStyle(.plain)
    .contextMenu { NewSessionMenuItems(project: project) }
  }

  private func threadRow(_ thread: ThreadInfo, pinned: Bool = false, project: Project? = nil) -> some View {
    ThreadRow(
      thread: thread,
      hover: hover,
      press: press,
      selectionNS: selectionNS,
      pinned: pinned,
      project: project,
      isRenaming: renaming == thread.id,
      text: $renameText,
      // A row can still be dragged to a pane; there are no groups here to drop it in.
      onDragStart: threadList ? {} : drag.trackDrag,
      onHoverChanged: rowHover(thread),
      select: { model.selection = thread.id },
      commit: { commitRename(thread) },
      cancel: { renaming = nil },
      beginRename: { beginRename(thread) }
    )
    .contextMenu {
      ThreadRowMenu(thread: thread, rename: { beginRename(thread) }, delete: { requestDelete(.thread(thread)) })
    }
  }

  private var newChatButton: some View {
    let unified = model.config.unifiedByDefault
    return NewChatRow(title: unified ? "New Chat" : "New Agent Session", key: "⌘N") {
      model.newThreadProject = model.newThreadTarget
    }
    .disabled(model.projects.isEmpty)
    .contextMenu { if let project = model.newThreadTarget { NewSessionMenuItems(project: project) } }
    .padding(.horizontal, 8).padding(.top, 6)
  }

  private var filterBar: some View {
    FilterBar(style: .sidebar, focused: filterFocused, clear: closeFilter) {
      TextField("Filter chats", text: $filter)
        .focused($filterFocused)
        .onKeyPress(.escape) {
          closeFilter()
          return .handled
        }
    }
    .padding(.horizontal, 8).padding(.bottom, 4)
    // Focus on first open only; re-showing the sidebar must not steal focus from a chat.
    .onAppear {
      guard focusNewFilter else { return }
      focusNewFilter = false
      if Snapshots.requested == nil { filterFocused = true }
    }
    .onChange(of: filterFocused) { was, now in
      if was && !now && !filtering { filterShown = false }
    }
  }

  private func openFilter() {
    if showsFilter { filterFocused = true } else { focusNewFilter = true }
    filterShown = true
  }

  private func closeFilter() {
    filter = ""
    filterFocused = false
    filterShown = false
  }

  private var sectionHeader: some View {
    HStack(spacing: 2) {
      SectionLabel(threadList ? "Open threads" : allProjects ? "All projects" : "Chats")
      Spacer(minLength: 0)
      if drag.active && !drag.movesGroup && !threadList {
        Text("New Group")
          .fixedSize()
          .font(Theme.ui(11, .medium))
          .foregroundStyle(targetingNewGroup ? Theme.accent : Theme.textDim)
          .padding(.horizontal, 8).frame(height: 20)
          .background(targetingNewGroup ? Theme.selected : Theme.raised, in: Capsule())
          .overlay { Capsule().strokeBorder(targetingNewGroup ? Theme.accent : Theme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 2])) }
      } else {
        ChromeIconButton(
          symbol: "magnifyingglass", help: "Filter chats in every project (⇧⌘F)", active: showsFilter, size: 22, iconSize: 11
        ) {
          if showsFilter { closeFilter() } else { openFilter() }
        }
        .accessibilityLabel("Filter chats")
        .disabled(model.projects.isEmpty)
        Menu {
          if !threadList {
            Button("New Group…") {
              if let project = model.newThreadTarget {
                model.threadGroupEditor = ThreadGroupEditRequest(projectID: project.id)
              }
            }
            .disabled(model.projects.isEmpty)
            Toggle("Show All Projects", isOn: Binding(
              get: { allProjects }, set: { on in withAnimation(Theme.snappy) { allProjects = on } }))
              .disabled(model.projects.isEmpty)
            Divider()
          }
          Button("Add Project…") { ProjectPicker.present(model) }
          if model.config.remoteDevicesEnabled {
            Button("Add Remote Project…") { model.showAddRemoteProject = true }
          }
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textDim)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(threadList ? "Add project" : "New group, all projects, add project")
        .accessibilityLabel("Chat list options")
      }
    }
    .padding(.leading, 14).padding(.trailing, 8)
    .frame(height: 30)
    .contentShape(Rectangle())
    // The whole header takes the drop and is always mounted, so nothing is registered mid-drag.
    .dropDestination(for: SessionDrag.self) { sessions, _ in
      guard !threadList, sessions.count == 1, let source = sessions.first else { return false }
      drag.clear()
      return model.beginGroup(dragging: source.id)
    } isTargeted: { inside in
      if inside && !threadList { drag.show(.newGroup, on: newGroupButtonID) } else { drag.exit(newGroupButtonID) }
    }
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
      if model.config.remoteDevicesEnabled {
        Button { model.showAddRemoteProject = true } label: {
          Text("Add Remote Project…")
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(Theme.textDim)
        }
        .buttonStyle(.plain)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 48)
  }

  /// Archived matches listed in place while filtering. Rows name their project only where the list mixes them.
  private func archivedSearchSection(_ archived: [ThreadInfo], namesProjects: Bool) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 5) {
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
      ForEach(archived) { thread in
        ArchivedThreadRow(
          thread: thread,
          hover: hover,
          press: press,
          selectionNS: selectionNS,
          project: namesProjects && model.projects.count > 1 ? model.project(for: thread) : nil,
          onHoverChanged: rowHover(thread),
          select: { model.selection = thread.id },
          restore: { model.unarchiveThread(thread) },
          delete: { requestDelete(.thread(thread)) }
        )
        .contextMenu {
          ArchivedThreadMenu(thread: thread, delete: { requestDelete(.thread(thread)) })
        }
      }
    }
  }

  private func rowHover(_ thread: ThreadInfo) -> (Bool) -> Void {
    { inside in
      hover.enter(thread.id, inside: inside)
      if inside { model.preloadSession(for: thread) } else { model.cancelSessionPreload(for: thread.id) }
    }
  }

  /// Ensure the row is mounted before inline rename by clearing the filter and expanding its container.
  private func revealForRename(_ thread: ThreadInfo) {
    filter = ""
    guard !threadList else { return }
    if let project = model.project(for: thread), model.collapsedProjects.contains(project.id) {
      model.setCollapsed(project, false)
    }
    if let group = model.project(for: thread)?.group(containing: thread.id), group.collapsed {
      model.editSidebar(in: thread.projectID) { $0.setThreadGroupCollapsed(group.id, false) }
    }
  }

  private func beginRename(_ thread: ThreadInfo) {
    renameText = thread.title
    renaming = thread.id
  }

  private func commitRename(_ thread: ThreadInfo) {
    let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty, t != thread.title { model.updateThread(thread.id) { $0.title = t } }
    renaming = nil
  }
}

/// Separate view so SwiftUI only evaluates the menu when opened (see `ThreadRowMenu`).
private struct ArchivedThreadMenu: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let delete: () -> Void

  var body: some View {
    Button("Restore") { model.unarchiveThread(thread) }
    WorktreeMenuItems(thread: thread)
    if let branch = thread.branch {
      Button("Copy Branch Name") { NSPasteboard.copyText(branch) }
    }
    Button("Copy Directory Path") { NSPasteboard.copyText(model.folder(of: thread)) }
    if !model.isRemote(thread) {
      Button("Reveal in Finder") {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.cwd)
      }
      if model.hasExternalEditor {
        Button("Open in External Editor") { model.openFolderInExternalEditor(thread.cwd) }
      }
    }
    TranscriptExportMenuItems(thread: thread)
    Divider()
    Button("Delete Thread…", role: .destructive, action: delete)
  }
}

/// Separate view so SwiftUI only evaluates the menu when opened; inline, wording the Archive
/// button resolved every thread's folder on disk (~300 ms/pass at 512 threads).
private struct ThreadRowMenu: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let rename: () -> Void
  let delete: () -> Void

  var body: some View {
    SessionSplitMenu(thread: thread)
    Button("Rename…", action: rename)
    if let project = model.project(for: thread) {
      let pinned = project.isPinned(thread.id)
      // Archived threads keep their pin for restore, so don't toggle it here.
      if !thread.archived {
        Button(pinned ? "Unpin" : "Pin") {
          withAnimation(Theme.snappy) { model.setPinned(thread, !pinned) }
        }
      }
      Menu("Move to Group") {
        let current = project.group(containing: thread.id)?.id
        ForEach(project.threadGroups ?? []) { group in
          Button(group.name) {
            model.moveThread(thread.id, toGroup: group.id, in: project.id)
          }
          .disabled(current == group.id)
        }
        if current != nil {
          Button("Remove from Group") {
            model.moveThread(thread.id, toGroup: nil, in: project.id)
          }
        }
        if project.threadGroups?.isEmpty == false { Divider() }
        Button("New Group…") {
          model.threadGroupEditor = ThreadGroupEditRequest(projectID: project.id, initialThreads: [thread.id])
        }
      }
      if model.canHandOff(thread) {
        Button("Hand Off to Agent…") { model.openHandoff(thread) }
      }
      // A chat on a device can't be handed off, but can still change agents.
      if model.offersAgentSwitching(thread), model.canHandOff(thread) || model.isRemote(thread) {
        Button("Switch Agent…") { model.openAgentSwitch(thread) }
          .disabled(!model.canSwitchAgent(thread))
      }
      if !thread.isSubagent && !thread.isHidden {
        Toggle("Unified Chat", isOn: Binding(get: { model.isUnified(thread) }, set: { model.setUnified(thread, $0) }))
      }
      if thread.isWorktree {
        Button("Merge Branch into Base…") { model.reviewMerge(of: thread) }
          .disabled(!model.canMergeBranch(thread))
      }
      if model.config.remoteDevicesEnabled, !thread.isSubagent, model.deviceWorktree(of: thread) != nil {
        Button("Bring Branch to This Mac…") { model.bringBranchHere(thread) }
          .disabled(!model.canBringBranchHere(thread))
      }
      WorktreeMenuItems(thread: thread)
      Button("New Thread in Same Folder") { model.newThreadInSameFolder(as: thread, in: project) }
        .disabled(model.worktreeUnavailable(thread.id))
    }
    if !model.isRemote(thread), let owner = model.companionOwner(for: thread) {
      Button("New Terminal Beside Chat") { model.openTerminal(beside: owner) }
        .disabled(!model.canOpenTerminal(in: owner))
    }
    if !model.isRemote(thread) {
      Button("Open Terminal Panel") {
        model.selection = thread.id
        // Already in front, it leaves a picked checkout as it was; its own terminal was asked for.
        if model.terminalPlace?.thread != thread.id { model.markdownDock?.checkout = nil }
        model.showTerminal = true
      }
      .disabled(!model.canOpenTerminal(in: thread))
    }
    if let branch = thread.branch {
      Button("Copy Branch Name") { NSPasteboard.copyText(branch) }
    }
    Button("Copy Directory Path") { NSPasteboard.copyText(model.folder(of: thread)) }
    if !model.isRemote(thread) {
      Button("Reveal in Finder") {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.cwd)
      }
      if model.hasExternalEditor {
        Button("Open in External Editor") { model.openFolderInExternalEditor(thread.cwd) }
      }
    }
    if !thread.archived && !thread.isSubagent && !thread.isHidden {
      ThreadUnreadMenuItem(model: model, thread: thread)
    }
    ThreadMuteMenuItem(thread: thread)
    TranscriptExportMenuItems(thread: thread)
    Divider()
    if thread.archived {
      Button("Restore") { model.unarchiveThread(thread) }
    } else {
      Button(model.archiveTitle(for: thread)) { model.archiveThread(thread) }
    }
    Button("Delete Thread…", role: .destructive, action: delete)
  }
}

struct CheckoutFilesList: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let note = model.filesElsewhere {
      Label(note, systemImage: "server.rack")
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
    if let place = model.workPlace {
      FilesPanel(cwd: place.cwd, threadID: place.thread, state: model.filePanelState(for: place.cwd))
        .id(place.cwd)
    } else {
      Spacer(minLength: 0)
    }
  }
}

private struct SourceControlTool: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let place = model.workPlace {
      SourceControlPanel(cwd: place.cwd, threadID: place.thread)
        .id(place.cwd)
        .frame(maxHeight: .infinity)
    } else {
      VStack {
        Text("No folder on this Mac to show changes for.")
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.textDim)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
        Spacer(minLength: 0)
      }
    }
  }
}

/// Keep the waiting count in the switch so changes to a session don't redraw the whole sidebar.
struct SidebarModeSwitch: View {
  static let threadsSymbol = "list.bullet"
  @Environment(AppModel.self) private var model

  var body: some View {
    let threads = model.showsThreadList
    let badge = threads ? 0 : model.threadsNeedingYou
    ViewThatFits(in: .horizontal) {
      buttons(threads: threads, badge: badge, icons: true)
      buttons(threads: threads, badge: badge, icons: false)
    }
    .padding(2)
    .outlined(Theme.bg.opacity(0.5), radius: Theme.radius)
    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
  }

  private func buttons(threads: Bool, badge: Int, icons: Bool) -> some View {
    HStack(spacing: 1) {
      SidebarModeButton(title: "Project", symbol: icons ? "bubble.left.and.bubble.right" : nil, active: !threads) {
        model.showsThreadList = false
      }
      .help("One project and its chats")
      SidebarModeButton(title: "Threads", symbol: icons ? Self.threadsSymbol : nil, active: threads, badge: badge) {
        model.showsThreadList = true
      }
      .help("Every project's open threads, newest first (⇧⌘K)")
    }
  }
}

private struct SidebarModeButton: View {
  let title: String
  let symbol: String?
  let active: Bool
  var badge = 0
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        if let symbol { Image(systemName: symbol).font(.system(size: 10.5)) }
        Text(title).font(Theme.ui(11, .medium)).lineLimit(1)
        if badge > 0 { ChromeBadge(text: "\(min(badge, 99))", color: Theme.amber) }
      }
      .foregroundStyle(active ? Theme.text : (hover ? Theme.textDim : Theme.textMuted))
      .fixedSize()
      .padding(.horizontal, 4).frame(maxWidth: .infinity).frame(height: 24)
      .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .accessibilityLabel(badge > 0 ? "\(title), \(badge) waiting for you" : title)
    .accessibilityAddTraits(active ? .isSelected : [])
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
              .fixedSize()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(project.isRemote ? "\(project.name) · \(model.displayPlace(project))" : project.name)

      DeviceBadge(project: project, limit: 12)
      GitHubSidebarBadge(project: project)
        .fixedSize()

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
      .contextMenu { NewSessionMenuItems(project: project) }
      .help("New thread in \(project.name)")
      .accessibilityLabel("New thread in \(project.name)")
    }
    .padding(.horizontal, 6).padding(.vertical, 3)
    .onHover { hover = $0 }
    .contextMenu { ProjectContextMenu(project: project) }
  }
}

private struct NewChatRow: View {
  let title: String
  let key: String
  let action: () -> Void
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: "square.and.pencil").font(.system(size: 12.5)).foregroundStyle(Theme.accent)
        Text(title).font(Theme.ui(12, .medium)).foregroundStyle(enabled ? Theme.text : Theme.textFaint).lineLimit(1)
        Spacer(minLength: 4)
        KeyHint(key)
      }
      .padding(.leading, 10).padding(.trailing, 7)
      .frame(height: 32)
      .background(hover && enabled ? Theme.selected : Theme.raised, in: shape)
      .overlay { shape.strokeBorder(Theme.border, lineWidth: 1) }
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("\(title) (\(key))")
  }
}

/// A pointer moving through the sidebar only invalidates the rows it enters and leaves.
@Observable final class SidebarHighlight {
  @ObservationIgnored private(set) var id: UUID?

  subscript(_ row: UUID) -> Bool {
    access(keyPath: \Self.[row])
    return id == row
  }

  func set(_ next: UUID?) {
    guard id != next else { return }
    if let old = id { withMutation(keyPath: \Self.[old]) { id = nil } }
    if let next { withMutation(keyPath: \Self.[next]) { id = next } }
  }

  func enter(_ row: UUID, inside: Bool) {
    if inside { set(row) } else if id == row { set(nil) }
  }
}

/// Observes mouse press/release without intercepting events so `.draggable`, `.dropDestination`,
/// and `.contextMenu` stay intact while giving immediate press feedback.
struct SidebarPointerObserver: NSViewRepresentable {
  var onPressStart: () -> Void
  var onPressEnd: () -> Void

  func makeNSView(context: Context) -> ObserverView { ObserverView() }
  func updateNSView(_ view: ObserverView, context: Context) {
    view.onPressStart = onPressStart
    view.onPressEnd = onPressEnd
  }

  final class ObserverView: EventMonitorView {
    var onPressStart: (() -> Void)?
    var onPressEnd: (() -> Void)?
    private var downPoint: NSPoint?
    override var observed: NSEvent.EventTypeMask { [.leftMouseDown, .leftMouseUp, .leftMouseDragged] }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      downPoint = nil
    }

    override func observe(_ event: NSEvent) -> NSEvent? {
      if event.type == .leftMouseDown {
        guard isUnder(event) else { return event }
        downPoint = event.locationInWindow
        onPressStart?()
      } else if let start = downPoint {
        let dx = event.locationInWindow.x - start.x, dy = event.locationInWindow.y - start.y
        if event.type == .leftMouseUp || dx * dx + dy * dy > 36 {
          downPoint = nil
          onPressEnd?()
        }
      }
      return event
    }
  }
}

struct SidebarRowBackground: View {
  let selected: Bool
  let hovered: Bool
  let pressed: Bool
  let selectionNS: Namespace.ID
  let matchID: String
  var indicatorHeight: CGFloat = 18

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    ZStack {
      if Theme.finish != .classic && (selected || pressed) {
        FinishedSurface(finish: Theme.finish, role: .row, palette: Theme.palette,
                        accent: Theme.accent, emphasized: selected || pressed)
        Capsule().fill(Theme.accent).frame(width: 3, height: indicatorHeight)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.leading, 2)
      } else if selected {
        accentCard(stroke: pressed ? 0.65 : (hovered ? 0.48 : 0.36))
          .matchedGeometryEffect(id: matchID, in: selectionNS)
      } else if pressed {
        accentCard(stroke: 0.70)
      } else if hovered {
        ZStack {
          shape.fill(Theme.raised)
          shape.fill(Theme.text.opacity(Theme.isLight ? 0.045 : 0.055))
        }
        .overlay {
          shape.strokeBorder(Theme.borderStrong.opacity(0.9), lineWidth: 1)
        }
        .overlay(alignment: .leading) {
          RoundedRectangle(cornerRadius: Theme.corner(1.5))
            .fill(Theme.accent.opacity(0.55))
            .frame(width: 2, height: indicatorHeight * 0.65)
            .padding(.leading, 1)
        }
      }
    }
    .animation(.spring(duration: 0.17, bounce: 0), value: selected)
  }

  private func accentCard(stroke: Double) -> some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    return ZStack {
      shape.fill(Theme.selected)
      if pressed { shape.fill(Theme.accent.opacity(0.05)) }
    }
    .overlay {
      shape.strokeBorder(Theme.accent.opacity(stroke), lineWidth: 1)
    }
    .overlay(alignment: .leading) {
      RoundedRectangle(cornerRadius: Theme.corner(1.5))
        .fill(Theme.accent)
        .frame(width: 3, height: indicatorHeight)
        .padding(.leading, 1)
        .themeGlow(Theme.accent, radius: 4)
    }
  }
}

/// The archive icon and its popover. Snapshots draw the panel in place.
struct ArchivedTool: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let threads: [ThreadInfo]
  let select: (ThreadInfo) -> Void
  let delete: (ThreadInfo) -> Void
  let deleteAll: () -> Void
  var panelOnly = false
  @State private var open = false
  // A popover is its own window, so it tracks its own hover and press.
  @State private var hover = SidebarHighlight()
  @State private var press = SidebarHighlight()
  @Namespace private var selectionNS

  var body: some View {
    if panelOnly {
      panel
    } else {
      ProjectToolButton(title: "Archived", symbol: "archivebox", count: threads.count, open: $open)
        .popover(isPresented: $open, arrowEdge: .trailing) { panel.environment(model) }
        // "Remove Worktree…" in a row's menu asks from a dialog outside the popover.
        .onChange(of: model.worktreeRemovalRequest) { _, request in if request != nil { open = false } }
        .contextMenu { Button("Delete All Archived…", role: .destructive, action: deleteAll) }
    }
  }

  private var panel: some View {
    ProjectToolPanel(title: "Archived") {
      ChromeIconButton(symbol: "trash", help: "Delete All Archived in \(project.name)…", size: 20, iconSize: 10) {
        open = false
        deleteAll()
      }
      .accessibilityLabel("Delete All Archived")
    } content: {
      ForEach(threads) { thread in
        ArchivedThreadRow(
          thread: thread,
          hover: hover,
          press: press,
          selectionNS: selectionNS,
          onHoverChanged: { inside in
            hover.enter(thread.id, inside: inside)
            if inside { model.preloadSession(for: thread) } else { model.cancelSessionPreload(for: thread.id) }
          },
          select: { open = false; select(thread) },
          restore: { model.unarchiveThread(thread) },
          delete: { open = false; delete(thread) }
        )
        .contextMenu {
          ArchivedThreadMenu(thread: thread, delete: { open = false; delete(thread) })
        }
      }
    }
    .background(SidebarPointerObserver(onPressStart: { press.set(hover.id) }, onPressEnd: { press.set(nil) }))
  }
}

private struct ArchivedThreadRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let hover: SidebarHighlight
  let press: SidebarHighlight
  let selectionNS: Namespace.ID
  var project: Project? = nil
  let onHoverChanged: (Bool) -> Void
  let select: () -> Void
  let restore: () -> Void
  let delete: () -> Void

  var body: some View {
    let selected = model[selected: thread.id]
    let hovered = hover[thread.id], pressed = press[thread.id]
    let emphasized = selected || hovered || pressed
    Button(action: select) {
      HStack(spacing: 7) {
        ChatLogo(thread: thread, size: 11)
          .opacity(emphasized ? 0.85 : 0.6)
          .frame(width: 14)
        VStack(alignment: .leading, spacing: 1) {
          Text(thread.title)
            .font(Theme.ui(11.5, selected ? .semibold : .regular))
            .foregroundStyle(emphasized ? Theme.text : Theme.textMuted)
            .lineLimit(1)
          Text(details)
            .font(Theme.ui(10))
            .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
            .lineLimit(1)
        }
        // Room for the buttons laid over the row's trailing edge.
        Spacer(minLength: 76)
      }
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background {
        SidebarRowBackground(
          selected: selected, hovered: hovered, pressed: pressed,
          selectionNS: selectionNS, matchID: "thread-selection", indicatorHeight: 16
        )
      }
      .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
    }
    .buttonStyle(.plain)
    .help(help)
    .overlay(alignment: .trailing) {
      HStack(spacing: 2) {
        Button(action: restore) {
          Text("Restore")
            .font(Theme.ui(10.5, .medium))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 4)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Restore to the thread list")
        ChromeIconButton(symbol: "trash", help: "Delete Thread…", size: 20, iconSize: 10, action: delete)
          .accessibilityLabel("Delete Thread")
      }
      .padding(.trailing, 4)
    }
    .onHover(perform: onHoverChanged)
    .zIndex(selected ? 0 : 1)
  }

  /// Branch is omitted here (too long beside the action buttons) and shown in the tooltip instead.
  private var details: String {
    var parts = [model.agentName(thread.agent) + (model.deviceLabel(thread).map { " on \($0)" } ?? "")]
    if let project { parts.insert(project.name, at: 0) }
    if let m = thread.model, !m.isEmpty, m != "default" { parts.append(m) }
    parts.append(thread.updated.formatted(.relative(presentation: .named, unitsStyle: .narrow)))
    return parts.joined(separator: " · ")
  }

  private var help: String {
    let started = thread.created.formatted(date: .abbreviated, time: .shortened)
    var lines = [thread.title]
    if let b = thread.branch, !b.isEmpty { lines.append("Branch \(b)") }
    if model.missingWorktrees.contains(thread.id) { lines.append("Worktree removed (it can be recreated)") }
    lines.append("Started \(started) · last active \(thread.updated.formatted(date: .abbreviated, time: .shortened))")
    return lines.joined(separator: "\n")
  }
}

struct ThreadRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let hover: SidebarHighlight
  let press: SidebarHighlight
  let selectionNS: Namespace.ID
  /// Passed in by the list: the row itself observes nothing about its project.
  var pinned = false
  var project: Project?
  var isRenaming = false
  @Binding var text: String
  var onDragStart: () -> Void
  var onHoverChanged: (Bool) -> Void = { _ in }
  var select: () -> Void = {}
  var commit: () -> Void = {}
  var cancel: () -> Void = {}
  var beginRename: () -> Void = {}
  @State private var lastClickAt: Date?

  var body: some View {
    let selected = model[selected: thread.id]
    let hovered = hover[thread.id], pressed = press[thread.id]
    let emphasized = selected || hovered || pressed
    let compact = Theme.compact
    let indicatorHeight: CGFloat = compact ? 16 : 22
    HStack(spacing: 0) {
      if isRenaming {
        rowContent(compact: compact, selected: selected, emphasized: emphasized)
      } else {
        Button(action: handleClick) {
          rowContent(compact: compact, selected: selected, emphasized: emphasized)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sessionDragSource(thread, onStart: onDragStart)
      }
      ThreadMutedGlyph(thread: thread.id)
      if let page = model.browsers.page(thread: thread.id) {
        ShowBrowserButton(page: page, compact: true)
          .padding(.trailing, 6)
      }
    }
    .background {
      SidebarRowBackground(
        selected: selected || isRenaming, hovered: hovered && !isRenaming, pressed: pressed && !isRenaming,
        selectionNS: selectionNS, matchID: "thread-selection", indicatorHeight: indicatorHeight
      )
    }
    .onHover(perform: onHoverChanged)
    .onChange(of: selected) { _, isSelected in
      if !isSelected { lastClickAt = nil }
    }
    .zIndex(selected ? 0 : 1)
  }

  private func rowContent(compact: Bool, selected: Bool, emphasized: Bool) -> some View {
    let status = model.status(of: thread)
    return HStack(spacing: 8) {
      if Theme.finish.agentTile {
        ChatLogo(thread: thread, size: compact ? 12 : 15)
          .frame(width: compact ? 23 : 29, height: compact ? 23 : 29)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: 7))
          .overlay(alignment: .bottomTrailing) { StatusDot(status: status, scale: 0.65).offset(x: 1.9, y: 1.9) }
      } else {
        StatusDot(status: status)
      }
      VStack(alignment: .leading, spacing: compact ? 1 : 2) {
        if isRenaming {
          ThreadTitleEditor(text: $text, commit: commit, cancel: cancel)
        } else {
          HStack(spacing: 4) {
            Text(thread.title)
              .font(Theme.ui(12, selected ? .semibold : .regular))
              .foregroundStyle(emphasized ? Theme.text : Theme.textDim)
              .lineLimit(1)
            if pinned {
              Image(systemName: "pin.fill")
                .font(.system(size: 8))
                .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
                .rotationEffect(.degrees(45))
                .accessibilityLabel("Pinned")
            }
            Spacer(minLength: 4)
            // Smaller than the line of text beside it, so the row keeps its height.
            if model[unread: thread.id] {
              Circle().fill(Theme.accent).frame(width: 6, height: 6)
                .accessibilityLabel("Unread")
            }
            Text(CompactAge.text(since: thread.updated))
              .font(Theme.ui(11)).monospacedDigit()
              .accessibilityLabel(thread.updated.formatted(.relative(presentation: .named)))
              // The title gives way, never the time.
              .lineLimit(1).fixedSize()
              .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
          }
        }
        HStack(spacing: 4) {
          if !Theme.finish.agentTile { AgentLogo(agent: thread.agent, size: 9) }
          if let project {
            Circle().fill(Theme.projectColor(project)).frame(width: 6, height: 6)
          }
          Text(project.map(model.menuName) ?? model.agentName(thread.agent))
            .font(Theme.ui(10.5))
            .foregroundStyle(emphasized ? Theme.textDim : Theme.textMuted)
            .lineLimit(1)
          // Not where a remote project's name or header, just above, already says it.
          if project?.isRemote != true, model.showsThreadList || model.project(for: thread)?.isRemote == false {
            DeviceMark(thread: thread, size: 10.5, color: emphasized ? Theme.textDim : Theme.textMuted, limit: 12)
          }
          if model[hasStashedTerminal: thread.id] {
            Image(systemName: "terminal")
              .font(.system(size: 8.5))
              .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
              .help("Has terminals that come back when you open this chat")
          }
          if let ref = thread.linkedItem {
            GitHubRefChip(ref: ref)
          }
          if thread.rambleTitle != nil {
            RambleThreadChip(thread: thread)
          }
          if model.missingWorktrees.contains(thread.id) {
            Image(systemName: "folder.badge.minus")
              .font(.system(size: 8.5))
              .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
              .help("Its worktree is not on disk. Open the thread to recreate it.")
          }
          if let b = thread.branch {
            Text("·").foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
            Image(systemName: "arrow.triangle.branch")
              .font(.system(size: 8.5))
              .foregroundStyle(emphasized ? Theme.textMuted : Theme.textFaint)
            Text(b)
              .font(Theme.mono(10))
              .foregroundStyle(emphasized ? Theme.textDim : Theme.textMuted)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.leading, 8).padding(.trailing, 8)
    .padding(.vertical, compact ? 3 : 5)
  }

  private func handleClick() {
    let now = Date()
    if let last = lastClickAt, now.timeIntervalSince(last) <= NSEvent.doubleClickInterval {
      lastClickAt = nil
      beginRename()
      return
    }
    lastClickAt = now
    select()
  }
}

/// Focus changes elsewhere in the sidebar only affect a thread while its title is being edited.
private struct ThreadTitleEditor: View {
  @Binding var text: String
  let commit: () -> Void
  let cancel: () -> Void
  @FocusState private var fieldFocused: Bool

  var body: some View {
    TextField("Title", text: $text)
      .textFieldStyle(.plain)
      .font(Theme.ui(12))
      .foregroundStyle(Theme.text)
      .padding(.horizontal, 5).padding(.vertical, 2)
      .outlined(Theme.raised, stroke: Theme.accent, radius: Theme.corner(4))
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
  }
}

struct StatusDot: View {
  let status: ThreadStatus
  /// Multiplied into frame sizes rather than `scaleEffect` so the AppKit halo is sized by layout.
  var scale: CGFloat = 1

  private var isAnimated: Bool { status == .working || status == .needsInput }

  /// Pulses in Core Animation (`StatusHalo`) so the main thread stays idle (unlike SwiftUI `repeatForever`).
  var body: some View {
    ZStack {
      if isAnimated {
        StatusHalo(color: Self.color(for: status), repeats: status == .working, foreground: AppActivity.shared.isForeground)
          .frame(width: 14 * scale, height: 14 * scale)
          .allowsHitTesting(false)
      }
      Circle()
        .fill(Self.color(for: status))
        .frame(width: 7 * scale, height: 7 * scale)
        .opacity(status == .idle ? 0.35 : 1)
    }
    .frame(width: 12 * scale, height: 12 * scale)
    .help(threadStatusLabel(status))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(threadStatusLabel(status))
  }

  static func color(for status: ThreadStatus) -> Color {
    switch status {
    case .idle: Theme.textMuted
    case .starting: Theme.textDim
    case .working: Theme.blue
    case .needsInput: Theme.amber
    case .error: Theme.red
    }
  }
}

/// Working dots pulse continuously; needs-input pulses briefly then holds, since a row can wait for hours.
private struct StatusHalo: NSViewRepresentable {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Passed as a parameter so theme switches trigger `updateNSView` without relying on Observation.
  let color: Color
  let repeats: Bool
  let foreground: Bool

  func makeNSView(context: Context) -> HaloView { HaloView() }

  func updateNSView(_ view: HaloView, context: Context) {
    view.show(color: NSColor(color), repeats: repeats, animate: foreground && !reduceMotion)
  }

  final class HaloView: NSView {
    private let halo = CALayer()
    /// What the running animation was started for; only a change to it restarts the pulse.
    private var motion: (repeats: Bool, animate: Bool)?

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      halo.actions = [
        "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(),
        "opacity": NSNull(), "transform": NSNull(),
      ]
      // The held state: wide and faint.
      halo.opacity = 0.08
      layer?.addSublayer(halo)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      halo.bounds = bounds
      halo.position = CGPoint(x: bounds.midX, y: bounds.midY)
      halo.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func show(color: NSColor, repeats: Bool, animate: Bool) {
      halo.backgroundColor = color.cgColor
      if let motion, motion.repeats == repeats, motion.animate == animate { return }
      motion = (repeats, animate)
      restart()
    }

    /// Layers drop animations on window removal, so restart on re-attachment.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      restart()
    }

    private func restart() {
      halo.removeAnimation(forKey: "pulse")
      guard window != nil, let motion, motion.animate else { return }
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 0.35
      fade.toValue = 0.08
      let grow = CABasicAnimation(keyPath: "transform.scale")
      grow.fromValue = 9.0 / 14.0
      grow.toValue = 1.0
      for swing in [fade, grow] {
        swing.duration = 1.1
        swing.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      }
      let pulse = CAAnimationGroup()
      pulse.animations = [fade, grow]
      pulse.duration = 1.1
      pulse.autoreverses = true
      // Seven half-swings end on the held state, which is also the layer's own value.
      pulse.repeatCount = motion.repeats ? .infinity : 3.5
      halo.add(pulse, forKey: "pulse")
    }
  }
}
