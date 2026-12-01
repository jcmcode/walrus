import SwiftUI
import WalrusCore

struct ThreadGroupEditRequest: Identifiable {
  let id = UUID()
  let projectID: UUID
  var group: ThreadGroup?
  var initialThreads: Set<UUID> = []
  var anchor: UUID?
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
    _selected = State(initialValue: request.group?.threadIDs ?? request.initialThreads)
  }

  var body: some View {
    if let project = model.projects.first(where: { $0.id == request.projectID }) {
      let threads = model.threads(in: project)
      let validName = project.canNameThreadGroup(name, editing: request.group?.id)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(request.group == nil ? "New Group" : "Edit Group")
            .font(Theme.ui(15, .semibold))
          Spacer()
          Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        TextField("Group name", text: $name)
          .focused($nameFocused)
        if !validName && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text("This project already has a group with that name.")
            .font(Theme.ui(11)).foregroundStyle(Theme.amber)
        }
        if !threads.isEmpty {
          Text("Threads").font(Theme.ui(12, .semibold))
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
              ForEach(threads) { thread in
                Toggle(isOn: Binding(get: { selected.contains(thread.id) }, set: { checked in
                  if checked { selected.insert(thread.id) } else { selected.remove(thread.id) }
                })) {
                  HStack {
                    Text(thread.title).lineLimit(1)
                    Spacer()
                    Group {
                      if let source = project.group(containing: thread.id), source.id != request.group?.id {
                        Label(source.name, systemImage: "rectangle.stack")
                      } else {
                        Text(thread.branch ?? model.config.agent(thread.agent)?.name ?? thread.agent)
                      }
                    }
                    .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
                  }
                }
                .toggleStyle(.checkbox)
                .help(thread.cwd)
              }
            }
            .padding(6)
          }
          .frame(height: min(CGFloat(threads.count) * 26 + 8, 240))
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        HStack {
          Spacer()
          Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
          Button(request.group == nil ? "Create Group" : "Save") {
            model.editSidebar(in: project.id) {
              $0.saveThreadGroup(id: request.group?.id, name: name, selected: selected,
                threads: model.threads, at: request.anchor)
            }
            dismiss()
          }
          .keyboardShortcut(.defaultAction)
          .disabled(!validName)
        }
      }
      .font(Theme.ui(12))
      .foregroundStyle(Theme.text)
      .padding(18)
      .frame(width: 400)
      .background(Theme.sidebar)
      .onAppear { nameFocused = true }
    }
  }
}
