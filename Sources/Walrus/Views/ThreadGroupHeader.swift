import SwiftUI
import WalrusCore

struct ThreadGroupHeader: View {
  @Environment(AppModel.self) private var model
  let projectID: UUID
  let group: ThreadGroup?
  let count: Int
  let filtering: Bool
  @State private var targeted = false

  var body: some View {
    HStack(spacing: 5) {
      if let group {
        Button {
          model.editSidebar(in: projectID) { $0.setThreadGroupCollapsed(group.id, !group.collapsed) }
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "chevron.right")
              .font(.system(size: 8, weight: .bold))
              .rotationEffect(.degrees(group.collapsed && !filtering ? 0 : 90))
              .frame(width: 10)
            title(group.name)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(filtering)
        .accessibilityValue(group.collapsed && !filtering ? "Collapsed" : "Expanded")
        Menu {
          groupActions(group)
        } label: {
          Image(systemName: "ellipsis").frame(width: 18, height: 16)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Options for \(group.name)")
      } else {
        title("Ungrouped")
        Spacer()
      }
    }
    .font(Theme.ui(11.5, .medium))
    .foregroundStyle(Theme.textMuted)
    .padding(.horizontal, 6).padding(.vertical, 3)
    .background(targeted ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .contentShape(Rectangle())
    .contextMenu { if let group { groupActions(group) } }
    .dropDestination(for: SessionDrag.self) { sessions, _ in
      guard sessions.count == 1, let id = sessions.first?.id else { return false }
      return model.moveThread(id, toGroup: group?.id, in: projectID)
    } isTargeted: { targeted = $0 }
  }

  private func title(_ name: String) -> some View {
    HStack(spacing: 5) {
      Text(name).lineLimit(1)
      Text("\(count)").font(Theme.mono(10)).foregroundStyle(Theme.textFaint)
    }
  }

  @ViewBuilder private func groupActions(_ group: ThreadGroup) -> some View {
    Button("Edit Group…") {
      model.threadGroupEditor = ThreadGroupEditRequest(projectID: projectID, group: group)
    }
    Button("Remove Group and Keep Threads") {
      model.editSidebar(in: projectID) { $0.removeThreadGroup(group.id) }
    }
  }
}
