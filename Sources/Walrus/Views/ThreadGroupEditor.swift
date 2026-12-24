import SwiftUI
import WalrusCore

struct ThreadGroupEditRequest: Identifiable {
  enum Action {
    case create, edit(ThreadGroup), addThreads(ThreadGroup)
  }

  let id = UUID()
  let projectID: UUID
  var action: Action = .create
  var initialThreads: Set<UUID> = []
  var anchor: UUID?

  var group: ThreadGroup? {
    switch action {
    case .create: nil
    case .edit(let group), .addThreads(let group): group
    }
  }

  var addingThreads: Bool {
    if case .addThreads = action { return true }
    return false
  }
}

struct ThreadGroupEditor: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @FocusState private var nameFocused: Bool
  let request: ThreadGroupEditRequest
  @State private var name: String
  @State private var selected: Set<UUID>

  init(request: ThreadGroupEditRequest) {
    self.request = request
    _name = State(initialValue: request.group?.name ?? "")
    _selected = State(initialValue: request.addingThreads ? [] : request.group?.threadIDs ?? request.initialThreads)
  }

  var body: some View {
    if let project = model.projects.first(where: { $0.id == request.projectID }) {
      let group = project.threadGroups?.first { $0.id == request.group?.id }
      let active = model.threads(in: project)
      let adding = request.addingThreads
      let threads = adding ? active.filter { group?.threadIDs.contains($0.id) == false } : active
      let count = adding ? threads.filter { selected.contains($0.id) }.count : 0
      let validName = project.canNameThreadGroup(name, editing: request.group?.id)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(sheetTitle(group)).font(Theme.ui(15, .semibold))
          Spacer()
          Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        if !adding {
          TextField("Group name", text: $name)
            .focused($nameFocused)
          if !validName && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("This project already has a group with that name.")
              .font(Theme.ui(11)).foregroundStyle(Theme.amber)
          }
        }
        if !threads.isEmpty {
          if !adding { Text("Threads").font(Theme.ui(12, .semibold)) }
          ThreadGroupChecklist(project: project, groupID: request.group?.id, threads: threads, selected: $selected)
        } else if adding {
          Text(active.isEmpty ? "This project has no active threads." : "All active threads in this project are already in the group.")
            .foregroundStyle(Theme.textMuted)
        }
        HStack {
          Spacer()
          Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
          Button(commitTitle(count)) {
            model.editSidebar(in: project.id) { current in
              if case .addThreads(let destination) = request.action {
                current.addThreads(selected, toGroup: destination.id, threads: model.threads)
              } else {
                current.saveThreadGroup(id: request.group?.id, name: name, selected: selected,
                  threads: model.threads, at: request.anchor)
              }
            }
            dismiss()
          }
          .keyboardShortcut(.defaultAction)
          .disabled(adding ? count == 0 : !validName)
        }
      }
      .font(Theme.ui(12))
      .foregroundStyle(Theme.text)
      .padding(18)
      .frame(width: 400)
      .background(Theme.sidebar)
      .onAppear { nameFocused = !adding }
      .onChange(of: group == nil && request.group != nil, initial: true) { _, removed in
        if removed { dismiss() }
      }
    } else {
      Color.clear.onAppear { dismiss() }
    }
  }

  private func sheetTitle(_ current: ThreadGroup?) -> String {
    switch request.action {
    case .create: "New Group"
    case .edit: "Edit Group"
    case .addThreads(let group): "Add Threads to “\(current?.name ?? group.name)”"
    }
  }

  private func commitTitle(_ count: Int) -> String {
    switch (request.action, count) {
    case (.create, _): "Create Group"
    case (.edit, _): "Save"
    case (.addThreads, 0): "Add Threads"
    case (.addThreads, 1): "Add 1 Thread"
    case (.addThreads, _): "Add \(count) Threads"
    }
  }
}

private struct ThreadGroupChecklist: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let groupID: UUID?
  let threads: [ThreadInfo]
  @Binding var selected: Set<UUID>
  @State private var query = ""

  var body: some View {
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let visible = search.isEmpty ? threads : threads.filter {
      $0.title.localizedCaseInsensitiveContains(search) || $0.branch?.localizedCaseInsensitiveContains(search) == true
    }
    VStack(alignment: .leading, spacing: 6) {
      if threads.count > 6 || !query.isEmpty {
        TextField("Find a thread by name or branch", text: $query)
      }
      ScrollView {
        // Eager: tens of rows at most, and lazy stacks of rows like these are what kept
        // re-laying themselves out (see TranscriptLayout).
        VStack(alignment: .leading, spacing: 8) {
          ForEach(visible) { thread in
            Toggle(isOn: Binding(get: { selected.contains(thread.id) }, set: { checked in
              if checked { selected.insert(thread.id) } else { selected.remove(thread.id) }
            })) {
              HStack {
                Text(thread.title).lineLimit(1)
                Spacer()
                Group {
                  if let source = project.group(containing: thread.id), source.id != groupID {
                    Label("From \(source.name)", systemImage: "rectangle.stack")
                  } else {
                    Text(thread.branch ?? model.config.agent(thread.agent)?.name ?? thread.agent)
                  }
                }
                .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
              }
            }
            .toggleStyle(.checkbox)
            .help(model.folder(of: thread))
          }
        }
        .padding(6)
      }
      .frame(height: min(CGFloat(threads.count) * 26 + 8, 240))
      .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay {
        if visible.isEmpty { Text("No matching threads").foregroundStyle(Theme.textMuted) }
      }
    }
  }
}
