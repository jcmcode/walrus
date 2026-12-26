import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

extension UTType {
  static let walrusThreadGroup = UTType(exportedAs: "dev.jcmcode.walrus.thread-group", conformingTo: .data)
}

struct ThreadGroupDrag: Codable, Transferable {
  let id: UUID
  @MainActor static var source: (group: UUID, project: UUID)?

  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusThreadGroup).visibility(.ownProcess)
  }
}

struct ThreadGroupBubble<Rows: View>: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let group: ThreadGroup
  let count: Int
  let filtering: Bool
  let previousSection: UUID?
  let nextSection: UUID?
  let onDragStart: () -> Void
  @ViewBuilder let rows: () -> Rows

  var body: some View {
    let tint = Theme.projectColor(group.colorKey)
    let shape = RoundedRectangle(cornerRadius: Theme.corner(10), style: .continuous)
    let expanded = filtering || !group.collapsed
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Button {
          guard !filtering else { return }
          model.editSidebar(in: project.id) { $0.setThreadGroupCollapsed(group.id, !group.collapsed) }
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "chevron.right")
              .font(.system(size: 8, weight: .bold))
              .rotationEffect(.degrees(group.collapsed && !filtering ? 0 : 90))
            Text(group.name).font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.textDim).lineLimit(1)
            Text("\(count)").font(Theme.mono(10))
            Spacer(minLength: 2)
            Image(systemName: "line.3.horizontal").font(.system(size: 9))
          }
          .padding(.vertical, 4)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(group.collapsed && !filtering ? "Collapsed" : "Expanded")
        .help("Drag to move \(group.name)")
        .draggable({
          ThreadGroupDrag.source = (group.id, project.id)
          onDragStart()
          return ThreadGroupDrag(id: group.id)
        }()) {
          Text(group.name).font(Theme.ui(12, .semibold)).padding(8)
            .background(Theme.panel, in: shape)
        }
        if !expanded { addThreadsButton(compact: true) }
        Menu {
          groupActions
        } label: {
          Image(systemName: "ellipsis").frame(width: 18, height: 18)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Options for \(group.name)")
      }
      .foregroundStyle(Theme.textMuted)
      .padding(.horizontal, 4)
      .contentShape(Rectangle())
      .contextMenu { groupActions }
      if expanded {
        rows()
        addThreadsButton(compact: false)
          .padding(.leading, 4)
      }
    }
    .padding(4)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(tint.opacity(0.06), in: shape)
    .overlay { shape.strokeBorder(tint.opacity(0.38)).allowsHitTesting(false) }
    .contentShape(shape)
  }

  private func addThreadsButton(compact: Bool) -> some View {
    Button {
      model.threadGroupEditor = ThreadGroupEditRequest(projectID: project.id, action: .addThreads(group))
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "plus").font(.system(size: 9, weight: .semibold))
        // Only the plus in the header, which leaves the group's name room.
        if !compact { Text("Add Threads…") }
      }
      .fixedSize(horizontal: true, vertical: false)
      .font(Theme.ui(10.5, .medium))
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 4).padding(.vertical, 3)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Add threads to \(group.name)")
    .help("Choose threads to add to \(group.name)")
  }

  @ViewBuilder private var groupActions: some View {
    Button("Edit Group…") {
      model.threadGroupEditor = ThreadGroupEditRequest(projectID: project.id, action: .edit(group))
    }
    Button("Move Group Up") { move(relativeTo: previousSection, after: false) }
      .disabled(previousSection == nil)
    Button("Move Group Down") { move(relativeTo: nextSection, after: true) }
      .disabled(nextSection == nil)
    Divider()
    Button("Remove Group and Keep Threads") {
      model.editSidebar(in: project.id) { $0.removeThreadGroup(group.id) }
    }
  }

  private func move(relativeTo neighbor: UUID?, after: Bool) {
    guard let neighbor else { return }
    model.editSidebar(in: project.id) {
      $0.moveThreadGroup(group.id, relativeTo: neighbor, after: after, threads: model.threads)
    }
  }
}
