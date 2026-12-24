import SwiftUI
import WalrusCore

struct MCPServerSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  private let original: SharedMCPServer?
  @State private var server: SharedMCPServer
  @State private var arguments: String
  @State private var http: Bool
  @State private var remaining: [SharedMCPServer] = []
  @State private var error: String?
  @State private var testing = false
  @State private var tools: Int?
  @State private var removing = false

  init(project: Project, server: SharedMCPServer, editing: Bool, error: String? = nil) {
    self.project = project
    original = editing ? server : nil
    _server = State(initialValue: server)
    _arguments = State(initialValue: CommandLine.join(server.arguments))
    _http = State(initialValue: server.isHTTP)
    _error = State(initialValue: error)
  }

  private var draft: SharedMCPServer {
    var copy = server
    copy.name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.arguments = http ? [] : CommandLine.split(arguments)
    return copy
  }

  var body: some View {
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
          TextField("Server name", text: $server.name)
          Picker("Transport", selection: Binding(get: { http }, set: { next in
            guard next != http else { return }
            http = next
            server.fields = []
            server.url = ""
            server.command = ""
            arguments = ""
          })) {
            Text("Command").tag(false)
            Text("URL").tag(true)
          }.pickerStyle(.segmented).labelsHidden().frame(width: 172)
        }
        if http {
          TextField("https://example.org/mcp", text: $server.url)
          Text("Agents without Streamable HTTP support skip this server in Chat.")
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        } else {
          TextField("Command", text: $server.command)
          TextField("Arguments (quote spaces)", text: $arguments)
        }
        HStack {
          Text(http ? "Headers" : "Environment").font(Theme.ui(12, .semibold))
          Spacer()
          Button { server.fields.append(.init()) } label: {
            Label(http ? "Add Header" : "Add Variable", systemImage: "plus")
          }.controlSize(.small)
        }
        if !server.fields.isEmpty {
          ScrollView {
            VStack(spacing: 5) {
              ForEach($server.fields) { $field in
                HStack {
                  TextField(http ? "Header" : "Variable", text: $field.key).frame(width: 148)
                  SecureField("Value", text: $field.value)
                  ChromeIconButton(symbol: "minus.circle", help: "Remove", size: 20, iconSize: 12) {
                    let id = field.id
                    server.fields.removeAll { $0.id == id }
                  }
                }.frame(height: 26)
              }
            }
          }.frame(height: CGFloat(min(server.fields.count, 4)) * 31)
        }
        Text(http ? "Keep secrets in headers, outside the URL." : "Keep secrets in environment variables. Arguments are visible to other processes.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
        Hairline()
        HStack {
          Picker("Scope", selection: $server.project) {
            Text("This Project").tag(Optional(project.id))
            Text("All Projects").tag(UUID?.none)
          }.pickerStyle(.segmented).labelsHidden().frame(width: 232)
          if server.project != nil { Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1) }
        }
        Toggle("All agents", isOn: Binding(get: { server.agents == nil }, set: { all in
          server.agents = all ? nil : []
        }))
        if server.agents != nil {
          ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)], alignment: .leading) {
              ForEach(model.config.agents) { agent in
                Toggle(agent.name, isOn: Binding(
                  get: { server.agents?.contains(agent.id) == true },
                  set: { enabled in
                    if enabled { server.agents?.insert(agent.id) } else { server.agents?.remove(agent.id) }
                  })).lineLimit(1).frame(height: 20)
              }
            }
          }.frame(height: 54)
        }
        Text("Terminal UI supports Claude, Codex and agy. Other agents get shared servers in Chat only.")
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
          Button("Remove…", role: .destructive) { removing = true }
            .confirmationDialog("Remove \(original?.name ?? "") from \(original?.project == nil ? "all projects" : project.name)?",
              isPresented: $removing, titleVisibility: .visible) {
              Button("Remove", role: .destructive) { save(nil) }
            }
        }
        Button(testing ? "Testing…" : "Test", action: test)
        if let tools { Text(tools == 1 ? "1 tool" : "\(tools) tools").foregroundStyle(Theme.green) }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(original != nil ? "Save" : remaining.isEmpty ? "Add Server" : "Add & Next") {
          save(draft)
        }.keyboardShortcut(.defaultAction)
      }.disabled(testing)
    }
    .font(Theme.ui(12)).foregroundStyle(Theme.text)
    .padding(18).frame(width: 464).background(Theme.sidebar)
    .onChange(of: draft) { _, _ in error = nil; tools = nil }
  }

  private func review(_ next: SharedMCPServer) {
    server = next
    http = next.isHTTP
    arguments = CommandLine.join(next.arguments)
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
    testing = true
    tools = nil
    error = nil
    Task { [draft] in
      defer { testing = false }
      do { tools = try await draft.test(cwd: project.path) }
      catch { self.error = error.localizedDescription }
    }
  }

  private func save(_ value: SharedMCPServer?) {
    do {
      try model.sharedMCP.replace(original, with: value, threads: model.threads)
      if remaining.isEmpty { dismiss() } else { review(remaining.removeFirst()) }
    } catch { self.error = error.localizedDescription }
  }
}
