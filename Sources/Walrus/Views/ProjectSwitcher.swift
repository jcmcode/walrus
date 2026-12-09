import AppKit
import SwiftUI
import WalrusCore

/// Sidebar header for project spaces: the active project (accent rule, name, path) with a
/// chevron that opens the list of all projects. Background projects that need you show a
/// badge here so you notice them without opening the list.
struct ProjectSwitcher: View {
  @Environment(AppModel.self) private var model
  @State private var open = false
  @State private var hover = false

  var body: some View {
    let project = model.activeProject
    HStack(spacing: 4) {
      Button { open.toggle() } label: {
        HStack(spacing: 9) {
          RoundedRectangle(cornerRadius: Theme.corner(1.5))
            .fill(project.map(Theme.projectColor) ?? Theme.textFaint)
            .frame(width: 3, height: 26)
          VStack(alignment: .leading, spacing: 1) {
            Text(project?.name ?? "No project")
              .font(Theme.ui(12.5, .semibold))
              .foregroundStyle(Theme.text)
              .lineLimit(1).truncationMode(.middle)
            Text(project.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Add a folder to start")
              .font(Theme.mono(9.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1).truncationMode(.head)
          }
          Spacer(minLength: 4)
          ProjectActivityBadges(activity: backgroundActivity, compact: true)
            .help("Activity in other projects")
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(hover || open ? Theme.text : Theme.textMuted)
        }
        .frame(height: 40)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Switch project (⌃1–9, ⇧⌘])")
      if let project {
        ProjectKanbanButton(project: project) { open = false }
      }
    }
    .padding(.leading, 8).padding(.trailing, 6)
    .background(
      open ? Theme.selected : (hover ? Theme.raised : Theme.bg.opacity(0.5)),
      in: RoundedRectangle(cornerRadius: Theme.radius)
    )
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
    .onHover { hover = $0 }
    .contextMenu { if let project { ProjectContextMenu(project: project) } }
    .popover(isPresented: $open, arrowEdge: .bottom) {
      ProjectSwitcherList { open = false }
        .environment(model)
    }
    .padding(.horizontal, 8).padding(.top, 8)
  }

  /// Everything happening outside the active project, summed.
  private var backgroundActivity: ProjectActivity {
    model.projectActivity.reduce(into: ProjectActivity()) { sum, entry in
      guard entry.key != model.activeProjectID else { return }
      sum.running += entry.value.running
      sum.needsInput += entry.value.needsInput
      sum.unread += entry.value.unread
    }
  }
}

/// The switcher's list: every project with its live activity and ⌃N shortcut, then
/// Add Project and the All Projects toggle. Clicking a row switches to that project.
struct ProjectSwitcherList: View {
  @Environment(AppModel.self) private var model
  @AppStorage("sidebarAllProjects") private var allProjects = false
  var dismiss: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("PROJECTS")
        .font(Theme.mono(9.5, .medium)).tracking(0.6)
        .foregroundStyle(Theme.textFaint)
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
      VStack(spacing: 1) {
        ForEach(Array(model.projects.enumerated()), id: \.element.id) { i, p in
          ProjectSwitcherRow(project: p, index: i, active: p.id == model.activeProjectID, dismiss: dismiss) {
            model.jumpToProject(p.id)
            dismiss()
          }
        }
      }
      .padding(.horizontal, 6)
      Hairline().padding(.vertical, 6)
      VStack(spacing: 1) {
        footerRow("Add Project…", symbol: "folder.badge.plus", key: "⌘O") {
          dismiss()
          ProjectPicker.present(model)
        }
        footerRow(
          allProjects ? "Show Only This Project" : "Show All Projects in Sidebar",
          symbol: allProjects ? "rectangle" : "square.stack", key: nil
        ) {
          allProjects.toggle()
          dismiss()
        }
      }
      .padding(.horizontal, 6).padding(.bottom, 6)
    }
    .frame(width: 300)
    .background(Theme.panel)
  }

  private func footerRow(_ title: String, symbol: String, key: String?, action: @escaping () -> Void) -> some View {
    SwitcherButtonRow(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.textMuted).frame(width: 16)
        Text(title).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        Spacer()
        if let key { KeyHint(key) }
      }
      .padding(.horizontal, 8).frame(height: 26)
    }
  }
}

private struct ProjectSwitcherRow: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let index: Int
  let active: Bool
  let dismiss: () -> Void
  let action: () -> Void

  var body: some View {
    HStack(spacing: 3) {
      SwitcherButtonRow(selected: active, action: action) {
        HStack(spacing: 9) {
          Circle().fill(Theme.projectColor(project)).frame(width: 8, height: 8)
          VStack(alignment: .leading, spacing: 1) {
            Text(project.name)
              .font(Theme.ui(12, active ? .semibold : .medium))
              .foregroundStyle(active ? Theme.text : Theme.textDim)
              .lineLimit(1)
            Text((project.path as NSString).abbreviatingWithTildeInPath)
              .font(Theme.mono(9.5)).foregroundStyle(Theme.textMuted)
              .lineLimit(1).truncationMode(.head)
          }
          Spacer(minLength: 6)
          ProjectActivityBadges(activity: model.projectActivity[project.id] ?? ProjectActivity())
          if index < 9 { KeyHint("⌃\(index + 1)") }
        }
        .padding(.horizontal, 8).frame(height: 38)
      }
      ProjectKanbanButton(project: project, onOpen: dismiss)
    }
    .contextMenu { ProjectContextMenu(project: project) }
  }
}

/// Hover-highlighted full-width row button used in the switcher list.
private struct SwitcherButtonRow<Label: View>: View {
  var selected = false
  let action: () -> Void
  @ViewBuilder let label: () -> Label
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      label()
        .background(
          selected ? Theme.selected : (hover ? Theme.raised : .clear),
          in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

/// Running count, needs-input marker and unread notifications for a project.
struct ProjectActivityBadges: View {
  let activity: ProjectActivity
  /// Dots only (the sidebar header has little room).
  var compact = false

  var body: some View {
    HStack(spacing: 5) {
      if activity.running > 0 {
        HStack(spacing: 3) {
          Circle().fill(Theme.blue).frame(width: 5, height: 5)
          if !compact { Text("\(activity.running)").font(Theme.mono(9.5)).foregroundStyle(Theme.textDim) }
        }
        .help("\(activity.running) running")
      }
      if activity.needsInput > 0 {
        HStack(spacing: 3) {
          RoundedRectangle(cornerRadius: Theme.corner(1)).fill(Theme.amber).frame(width: 6, height: 6).rotationEffect(.degrees(45))
          if !compact { Text("\(activity.needsInput)").font(Theme.mono(9.5)).foregroundStyle(Theme.amber) }
        }
        .help("\(activity.needsInput) waiting for input")
      }
      if activity.unread > 0 {
        ChromeBadge(text: "\(activity.unread)", color: Theme.accent)
          .help("\(activity.unread) unread notifications")
      }
    }
    .fixedSize()
  }
}

/// Context menu shared by the switcher, its rows and the grouped sidebar's project headers.
struct ProjectContextMenu: View {
  @Environment(AppModel.self) private var model
  let project: Project

  var body: some View {
    let current = model.projects.first { $0.id == project.id } ?? project
    if current.id != model.activeProjectID {
      Button("Switch to Project") { model.switchProject(current.id) }
    }
    Button("New Thread") { model.newThreadProject = current }
    Button("New Group…") { model.threadGroupEditor = ThreadGroupEditRequest(projectID: current.id) }
    Button("Session Board") { model.openKanban(current) }
    Button("GitHub Issues & PRs") { model.openGitHub(current) }
    Button("Refresh GitHub") { model.refreshGitHub(current) }
    Divider()
    Menu("Color") {
      ForEach(ProjectColors.keys, id: \.self) { key in
        Button {
          model.setProjectColor(current, key)
        } label: {
          checkLabel(key.capitalized, checked: ProjectColors.key(for: current) == key)
        }
      }
    }
    Menu("Default Agent") {
      Button {
        model.setProjectDefaultAgent(current, nil)
      } label: {
        let fallback = model.preferredAgent(for: current, includeProjectDefault: false)
        let label = "Use App Preference (\(model.config.agent(fallback)?.name ?? "none"))"
        checkLabel(label, checked: current.defaultAgent == nil)
      }
      Divider()
      ForEach(model.availableAgents) { a in
        Button {
          model.setProjectDefaultAgent(current, a.id)
        } label: {
          checkLabel(a.name, checked: current.defaultAgent == a.id)
        }
      }
    }
    Button("New Worktree Setup…") { model.worktreeSetupEditor = current }
    Divider()
    Button("Rename…") { model.beginProjectRename(current) }
    Button("Move Up") { withAnimation(Theme.snappy) { model.moveProject(current, by: -1) } }
      .disabled(model.projects.first?.id == current.id)
    Button("Move Down") { withAnimation(Theme.snappy) { model.moveProject(current, by: 1) } }
      .disabled(model.projects.last?.id == current.id)
    Divider()
    Button("Copy Path") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(current.path, forType: .string)
    }
    Button("Reveal in Finder") {
      NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: current.path)
    }
    Divider()
    Button("Remove Project…", role: .destructive) { model.pendingProjectRemoval = current }
  }

  @ViewBuilder private func checkLabel(_ title: String, checked: Bool) -> some View {
    if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
  }
}
