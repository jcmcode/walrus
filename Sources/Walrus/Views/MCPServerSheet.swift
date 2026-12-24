import SwiftUI
import WalrusCore

struct MCPServerSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  private let original: SharedMCPServer?
  @State private var form: MCPForm
  @State private var probe: Task<Void, Never>?
  private var testing: Bool { probe != nil }
  @State private var remaining: [SharedMCPServer] = []
  @State private var error: String?
  @State private var tools: Int?
  @State private var removing = false

  init(project: Project, server: SharedMCPServer, editing: Bool, error: String? = nil) {
    self.project = project
    original = editing ? server : nil
    _form = State(initialValue: MCPForm(server))
    _error = State(initialValue: error)
  }

  var body: some View {
    let http = form.http
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(original == nil ? "Add MCP Server" : "Edit MCP Server").font(Theme.ui(15, .semibold))
        Spacer()
        if original == nil {
          if !remaining.isEmpty { Text("\(remaining.count) more to review").foregroundStyle(Theme.textMuted) }
          Button("Paste JSON", action: paste).disabled(testing)
            .help("Read mcpServers from the clipboard and review each server before adding it.")
        }
      }
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          field("Name", "Server name", text: $form.server.name)
          Picker("Transport", selection: $form.http) {
            Text("Command").tag(false)
            Text("URL").tag(true)
          }.pickerStyle(.segmented).labelsHidden().frame(width: 172)
        }
        if http {
          field("URL", "https://example.org/mcp", text: $form.server.url)
        } else {
          field("Command", "Program or path", text: $form.server.command)
          field("Arguments", "Optional (quote spaces)", text: $form.arguments)
        }
        HStack {
          Text(http ? "Headers" : "Environment").font(Theme.ui(12, .semibold))
          Spacer()
          Button { form.server.fields.append(.init()) } label: {
            Label(http ? "Add Header" : "Add Variable", systemImage: "plus")
          }.controlSize(.small)
        }
        if !form.server.fields.isEmpty {
          ScrollView {
            VStack(spacing: 5) {
              ForEach($form.server.fields) { $field in
                HStack {
                  TextField(http ? "Header" : "Variable", text: $field.key).frame(width: 148)
                  SecureField("Value", text: $field.value)
                  ChromeIconButton(symbol: "minus.circle", help: "Remove", size: 20, iconSize: 12) {
                    let id = field.id
                    form.server.fields.removeAll { $0.id == id }
                  }
                }.frame(height: 26)
              }
            }
          }.frame(height: CGFloat(min(form.server.fields.count, 4)) * 31)
        }
        Text(http ? "Keep secrets in headers, outside the URL." : "Keep secrets in environment variables. Arguments are visible to other processes.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
        Hairline()
        HStack {
          Picker("Scope", selection: $form.server.project) {
            Text("This Project").tag(Optional(project.id))
            Text("All Projects").tag(UUID?.none)
          }.pickerStyle(.segmented).labelsHidden().fixedSize()
          if form.server.project != nil { Text("for \(project.name)").foregroundStyle(Theme.textMuted).lineLimit(1) }
        }
        if form.server.disabled.contains(project.id) {
          Text("Turned off in \(project.name). You can turn it on in the sidebar.")
            .font(Theme.ui(11)).foregroundStyle(Theme.amber)
        }
        Toggle("All agents", isOn: Binding(get: { form.server.agents == nil }, set: { all in
          form.server.agents = all ? nil : []
        }))
        if form.server.agents != nil {
          ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)], alignment: .leading) {
              ForEach(model.config.agents) { agent in
                Toggle(agent.name, isOn: Binding(
                  get: { form.server.agents?.contains(agent.id) == true },
                  set: { enabled in
                    if enabled { form.server.agents?.insert(agent.id) } else { form.server.agents?.remove(agent.id) }
                  })).lineLimit(1).frame(height: 20)
              }
            }
          }.frame(height: 54)
        }
        Text("In Terminal UI, Claude, Codex and Antigravity use these servers. For other agents, use Chat.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
      }
      .disabled(testing)
      Text("Only add servers you trust. Test runs the command or connects now. Changes apply to new chat and subagent sessions.")
        .foregroundStyle(Theme.textDim).fixedSize(horizontal: false, vertical: true)
      if let error {
        Text(error).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        if original != nil {
          Button("Remove…", role: .destructive) { removing = true }.disabled(testing)
            .confirmationDialog("Remove \(original?.name ?? "") from \(original?.project == nil ? "all projects" : project.name)?",
              isPresented: $removing, titleVisibility: .visible) {
              Button("Remove", role: .destructive) { save(nil) }
            }
        }
        Button(testing ? "Testing…" : "Test", action: test).disabled(testing || !form.hasRequiredFields)
        if let tools { Text(tools == 1 ? "1 tool" : "\(tools) tools").foregroundStyle(Theme.green) }
        Spacer()
        Button("Cancel") { probe?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
        Button(original != nil ? "Save" : remaining.isEmpty ? "Add Server" : "Add & Next") {
          save(form.draft)
        }.keyboardShortcut(.defaultAction).disabled(testing || !form.hasRequiredFields)
      }
    }
    .font(Theme.ui(12)).foregroundStyle(Theme.text)
    .padding(18).frame(width: 464).background(Theme.sidebar)
    .onDisappear { probe?.cancel() }
    .onChange(of: form.draft) { _, _ in error = nil; tools = nil }
  }

  private func field(_ title: String, _ prompt: String, text: Binding<String>) -> some View {
    HStack(spacing: 8) {
      Text(title).foregroundStyle(Theme.textDim).frame(width: 68, alignment: .leading)
        .accessibilityHidden(true)
      TextField(title, text: text, prompt: Text(prompt)).labelsHidden()
    }
  }

  private func review(_ next: SharedMCPServer) {
    form = MCPForm(next)
    tools = nil
    error = nil
  }

  private func paste() {
    do {
      let text = NSPasteboard.general.string(forType: .string) ?? ""
      remaining = try SharedMCPServer.imported(text, project: project.id)
      review(remaining.removeFirst())
    } catch { self.error = error.localizedDescription }
  }

  private func test() {
    guard !Snapshots.isIsolatedRun else { return }
    guard form.hasRequiredFields else { return }
    tools = nil
    error = nil
    probe = Task { [draft = form.draft] in
      defer { probe = nil }
      do { tools = try await draft.test(cwd: project.path) }
      catch { self.error = error.localizedDescription }
    }
  }

  private func save(_ value: SharedMCPServer?) {
    guard value == nil || form.hasRequiredFields else { return }
    do {
      try model.sharedMCP.replace(original, with: value, threads: model.threads, projects: model.projects)
      if remaining.isEmpty { dismiss() } else { review(remaining.removeFirst()) }
    } catch { self.error = error.localizedDescription }
  }
}
