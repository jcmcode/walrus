import SwiftUI
import WalrusCore

extension AppModel {
  var needsSkillHostUpdate: Bool {
    _ = sessionHostUpdatePending
    return sessionHost?.supports(.projectSkills) == false
  }
}

struct SkillSection: View {
  @Environment(AppModel.self) private var model
  let project: Project
  /// Snapshots can't capture a popover, so they draw its contents in place.
  var panelOnly = false
  @State private var open = false
  @State private var choosing: SkillRow?
  @State private var removing: SkillRow?
  @State private var review: Review?
  @State private var options: [SkillImport] = []
  @State private var targeted = false
  @State private var problem: String?

  private struct Review: Identifiable {
    let id = UUID()
    let item: SkillImport
  }

  private var rows: [SkillRow] {
    (model.projectSkills.rows[project.id] ?? []).map { row -> SkillRow in
      // After removal the only thing left may be a script’s output.
      guard row.source == nil, row.hash == nil, row.scope == nil,
        let first = row.issues.first, row.issues.allSatisfy(\.output) else { return row }
      var saved = SkillRow(row.name, url: URL(fileURLWithPath: first.path), source: "Saved files")
      saved.issues = row.issues
      return saved
    }
  }

  /// Closes the popover before showing a dialog, which belongs to the button under it.
  private func present(_ action: @escaping @MainActor () -> Void) {
    open = false
    Task { @MainActor in action() }
  }

  private var panel: some View {
    let settings = model.projectSkills
    let rows = rows
    return ProjectToolPanel(title: "Skills") {
    } content: {
      ForEach(rows) { row in
        skill(row)
          .contextMenu {
            if row.source == nil {
              Button("Choose Projects…") { present { choosing = row } }
            }
            Button("Show Files") { show(row.url) }
            if row.source == nil {
              Divider()
              if let store = settings.store {
                Button("Show Previous Versions") { show(store.directory.appendingPathComponent("previous-skills")) }
              }
              Button("Remove…", role: .destructive) { present { removing = row } }
            }
          }
        ForEach(row.issues) { issue in
          VStack(alignment: .leading, spacing: 3) {
            Text(issue.output || issue.message.contains("visible") ? issue.message : issue.message + " · " + URL(fileURLWithPath: issue.path).lastPathComponent)
              .foregroundStyle(Theme.amber).help(issue.path)
            if issue.output {
              Button("Show Saved Files") { show(URL(fileURLWithPath: issue.path)) }
            }
            if issue.edit != nil {
              Text("Keep shares edits and new files with selected projects. It skips output and Python cache folders.")
                .foregroundStyle(Theme.textMuted)
              if !issue.output {
                Button("Show Edited Files") {
                  show(URL(fileURLWithPath: issue.path).appendingPathComponent(".agents/skills/" + row.name))
                }
              }
              Button("Keep As Original") { resolve(issue, row: row, keep: true) }
              if !issue.output {
                Button("Discard", role: .destructive) { resolve(issue, row: row, keep: false) }
              }
            }
          }.buttonStyle(.link).padding(.leading, 7).padding(.bottom, 5)
        }
      }
      if let message = settings.error ?? settings.warnings[project.id] {
        Text(message).foregroundStyle(Theme.red).padding(.leading, 7)
      }
      if model.needsSkillHostUpdate && rows.contains(where: { $0.source == nil }) {
        Text("Chats can’t check for skill updates at startup until the session host updates. Let running chats finish.")
          .foregroundStyle(Theme.amber).padding(.leading, 7)
      }
      Button { present(pick) } label: {
        HStack(spacing: 5) {
          Image(systemName: "plus").font(.system(size: 10))
          Text("Add Skill…")
        }.padding(.vertical, 4)
      }.buttonStyle(.plain).foregroundStyle(Theme.textMuted).padding(.leading, 7)
      if rows.contains(where: { $0.source == nil }) {
        Text("Open chats pick up changes in their next session.")
          .foregroundStyle(Theme.textMuted).padding(.leading, 7)
      }
    }
    .background(targeted ? Theme.textMuted.opacity(0.12) : .clear)
    .dropDestination(for: URL.self) { urls, _ in drop(urls) } isTargeted: { targeted = $0 }
  }

  private func drop(_ urls: [URL]) -> Bool {
    guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
    open = false
    load(url)
    return true
  }

  var body: some View {
    let settings = model.projectSkills
    let rows = rows
    let warning = settings.error != nil || settings.warnings[project.id] != nil
      || rows.contains { $0.issues.contains { !$0.output || $0.edit != nil } }
      || (model.needsSkillHostUpdate && rows.contains { $0.source == nil })
    Group {
      if panelOnly {
        panel
      } else {
        ProjectToolButton(title: "Skills", symbol: "book.closed", count: rows.count, warning: warning, open: $open)
          .dropDestination(for: URL.self) { urls, _ in drop(urls) } isTargeted: { targeted = $0 }
          .background(targeted ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          .popover(isPresented: $open, arrowEdge: .trailing) { panel.environment(model) }
      }
    }
    .alert("Couldn’t add the skill", isPresented: Binding(
      get: { problem != nil }, set: { if !$0 { problem = nil } })
    ) { Button("OK") {} } message: { Text(problem ?? "") }
    .confirmationDialog("Choose a skill to add", isPresented: Binding(
      get: { !options.isEmpty }, set: { if !$0 { options = [] } }), titleVisibility: .visible) {
        ForEach(options.indices, id: \.self) { index in
          let item = options[index]
          Button(item.choice) { review = Review(item: item) }
        }
      } message: {
        if let skipped = options.first?.skipped, !skipped.isEmpty {
          Text("Couldn’t add these folders\n" + skipped.joined(separator: "\n"))
        }
      }
    .sheet(item: $review) { SkillReview(project: project, item: $0.item) }
    .sheet(item: $choosing) { SkillChooser(row: $0) }
    .alert("Remove \(removing?.name ?? "") from the library and all projects?", isPresented: Binding(
      get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
    ) { row in
      Button("Remove", role: .destructive) { settings.perform { try $0.choose(row, scope: nil) } }
      Button("Cancel", role: .cancel) {}
    } message: { _ in Text("Walrus saves edited copies and files created by scripts outside the skill folders.") }
  }

  private func show(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

  private func resolve(_ issue: SkillIssue, row: SkillRow, keep: Bool) {
    model.projectSkills.perform { try $0.resolve(issue, row: row, keep: keep) }
  }

  private func skill(_ row: SkillRow) -> some View {
    let settings = model.projectSkills
    return VStack(alignment: .leading, spacing: 1) {
      HStack(spacing: 4) {
        Button {
          if row.source == nil { present { choosing = row } } else { show(row.url) }
        } label: {
          HStack(spacing: 4) {
            Text(row.name).lineLimit(1).truncationMode(.middle)
            if row.source == nil && row.scope == nil { Text("New").foregroundStyle(Theme.amber) }
            if row.scope?.all == true {
              Image(systemName: "globe").font(.system(size: 11))
                .accessibilityLabel("All Projects").help("All Projects")
            }
            Spacer(minLength: 0)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        if row.source == nil {
          Toggle("Enable \(row.name) in \(project.name)", isOn: Binding(
            get: { row.scope?.enabled(project.id) ?? false },
            set: { value in
              var scope = row.scope ?? SkillScope()
              scope.set(project.id, value)
              settings.perform { [scope] in try $0.choose(row, scope: scope) }
            }))
            .toggleStyle(.switch).labelsHidden().controlSize(.mini)
            .disabled(settings.busy)
        }
      }.frame(minHeight: 21)
      if let source = row.source {
        Text(source).foregroundStyle(Theme.textMuted).font(Theme.ui(10)).lineLimit(1)
      }
    }.foregroundStyle(Theme.textDim).padding(.leading, 7).padding(.trailing, 6)
      .help(row.source == nil ? row.summary : row.url.path)
  }

  private func pick() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.message = "Choose a skill folder, ZIP, .skill or Markdown file."
    panel.begin { if $0 == .OK, let url = panel.url { load(url) } }
  }

  private func load(_ url: URL) {
    problem = nil
    Task {
      do {
        let items = try await Task.detached { try SkillImport.options(url) }.value
        if items.count == 1, let item = items.first, item.skipped.isEmpty { review = Review(item: item) }
        else { options = items }
      } catch { problem = error.localizedDescription }
    }
  }
}

struct SkillChooser: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let row: SkillRow
  @State private var scope: SkillScope
  @State private var previous: SkillScope

  init(row: SkillRow) {
    self.row = row
    _scope = State(initialValue: row.scope ?? SkillScope())
    _previous = State(initialValue: SkillScope(all: row.scope?.all != true))
  }

  /// Skills are never placed on a device, and saving drops a remote project.
  private var projects: [Project] { model.localProjects }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Choose Projects").font(Theme.ui(15, .semibold))
      Text(row.name).font(Theme.ui(13, .medium))
      Text(row.summary).foregroundStyle(Theme.textDim).lineLimit(5)
      Toggle("All Projects, including future projects", isOn: Binding(
        get: { scope.all }, set: { value in
          guard scope.all != value else { return }
          let old = scope
          scope = previous
          previous = old
        }))
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(projects) { project in
            Toggle(project.name, isOn: Binding(
              get: { scope.enabled(project.id) }, set: { scope.set(project.id, $0) }))
              .help(project.path)
            if let message = scope.visibility(project, projects: projects) {
              Text(message).font(Theme.ui(11)).foregroundStyle(Theme.amber)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.frame(height: min(224, CGFloat(projects.count) * 27 + CGFloat(projects.filter { scope.visibility($0, projects: projects) != nil }.count) * 44))
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          model.projectSkills.perform { [scope] in try $0.choose(row, scope: scope) }
          dismiss()
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(18).frame(width: 400).font(Theme.ui(12)).foregroundStyle(Theme.text).background(Theme.sidebar)
  }
}

struct SkillReview: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  let item: SkillImport
  @State private var name: String
  @State private var summary: String
  @State private var error: String?
  @State private var replacing = false

  init(project: Project, item: SkillImport) {
    self.project = project
    self.item = item
    _name = State(initialValue: item.name)
    _summary = State(initialValue: item.summary)
  }

  var body: some View {
    let existing = model.projectSkills.rows[project.id]?.first { $0.source == nil && $0.name == name }
    let files = item.files
    VStack(alignment: .leading, spacing: 12) {
      Text("Add Skill").font(Theme.ui(15, .semibold))
      if let suggestion = item.suggestion { Text(suggestion).foregroundStyle(Theme.amber) }
      if item.needsName { TextField("Skill name", text: $name) }
      else { Text(name).font(Theme.ui(13, .medium)) }
      if item.needsSummary { TextField("Description", text: $summary, axis: .vertical).lineLimit(2...5) }
      else {
        ScrollView { Text(summary).frame(maxWidth: .infinity, alignment: .leading) }
          .frame(maxHeight: 104).foregroundStyle(Theme.textDim)
      }
      Text("\(files.count) \(files.count == 1 ? "file" : "files")").font(Theme.ui(12, .semibold))
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(files, id: \.path) { file in
            HStack {
              Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
              Spacer()
              if file.script { Text("Script").foregroundStyle(Theme.amber) }
              if file.executable { Text("Executable").foregroundStyle(Theme.amber) }
            }.frame(height: 22)
          }
        }
      }.frame(height: min(220, CGFloat(files.count) * 22))
      Text("Only add skills you trust. Agents can run the included scripts and executables.")
        .foregroundStyle(Theme.textDim).fixedSize(horizontal: false, vertical: true)
      if let error { Text(error).foregroundStyle(Theme.red) }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(existing == nil ? "Add to \(project.name)" : "Replace…") {
          if existing != nil { replacing = true } else { add(nil) }
        }.keyboardShortcut(.defaultAction)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .confirmationDialog("Replace \(name) in the library and turn it on in \(project.name)? This updates every selected project.",
            isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { if let hash = existing?.hash { add(hash) } }
            Button("Cancel", role: .cancel) {}
          }
      }
    }.padding(18).frame(width: 464).font(Theme.ui(12)).foregroundStyle(Theme.text).background(Theme.sidebar)
  }

  private func add(_ hash: String?) {
    do {
      let ready = try item.completed(name: name, summary: summary)
      let id = project.id
      model.projectSkills.perform { try $0.add(ready, to: id, replacing: hash) }
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}
