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
  /// The filter field is open (it also shows while it holds text).
  @State private var filterShown = false
  @State private var focusNewFilter = false
  private var showsFilter: Bool { filterShown || filtering }
  @State private var renaming: UUID?
  @State private var renameText = ""
  /// One dialog serves both deletions: of two chained on a view, SwiftUI presents only one.
  private enum DeleteRequest {
    case thread(ThreadInfo)
    /// IDs, not records: the list is read again when the dialog draws and when it deletes.
    case archived([UUID])
  }
  @State private var pendingDelete: DeleteRequest?
  /// Subagent work the pending deletion would leave behind, read before the dialog opens: an
  /// open one doesn't redraw its message. Nil when that couldn't be checked.
  @State private var unmergedWork: [UnmergedSubagentWork]? = []
  @State private var deleteCheck: Task<Void, Never>?
  /// Projects whose archive is open. Per project, so opening one doesn't open them all.
  @State private var openArchives: Set<UUID> = []
  @State private var hover = SidebarHighlight()
  @State private var press = SidebarHighlight()
  @State private var drag = DragPreview<SidebarPlacement>()
  @State private var newGroupButtonID = UUID()
  private var targetingNewGroup: Bool { drag.target?.id == newGroupButtonID }
  @Namespace private var selectionNS
  @AppStorage("sidebarAllProjects") private var allProjectsStored = false
  /// Snapshots force a mode without touching user defaults.
  var allProjectsOverride: Bool?
  var worktreePreview: (rows: [WorktreeSummary], open: Bool)?

  init(allProjectsOverride: Bool? = nil, initialFilter: String = "", openArchives: Set<UUID> = []) {
    self.allProjectsOverride = allProjectsOverride
    _filter = State(initialValue: initialFilter)  // snapshots only
    _openArchives = State(initialValue: openArchives)  // snapshots only
  }
  private var threadList: Bool { model.showsThreadList }
  private var allProjects: Bool {
    get { allProjectsOverride ?? allProjectsStored }
    nonmutating set { allProjectsStored = newValue }
  }
  @FocusState private var filterFocused: Bool

  private var filtering: Bool { !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    VStack(spacing: 0) {
      if !model.projects.isEmpty { SidebarModeSwitch() }
      if model.showsFiles, model.workPlace != nil || model.filesElsewhere != nil {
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
      } else {
        chats
      }
      Hairline()
      // A design snapshot may include the whole sidebar. Keep account usage out of the PNG.
      UsagePanel(overrideSnapshots: Snapshots.requested == nil ? nil : [])
    }
    .themedSurface(.sidebar)
    .onDisappear { drag.clear() }
    .onChange(of: model.threadDeleteRequest, initial: true) { _, id in
      guard let id else { return }
      model.threadDeleteRequest = nil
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

  /// The open project's chats, or every project's open threads (`threadList`), with the
  /// terminals and notes below.
  private var chats: some View {
    VStack(spacing: 0) {
      if !model.projects.isEmpty && !threadList { ProjectSwitcher() }
      newChatButton
      sectionHeader
      if showsFilter { filterBar }
      ScrollView {
        // Eager on purpose: the sidebar holds tens of rows, and a LazyVStack here kept
        // re-enqueuing its own item-phase updates (each one re-laying out the whole window),
        // pinning the main thread at 100% while sessions worked.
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
        // Terminals and notes stay in view below the (scrolling) thread list.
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

  /// Look for unmerged subagent work, then ask. The latest request wins.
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
    // Same selection the deletion uses: the thread's own worktree plus its subagents'.
    // A worktree already removed (the thread stayed) has nothing left to remove.
    let deletion = ThreadDeletion(deletingThread: t.id, from: model.threads, projects: model.projects)
    let all = deletion.worktrees().filter { !model.isRemote($0) }
    let targets = all.filter { !model.missingWorktrees.contains($0.id) }
    let there = model.deviceDeletionNote(for: deletion.threads)
    guard !targets.isEmpty else {
      return "This removes the transcript and its terminal sessions."
        + (all.contains(where: \.isSubagent) ? " " + ThreadDeletion.subagentBranchNote : "") + there
    }
    // Matches AppModel.deleteThreads: a user thread's worktree is saved and its branch
    // kept; a subagent's branch goes too unless it holds commits found nowhere else.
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

  /// The Threads tab: one flat list, so each row names its project.
  @ViewBuilder private var recentThreads: some View {
    let threads = ThreadList.recent(model.threads, projects: model.projects, matching: filter)
    ForEach(threads) { thread in
      threadRow(thread, project: model.projects.count > 1 ? model.project(for: thread) : nil)
    }
    if threads.isEmpty {
      Text(filtering ? "No threads match “\(filter)”" : "No open threads")
        .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 6).padding(.vertical, 5)
    }
  }

  /// Default view: only the active project's threads (the switcher above is the header).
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

  /// A project's archived threads, newest first; while filtering, only those the filter finds.
  private func archivedThreads(in project: Project) -> [ThreadInfo] {
    let own = model.archivedThreads.filter { $0.projectID == project.id }
    return filtering ? ArchivedThreads.matching(own, filter: filter, projects: [project]) : own
  }

  /// The archive at the foot of a project's list. A filter opens it on its matches.
  @ViewBuilder private func projectArchive(_ project: Project, archived: [ThreadInfo]) -> some View {
    if !filtering, !project.isRemote { WorktreeSection(project: project, preview: worktreePreview).id(project.id) }
    if !archived.isEmpty {
      archivedSection(archived, in: project).padding(.top, 10)
    }
    if !filtering, !project.isRemote { MCPServerSection(project: project).id("mcp-\(project.id)") }
    if !filtering, !project.isRemote { SkillSection(project: project).id("skills-\(project.id)") }
  }

  /// "All projects": every project with its threads, grouped (the pre-spaces sidebar).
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
        Text("New chat").font(Theme.ui(11.5))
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

  /// Starting work is what the sidebar is for, so it gets a button with a name.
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
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.textMuted)
      TextField("Filter chats", text: $filter)
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        .focused($filterFocused)
        .onKeyPress(.escape) {
          closeFilter()
          return .handled
        }
      Button(action: closeFilter) {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Theme.textMuted)
          .frame(width: 16, height: 16)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Close filter")
    }
    .padding(.leading, 8).padding(.trailing, 5)
    .frame(height: 28)
    .themedSurface(.field, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radius)
        .stroke(filterFocused ? Theme.accent.opacity(0.7) : Theme.border, lineWidth: 1)
    )
    .padding(.horizontal, 8).padding(.bottom, 4)
    // The field takes the keyboard as it appears: it can't be focused before it exists.
    // Only when just opened: a sidebar shown again must not take it from a chat.
    .onAppear {
      guard focusNewFilter else { return }
      focusNewFilter = false
      if Snapshots.requested == nil { filterFocused = true }
    }
    // Left empty, it gives its row back to the list.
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
        // Only a drag needs a target here; the menu makes a group otherwise.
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

  private func archivedSection(_ archived: [ThreadInfo], in project: Project) -> some View {
    let open = filtering || openArchives.contains(project.id)
    return VStack(alignment: .leading, spacing: 2) {
      Button {
        withAnimation(Theme.snappy) {
          if openArchives.contains(project.id) { openArchives.remove(project.id) } else { openArchives.insert(project.id) }
        }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(open ? 90 : 0))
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
      .disabled(filtering)
      .help(open ? "Hide archived threads in \(project.name)" : "Show archived threads in \(project.name)")
      // While filtering the list is a subset, and "all" would not mean what it says.
      .overlay(alignment: .trailing) {
        if open && !filtering {
          ChromeIconButton(symbol: "trash", help: "Delete All Archived in \(project.name)…", size: 20, iconSize: 10) {
            requestDelete(.archived(archived.map(\.id)))
          }
          .accessibilityLabel("Delete All Archived")
        }
      }
      .contextMenu {
        if !filtering {
          Button("Delete All Archived…", role: .destructive) { requestDelete(.archived(archived.map(\.id))) }
        }
      }

      if open {
        ForEach(archived) { thread in
          ArchivedThreadRow(
            thread: thread,
            hover: hover,
            press: press,
            selectionNS: selectionNS,
            onHoverChanged: rowHover(thread),
            select: { model.selection = thread.id },
            restore: { model.unarchiveThread(thread) },
            delete: { requestDelete(.thread(thread)) }
          )
          .contextMenu {
            Button("Restore Thread") { model.unarchiveThread(thread) }
            WorktreeMenuItems(thread: thread)
            Button("Delete Thread…", role: .destructive) { requestDelete(.thread(thread)) }
          }
        }
      }
    }
  }

  /// Highlights the row and warms its session while the pointer rests on it.
  private func rowHover(_ thread: ThreadInfo) -> (Bool) -> Void {
    { inside in
      hover.enter(thread.id, inside: inside)
      if inside { model.preloadSession(for: thread) } else { model.cancelSessionPreload(for: thread.id) }
    }
  }

  /// The title editor is the thread's own row, so the row has to be listed: drop a filter
  /// that hides it and open its group.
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
    if !t.isEmpty, t != thread.title { model.renameThread(thread, to: t) }
    renaming = nil
  }
}

/// A thread row's context menu. Its own view, so only an open menu evaluates it: built inline,
/// the sidebar ran all of it for every row on every pass, and wording the Archive button alone
/// resolves every thread's folder on disk (300 ms of main thread per pass with 512 threads).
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
      // An archived thread keeps its pin for a restore, but has no place in the block to change.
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
    Button("Copy Directory Path") { NSPasteboard.copyText(model.folder(of: thread)) }
    if !model.isRemote(thread) {
      Button("Reveal in Finder") {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.cwd)
      }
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

/// Keep the waiting count in the switch so changes to a session don't redraw the file tree.
struct SidebarModeSwitch: View {
  static let threadsSymbol = "list.bullet"
  @Environment(AppModel.self) private var model

  var body: some View {
    let threads = model.threadsTabSelected
    let files = model.showsFiles
    let badge = threads ? 0 : needsYou
    ViewThatFits(in: .horizontal) {
      buttons(threads: threads, files: files, badge: badge, icons: true)
      buttons(threads: threads, files: files, badge: badge, icons: false)
    }
    .padding(2)
    .outlined(Theme.bg.opacity(0.5), radius: Theme.radius)
    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
  }

  private var needsYou: Int {
    let waiting = model.sessionsWaitingOnSubagents
    return ThreadList.needingYou(model.threads, projects: model.projects) {
      waiting.contains($0.id) ? .needsInput : model.status(of: $0)
    }
  }

  private func buttons(threads: Bool, files: Bool, badge: Int, icons: Bool) -> some View {
    HStack(spacing: 1) {
      SidebarModeButton(title: "Project", symbol: icons ? "bubble.left.and.bubble.right" : nil, active: !threads && !files) {
        model.showsFiles = false
        model.showsThreadList = false
      }
      .help("One project and its chats")
      SidebarModeButton(title: "Threads", symbol: icons ? Self.threadsSymbol : nil, active: threads, badge: badge) {
        model.showsFiles = false
        model.showsThreadList = true
      }
      .help("Every project's open threads, newest first (⇧⌘K)")
      SidebarModeButton(title: "Files", symbol: icons ? "folder" : nil, active: files) { model.showFiles() }
        .help("Files in this checkout (⇧⌘E)")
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
    }
    .padding(.horizontal, 6).padding(.vertical, 3)
    .onHover { hover = $0 }
    .contextMenu { ProjectContextMenu(project: project) }
  }
}

/// The sidebar's full-width button for a new chat.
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

/// Observes hardware left-mouse press/release over a sidebar list without intercepting
/// events (so `.draggable`, `.dropDestination`, and `.contextMenu` stay untouched).
/// Gives immediate frame-0 press feedback even when `.draggable` is attached to rows.
struct SidebarPointerObserver: NSViewRepresentable {
  var onPressStart: () -> Void
  var onPressEnd: () -> Void

  func makeNSView(context: Context) -> ObserverView { ObserverView() }
  func updateNSView(_ view: ObserverView, context: Context) {
    view.onPressStart = onPressStart
    view.onPressEnd = onPressEnd
  }

  final class ObserverView: NSView {
    var onPressStart: (() -> Void)?
    var onPressEnd: (() -> Void)?
    private var monitor: Any?
    private var downPoint: NSPoint?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      removeMonitor()
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(
        matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
      ) { [weak self] event in
        guard let self else { return event }
        switch event.type {
        case .leftMouseDown:
          guard event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
            self.visibleBounds.contains(self.convert(event.locationInWindow, from: nil))
          else { return event }
          self.downPoint = event.locationInWindow
          self.onPressStart?()
        case .leftMouseDragged:
          guard let start = self.downPoint else { return event }
          let dx = event.locationInWindow.x - start.x
          let dy = event.locationInWindow.y - start.y
          if dx * dx + dy * dy > 36 {
            self.downPoint = nil
            self.onPressEnd?()
          }
        case .leftMouseUp:
          if self.downPoint != nil {
            self.downPoint = nil
            self.onPressEnd?()
          }
        default:
          break
        }
        return event
      }
    }

    private func removeMonitor() {
      if let monitor {
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
      }
      downPoint = nil
    }

    deinit {
      if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}

/// Shared surface layers for sidebar rows:
/// - Selected row uses a single matched-geometry card that glides smoothly between rows.
/// - Hover and mouse-down press are instant (0ms) with no trailing fade or text scaling.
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

  /// The selected or pressed card: accent border and a glowing leading indicator.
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

/// An archived thread in its project's archive: what it was (agent, model, last activity; the
/// branch in its tooltip) and the two things to do with it.
private struct ArchivedThreadRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let hover: SidebarHighlight
  let press: SidebarHighlight
  let selectionNS: Namespace.ID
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

  /// Agent, model and when it was last active, on one line. The branch is too long to share the
  /// line with the buttons, so it is in the tooltip.
  private var details: String {
    var parts = [model.agentName(thread.agent) + (model.deviceLabel(thread).map { " on \($0)" } ?? "")]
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
  /// Named on the row where the list mixes projects.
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
        // A second click on the selected row enters rename mode.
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
          // Its own terminals are waiting off screen; opening the chat brings them back.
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
  /// Shrinks the whole dot (an agent tile's corner badge). Applied to the sizes rather than
  /// with `scaleEffect`, so the AppKit halo below is sized by layout like everything else.
  var scale: CGFloat = 1

  private var isAnimated: Bool { status == .working || status == .needsInput }

  /// The halo pulses in a Core Animation layer (`StatusHalo`), so the render server runs it
  /// and the main thread does nothing between frames. It used to be a SwiftUI `repeatForever`
  /// animation, which re-evaluated the hosting view on every display frame for as long as a
  /// thread worked: the sidebar row, the top bar and every split's pane header (see `Shimmer`).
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

/// `StatusDot`'s halo: a circle layer that swings between a small, stronger ring (9pt at 35%)
/// and a wide, faint one (14pt at 8%). Working dots pulse until the turn ends; needs-input
/// dots pulse a few times and then hold the wide halo, since a row can wait on the user for
/// hours. In the background (and in snapshots) the halo holds still.
private struct StatusHalo: NSViewRepresentable {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Passed in rather than read in `updateNSView`, so a theme switch changes this value and
  /// SwiftUI updates the view, without relying on Observation tracking the update.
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

    /// A layer drops its animations when it leaves the window, so each arrival starts one
    /// (as the SwiftUI version restarted on appear).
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
