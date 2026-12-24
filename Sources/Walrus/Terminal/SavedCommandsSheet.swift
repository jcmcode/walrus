import SwiftUI
import WalrusCore

struct SavedCommandsRequest: Identifiable {
  let id = UUID()
  let project: Project
  /// "Save Command…": starts on a new, empty row.
  let adding: Bool
}

/// The user's own commands for a project's terminal: add, change, delete.
struct SavedCommandsSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  @State private var rows: [Row]
  @FocusState private var focused: UUID?

  struct Row: Identifiable {
    var id = UUID()
    var name = ""
    var line = ""
  }

  init(request: SavedCommandsRequest) {
    project = request.project
    let saved = (request.project.terminalCommands?.saved ?? []).map { Row(id: $0.id, name: $0.name ?? "", line: $0.line) }
    _rows = State(initialValue: saved + (request.adding || saved.isEmpty ? [Row()] : []))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Saved Commands").font(Theme.ui(15, .semibold))
        Spacer()
        Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
      Text("Offered in the terminal panel’s Run menu for this project. Kept in Walrus on this Mac, never in the repository.")
        .foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)
      ScrollView {
        VStack(spacing: 6) {
          ForEach($rows) { $row in
            HStack(spacing: 6) {
              field("Name (optional)", text: $row.name, font: Theme.ui(12)).frame(width: 130)
              field("Command", text: $row.line, font: Theme.mono(11.5)).focused($focused, equals: row.id)
              ChromeIconButton(symbol: "trash", help: "Delete this command", size: 24, iconSize: 11) {
                rows.removeAll { $0.id == row.id }
              }
              .accessibilityLabel("Delete \(row.name.isEmpty ? row.line : row.name)")
            }
          }
        }
      }
      .frame(height: min(CGFloat(max(rows.count, 1)) * 32, 224))
      HStack {
        Button("Add Command") {
          let row = Row()
          rows.append(row)
          focused = row.id
        }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          model.saveTerminalCommands(
            rows.map { TerminalCommands.Saved(id: $0.id, name: $0.name, line: $0.line) }, for: project.id)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
    }
    .font(Theme.ui(12))
    .foregroundStyle(Theme.text)
    .padding(18)
    .frame(width: 520)
    .background(Theme.sidebar)
    .onAppear { focused = rows.last?.id }
  }

  private func field(_ prompt: String, text: Binding<String>, font: Font) -> some View {
    TextField(prompt, text: text)
      .textFieldStyle(.plain)
      .font(font)
      .padding(.horizontal, 8).frame(height: 26)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
  }
}
