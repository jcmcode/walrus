import SwiftUI
import WalrusCore

/// The collapsed sidebar keeps every project's open threads within one click.
struct SessionRail: View {
  @Environment(AppModel.self) private var model
  static let width: CGFloat = 48

  var body: some View {
    let projects = model.projects.compactMap { project in
      let sections = project.sidebarSections(ordered: model.threads(in: project), matching: "")
        .filter { !$0.threads.isEmpty }
      return sections.isEmpty ? nil : (project: project, sections: sections)
    }
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 4) {
            ForEach(projects, id: \.project.id) { entry in
              if entry.project.id != projects.first?.project.id {
                Rectangle().fill(Theme.borderStrong)
                  .frame(width: 28, height: 1).padding(.vertical, 5)
                  .accessibilityHidden(true)
              }
              ForEach(entry.sections) { section in
                buttons(for: section, in: entry.project)
              }
            }
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
        .onChange(of: model.selection, initial: true) { _, id in
          if let id { proxy.scrollTo(id) }
        }
      }
      if let project = model.newThreadTarget {
        ChromeIconButton(symbol: "plus", help: "New thread in \(project.name) (⌘N)") {
          model.newThreadProject = project
        }
        .accessibilityLabel("New thread in \(project.name)")
        .padding(.vertical, 6)
      }
    }
    .frame(width: Self.width)
    .themedSurface(Theme.isGlass ? .floating : .sidebar,
      in: RoundedRectangle(cornerRadius: Theme.isGlass ? Theme.floatingRadius : 0, style: .continuous))
    .padding(Theme.isGlass ? Theme.floatingInset : 0)
  }

  @ViewBuilder private func buttons(for section: SidebarThreadSection, in project: Project) -> some View {
    let rows = ForEach(section.threads) { thread in
      RailThreadButton(thread: thread, project: project, group: section.group)
        .id(thread.id)
    }
    if let group = section.group {
      let tint = Theme.projectColor(group.colorKey)
      let band = RoundedRectangle(cornerRadius: 17, style: .continuous)
      VStack(spacing: 0) { rows }
        .padding(.vertical, 2)
        .background(tint.opacity(0.16), in: band)
        .overlay { band.strokeBorder(tint.opacity(0.42)).allowsHitTesting(false) }
    } else {
      rows
    }
  }
}

private struct RailThreadButton: View {
  @Environment(AppModel.self) private var model
  @State private var hovered = false
  let thread: ThreadInfo
  let project: Project
  let group: ThreadGroup?

  var body: some View {
    let selected = model.selection == thread.id && model.githubProject == nil && model.openRambleID == nil
    let status = model.status(of: thread)
    let details = details(status: status)
    Button {
      model.selection = thread.id
    } label: {
      AgentLogo(agent: thread.agent, size: 16)
        .frame(width: 29, height: 29)
        .background(selected || hovered ? Theme.selected : Theme.panel, in: Circle())
        .overlay {
          Circle().strokeBorder(selected ? Theme.accent : (hovered ? Theme.textMuted : Theme.borderStrong),
            lineWidth: selected ? 2 : 1)
        }
        .overlay(alignment: .bottomTrailing) {
          if status != .idle {
            Circle().fill(StatusDot.color(for: status))
              .frame(width: 8, height: 8)
              .overlay { Circle().strokeBorder(Theme.panel, lineWidth: 1) }
          }
        }
        .frame(width: 38, height: 36)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(details)
    .accessibilityLabel(details)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func details(status: ThreadStatus) -> String {
    let agent = model.config.agent(thread.agent)?.name ?? thread.agent
    var lines = [thread.title, "Project · \(project.name)"]
    if let group { lines.append("Group · \(group.name)") }
    let path = thread.isWorktree ? thread.effectiveWorktreePath : thread.cwd
    let folder = (path as NSString).abbreviatingWithTildeInPath
    lines.append(thread.isWorktree ? "Worktree · \(folder)" : "Folder · \(folder)")
    if let branch = thread.branch, !branch.isEmpty { lines.append("Branch · \(branch)") }
    lines.append("\(agent) · \(threadStatusLabel(status))")
    return lines.joined(separator: "\n")
  }
}
