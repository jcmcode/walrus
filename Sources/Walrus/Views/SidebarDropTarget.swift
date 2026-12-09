import SwiftUI
import WalrusCore

struct SidebarMemberFrames: PreferenceKey {
  static let defaultValue: [UUID: CGRect] = [:]
  static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

enum SidebarPlacement: Equatable {
  case moveGroup(after: Bool)
  case moveThread(UUID, after: Bool, edge: CGFloat)
  case newGroup, joinGroup
}

/// One native destination per bubble or loose row lets both drag types reach the same pixels.
/// Member bounds are measured in the bubble's coordinate space so scrolling doesn't shift a drop.
struct SidebarDropTarget: ViewModifier, DropDelegate {
  @Environment(AppModel.self) private var model
  let projectID: UUID
  let section: SidebarThreadSection
  @State private var height: CGFloat = 0
  @State private var members: [UUID: CGRect] = [:]
  let drag: DragPreview<SidebarPlacement>

  private var project: Project? { model.projects.first { $0.id == projectID } }
  private var preview: SidebarPlacement? { drag.target?.id == section.id ? drag.target?.zone : nil }

  func body(content: Content) -> some View {
    content
      .coordinateSpace(name: section.id)
      .onPreferenceChange(SidebarMemberFrames.self) { if members != $0 { members = $0 } }
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if height != $0 { height = $0 } }
      .overlay(alignment: .top) {
        switch preview {
        case .moveGroup(let after): insertionLine(at: after ? height : 0)
        case .moveThread(_, _, let edge): insertionLine(at: edge)
        case .newGroup:
          Label("Group together", systemImage: "rectangle.stack.badge.plus")
            .font(Theme.ui(10.5, .semibold)).foregroundStyle(Theme.accent)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Theme.panel, in: Capsule())
            .frame(maxHeight: .infinity)
            .allowsHitTesting(false)
        case .joinGroup:
          RoundedRectangle(cornerRadius: Theme.corner(10), style: .continuous)
            .strokeBorder(Theme.accent, lineWidth: 2).allowsHitTesting(false)
        case nil: EmptyView()
        }
      }
      .onDrop(of: [.walrusSession, .walrusThreadGroup], delegate: self)
  }

  private func insertionLine(at y: CGFloat) -> some View {
    Capsule().fill(Theme.accent).frame(height: 2)
      .offset(y: max(0, min(height - 2, y - 1))).allowsHitTesting(false)
  }

  private func placement(_ info: DropInfo) -> SidebarPlacement? {
    let y = info.location.y
    if info.hasItemsConforming(to: [.walrusThreadGroup]) {
      if let source = ThreadGroupDrag.source, source.project != projectID || source.group == section.id { return nil }
      return .moveGroup(after: y >= height / 2)
    }
    let source = SessionDrag.source
    if let source {
      guard source != section.id, let thread = model.threadInfo(for: source), thread.projectID == projectID,
        !thread.archived, !thread.isSubagent, !thread.isHidden else { return nil }
    }
    if let group = section.group {
      if let (id, rect) = members.first(where: { $0.value.contains(info.location) }) {
        if source == id { return nil }
        let after = y >= rect.midY
        return .moveThread(id, after: after, edge: after ? rect.maxY : rect.minY)
      }
      // A pinned member sits in the block above: dropping it on its own group takes it back there.
      if let source, group.threadIDs.contains(source), project?.isPinned(source) != true { return nil }
      return .joinGroup
    }
    if y < 9 { return .moveThread(section.id, after: false, edge: 0) }
    if y > height - 9 { return .moveThread(section.id, after: true, edge: height) }
    // A pinned row that already has a group cannot seed a new one, so its middle is a move too.
    if project?.canStartGroup(onto: section.id) == false {
      let after = y >= height / 2
      return .moveThread(section.id, after: after, edge: after ? height : 0)
    }
    return .newGroup
  }

  private func update(_ info: DropInfo) {
    drag.show(placement(info), on: section.id)
  }

  func dropEntered(info: DropInfo) { update(info) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    update(info)
    return DropProposal(operation: preview == nil ? .forbidden : .move)
  }
  func dropExited(info: DropInfo) { drag.exit(section.id) }
  func performDrop(info: DropInfo) -> Bool {
    let proposed = placement(info)
    drag.clear()
    guard let action = proposed else { return false }
    if case .moveGroup(let after) = action {
      guard let item = info.itemProviders(for: [.walrusThreadGroup]).first else { return false }
      _ = item.loadTransferable(type: ThreadGroupDrag.self) { result in
        guard case .success(let group) = result else { return }
        Task { @MainActor in
          model.editSidebar(in: projectID) {
            $0.moveThreadGroup(group.id, relativeTo: section.id, after: after, threads: model.threads)
          }
        }
      }
    } else {
      guard let item = info.itemProviders(for: [.walrusSession]).first else { return false }
      _ = item.loadTransferable(type: SessionDrag.self) { result in
        guard case .success(let session) = result else { return }
        Task { @MainActor in
          switch action {
          case .newGroup: _ = model.beginGroup(dragging: session.id, onto: section.id)
          case .joinGroup:
            guard let thread = model.threadInfo(for: session.id) else { return }
            model.editSidebar(in: projectID) { $0.dropThread(thread, onGroup: section.id) }
          case .moveThread(let target, let after, _):
            model.editSidebar(in: projectID) {
              $0.moveThread(session.id, relativeTo: target, after: after, threads: model.threads)
            }
          case .moveGroup: break
          }
        }
      }
    }
    return true
  }
}
