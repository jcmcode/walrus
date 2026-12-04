import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

struct ProjectKanbanButton: View {
  @Environment(AppModel.self) private var model
  let project: Project
  var onOpen: () -> Void = {}
  static let symbol = "rectangle.split.3x1"

  var body: some View {
    ChromeIconButton(
      symbol: Self.symbol, help: "Open session board for \(project.name)",
      active: model.kanbanProject == project.id, size: 20, iconSize: 11
    ) {
      onOpen()
      model.openKanban(project)
    }
    .accessibilityLabel("Session board for \(project.name)")
    .fixedSize()
  }
}

struct SessionKanbanView: View {
  @Environment(AppModel.self) private var model
  let project: Project
  @State private var drag = DragPreview<Int>()
  @State private var renaming: ThreadInfo?
  @State private var title = ""

  var body: some View {
    let columns = project.kanbanColumns(threads: model.kanbanThreads(in: project), status: model.status(of:))
    VStack(spacing: 0) {
      header
      Hairline()
      GeometryReader { geometry in
        let spacing: CGFloat = 12
        let inset: CGFloat = 16
        let width = max(192, (geometry.size.width - 2 * inset - 3 * spacing) / 4)
        ScrollView(.horizontal) {
          HStack(spacing: spacing) {
            ForEach(SessionKanbanColumn.allCases, id: \.self) { column in
              KanbanLane(project: project, column: column, threads: columns[column] ?? [], drag: drag) { thread in
                title = thread.title
                renaming = thread
              }
              .frame(width: width)
            }
          }
          .padding(inset)
          .frame(height: geometry.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
    }
    .onDisappear { drag.clear() }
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

  private var header: some View {
    HStack(spacing: 9) {
      Image(systemName: ProjectKanbanButton.symbol)
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(Theme.projectColor(project))
      Text("Session Board")
        .font(Theme.ui(15, .semibold))
        .foregroundStyle(Theme.text)
        .fixedSize()
      Text(project.name)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(project.name)
      Spacer(minLength: 0)
      ChromeIconButton(symbol: "xmark", help: "Close session board (Esc)") {
        model.kanbanProject = nil
      }
      .accessibilityLabel("Close session board")
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }
}

private extension SessionKanbanColumn {
  var title: String {
    switch self {
    case .ready: "Ready"
    case .working: "Working"
    case .needsInput: "Needs Input"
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
  let id: UUID
  let projectID: UUID
  let column: SessionKanbanColumn

  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusKanbanCard).visibility(.ownProcess)
  }
}

private struct KanbanLane: View, DropDelegate {
  @Environment(AppModel.self) private var model
  let project: Project
  let column: SessionKanbanColumn
  let threads: [ThreadInfo]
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
          .font(Theme.mono(11))
          .foregroundStyle(Theme.textMuted)
          .accessibilityLabel("\(threads.count) sessions")
      }
      .padding(.horizontal, 12)
      .frame(height: 36)
      Hairline()
      GeometryReader { viewport in
        ScrollView {
          // The cards have a fixed height. The insertion slot follows the scroll content
          // coordinates and needs no row measurements or changes to the layout during a drag.
          LazyVStack(spacing: spacing) {
            ForEach(threads) { thread in
              KanbanCard(project: project, column: column, thread: thread, onRename: onRename)
                .draggable(KanbanCardDrag(id: thread.id, projectID: project.id, column: column)) {
                  Text(thread.title)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .padding(10)
                    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
                }
            }
            if threads.isEmpty {
              Text("No sessions")
                .font(Theme.ui(11))
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 42)
            }
          }
          .padding(inset)
          .frame(minHeight: viewport.size.height, alignment: .top)
          .contentShape(Rectangle())
          .overlay(alignment: .top) {
            if let target = drag.target, target.id == dropID {
              Capsule().fill(Theme.accent)
                .frame(height: 2)
                .padding(.horizontal, inset)
                .offset(y: inset + CGFloat(target.zone) * stride - spacing / 2)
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
      RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.border)
        .allowsHitTesting(false)
    }
  }

  private func slot(at y: CGFloat) -> Int {
    min(threads.count, max(0, Int(((y - inset) / stride).rounded())))
  }

  func dropEntered(info: DropInfo) { drag.show(slot(at: info.location.y), on: dropID) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    drag.show(slot(at: info.location.y), on: dropID)
    return DropProposal(operation: .move)
  }
  func dropExited(info: DropInfo) { drag.exit(dropID) }

  func performDrop(info: DropInfo) -> Bool {
    let index = slot(at: info.location.y)
    let anchor = index < threads.count ? threads[index].id : nil
    drag.clear()
    guard let item = info.itemProviders(for: [.walrusKanbanCard]).first else { return false }
    _ = item.loadTransferable(type: KanbanCardDrag.self) { result in
      guard case .success(let payload) = result, payload.projectID == project.id else { return }
      Task { @MainActor in
        guard model.kanbanProject == project.id else { return }
        model.moveKanbanThread(payload.id, in: project, from: payload.column, to: column, before: anchor)
      }
    }
    return true
  }
}

private struct KanbanCard: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let column: SessionKanbanColumn
  let thread: ThreadInfo
  let onRename: (ThreadInfo) -> Void
  @State private var hovered = false
  static let height: CGFloat = 92

  private var pinned: Bool { project.kanban?.overrides[thread.id] != nil }

  var body: some View {
    let status = thread.archived ? .idle : model.status(of: thread)
    Button {
      model.selection = thread.id
    } label: {
      VStack(alignment: .leading, spacing: 5) {
        Text(thread.title)
          .font(Theme.ui(12.5, .semibold))
          .foregroundStyle(Theme.text)
          .lineLimit(2, reservesSpace: true)
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .padding(.trailing, 20)
        HStack(spacing: 5) {
          AgentLogo(agent: thread.agent, size: 12)
          Text(model.config.agent(thread.agent)?.name ?? thread.agent)
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textDim)
            .lineLimit(1)
        }
        HStack(spacing: 5) {
          Circle()
            .fill(StatusDot.color(for: status))
            .frame(width: 6, height: 6)
          Text(statusTitle(status))
            .foregroundStyle(Theme.textDim)
            .lineLimit(1)
          Spacer(minLength: 0)
          Text(thread.updated, format: .relative(presentation: .numeric, unitsStyle: .narrow))
            .lineLimit(1)
            .foregroundStyle(Theme.textMuted)
            .accessibilityLabel("Last updated \(thread.updated.formatted(.relative(presentation: .named)))")
        }
        .font(Theme.ui(10.5))
      }
      .padding(10)
      .frame(height: Self.height, alignment: .topLeading)
      .background(hovered ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .overlay {
        RoundedRectangle(cornerRadius: Theme.radiusLarge)
          .strokeBorder(hovered ? Theme.borderStrong : Theme.border)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the session")
    .onHover { hovered = $0 }
    .overlay(alignment: .topTrailing) {
      Menu {
        Button("Rename…") { onRename(thread) }
        Menu("Move to") {
          ForEach(SessionKanbanColumn.allCases.filter { $0 != column }, id: \.self) { target in
            Button(target.title) { model.moveKanbanThread(thread.id, in: project, from: column, to: target) }
          }
        }
        if pinned {
          Button("Follow Live Status") {
            model.editSidebar(in: project.id) { $0.followKanbanStatus(thread.id) }
          }
        } else {
          Button("Keep in \(column.title)") {
            if let latest = model.threadInfo(for: thread.id) {
              model.editSidebar(in: project.id) { $0.pinKanbanThread(latest, to: column) }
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

  private func statusTitle(_ status: ThreadStatus) -> String {
    if thread.archived { return "Archived" }
    if thread.terminalHandoff == true && status == .idle { return "Terminal UI" }
    return threadStatusLabel(status)
  }
}
