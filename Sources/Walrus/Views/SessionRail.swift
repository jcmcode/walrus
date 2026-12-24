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
      // With the column away this is the only thing to see that leads to the files. In Code view
      // they are on the right, with a button there.
      if !model.showingCode, !model.projects.isEmpty {
        ChromeIconButton(symbol: "folder", help: "Files (⇧⌘E)") { model.showFiles() }
          .accessibilityLabel("Files")
          .padding(.top, 6)
        Rectangle().fill(Theme.borderStrong).frame(width: 28, height: 1).padding(.top, 6)
          .accessibilityHidden(true)
      }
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
        let title = AppModel.newSessionTitle(unified: model.config.unifiedByDefault)
        ChromeIconButton(symbol: "plus", help: "\(title) in \(project.name) (⌘N)") {
          model.newThreadProject = project
        }
        .accessibilityLabel("\(title) in \(project.name)")
        .contextMenu { NewSessionMenuItems(project: project) }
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
    let selected = model[selected: thread.id] && model.githubProject == nil && model.openRambleID == nil
    let status = model.status(of: thread)
    let details = details(status: status)
    Button {
      hovered = false
      model.selection = thread.id
    } label: {
      ChatLogo(thread: thread, size: 16)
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
        .overlay(alignment: .topTrailing) {
          if model[unread: thread.id] {
            Circle().fill(Theme.accent)
              .frame(width: 8, height: 8)
              .overlay { Circle().strokeBorder(Theme.panel, lineWidth: 1) }
          }
        }
        .overlay(alignment: .topLeading) {
          if model.isRemote(thread) {
            Image(systemName: DeviceBadge.symbol)
              .font(.system(size: 7.5, weight: .semibold))
              .foregroundStyle(Theme.textDim)
              .frame(width: 13, height: 13)
              .background(Theme.panel, in: Circle())
              .overlay { Circle().strokeBorder(Theme.borderStrong, lineWidth: 0.75) }
              .offset(x: -2, y: -2)
          }
        }
        .frame(width: 38, height: 36)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .anchorPreference(key: RailHoverKey.self, value: .bounds) { bounds in
      hovered ? RailHover(details: details, bounds: bounds) : nil
    }
    .accessibilityLabel(details.accessibilityLabel)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func details(status: ThreadStatus) -> RailThreadDetails {
    let agent = model.agentName(thread.agent)
    var fields = [(label: "Project", value: project.name)]
    if let group { fields.append(("Group", group.name)) }
    if let device = model.deviceLabel(thread) { fields.append(("Runs on", device)) }
    let folder = thread.isWorktree
      ? (thread.effectiveWorktreePath as NSString).abbreviatingWithTildeInPath : model.isRemote(thread) ? model.folder(of: thread) : model.displayPlace(thread)
    fields.append((thread.isWorktree ? "Worktree" : "Folder", folder))
    if let branch = thread.branch, !branch.isEmpty { fields.append(("Branch", branch)) }
    return RailThreadDetails(title: thread.title, fields: fields, agentStatus: "\(agent) · \(threadStatusLabel(status))")
  }
}

private struct RailThreadDetails {
  let title: String
  let fields: [(label: String, value: String)]
  let agentStatus: String

  var accessibilityLabel: String {
    ([title] + fields.map { "\($0.label) · \($0.value)" } + [agentStatus]).joined(separator: "\n")
  }
}

private struct RailHover {
  let details: RailThreadDetails
  let bounds: Anchor<CGRect>
}

private enum RailHoverKey: PreferenceKey {
  static let defaultValue: RailHover? = nil
  static func reduce(value: inout RailHover?, nextValue: () -> RailHover?) {
    if let next = nextValue() { value = next }
  }
}

/// Read preferences from the rail alone so laying out the transcript never needs to
/// traverse its descendants looking for a hovered rail button.
struct SessionRailHoverOverlay: ViewModifier {
  static let workspace = "walrus-rail-workspace"

  func body(content: Content) -> some View {
    content.overlayPreferenceValue(RailHoverKey.self) { hover in
      if let hover {
        GeometryReader { proxy in
          let button = proxy[hover.bounds]
          let x = button.maxX + 12
          let right = proxy.bounds(of: .named(Self.workspace))?.maxX ?? proxy.size.width
          if button.maxY > 0, button.minY < proxy.size.height, x < right {
            card(hover.details, width: min(320, right - x))
              .alignmentGuide(.top) { card in
                let bottomLimit = proxy.size.height - card.height - 4
                return -max(4, min(button.midY - card.height / 2, bottomLimit))
              }
              .frame(maxHeight: .infinity, alignment: .top)
              .offset(x: x)
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
  }

  private func card(_ details: RailThreadDetails, width: CGFloat) -> some View {
    let shape = RoundedRectangle(cornerRadius: Theme.corner(8), style: .continuous)
    return VStack(alignment: .leading, spacing: 7) {
      Text(verbatim: details.title)
        .font(Theme.ui(13, .semibold)).foregroundStyle(Theme.text)
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
        ForEach(details.fields, id: \.label) { field in
          GridRow {
            Text(verbatim: field.label).foregroundStyle(Theme.textMuted).fixedSize()
            Text(verbatim: field.value).foregroundStyle(Theme.text)
          }
        }
      }
      Text(verbatim: details.agentStatus).foregroundStyle(Theme.textMuted)
    }
    .font(Theme.ui(11.5))
    .padding(11)
    .frame(width: width, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .themedSurface(.popover, in: shape)
    .overlay { shape.strokeBorder(Theme.borderStrong) }
    .shadow(color: Theme.floatShadow(0.32), radius: 6, y: 2)
  }
}
