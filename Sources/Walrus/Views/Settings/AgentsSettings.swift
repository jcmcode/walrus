import SwiftUI
import WalrusCore

func parseEnv(_ s: String) -> [String: String] {
  var out: [String: String] = [:]
  for line in s.split(separator: "\n") {
    guard let eq = line.firstIndex(of: "=") else { continue }
    let k = line[..<eq].trimmingCharacters(in: .whitespaces)
    if !k.isEmpty { out[k] = String(line[line.index(after: eq)...]) }
  }
  return out
}

func formatEnv(_ env: [String: String]) -> String {
  env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
}

struct AgentsSettings: View {
  @Environment(AppModel.self) private var model
  @State private var selected: String?
  @State private var confirmReset = false

  var body: some View {
    @Bindable var model = model
    HStack(spacing: 0) {
      VStack(spacing: 0) {
        List(selection: $selected) {
          ForEach($model.config.agents) { $a in
            HStack(spacing: 6) {
              Toggle("", isOn: $a.enabled)
                .toggleStyle(.checkbox).labelsHidden().controlSize(.small)
                .help(a.enabled ? "Turn \(a.name) off" : "Turn \(a.name) on")
              AgentLogo(agent: a.id, size: 13)
                .frame(width: 16)
              VStack(alignment: .leading, spacing: 0) {
                Text(a.name).foregroundStyle(a.enabled && installed(a) != false ? .primary : .secondary)
                if installed(a) == false {
                  Text("Not installed").font(.caption2).foregroundStyle(.tertiary)
                }
              }
            }
            .tag(a.id)
          }
        }
        .listStyle(.sidebar)
        Divider()
        HStack {
          Button { addAgent() } label: { Image(systemName: "plus") }
            .help("Add custom agent")
          Button { removeSelected() } label: { Image(systemName: "minus") }
            .help("Remove agent")
            .disabled(selected == nil || model.config.agents.count <= 1)
          Spacer()
          Button("Reset") { confirmReset = true }
            .help("Restore the default agents")
        }
        .buttonStyle(.borderless)
        .padding(8)
      }
      .frame(width: 170)
      Divider()
      Group {
        if let i = model.config.agents.firstIndex(where: { $0.id == selected }) {
          AgentEditor(spec: model.config.agents[i], installed: installed(model.config.agents[i])) { edited in
            // By id: the list may have changed (removed, reset) since the edit began.
            guard let j = model.config.agents.firstIndex(where: { $0.id == edited.id }),
              model.config.agents[j] != edited
            else { return }
            model.config.agents[j] = edited
          }
          .id(model.config.agents[i].id)
        } else {
          Text("Select an agent").foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    .onAppear {
      selected = selected ?? model.config.agents.first?.id
      model.refreshReadyAgents()
    }
    .confirmationDialog("Reset agents to defaults?", isPresented: $confirmReset) {
      Button("Reset", role: .destructive) {
        model.config.agents = AgentSpec.defaults
        selected = model.config.agents.first?.id
      }
    } message: {
      Text("Custom agents and edits to the built-in ones will be lost.")
    }
  }

  /// nil while the first install check is still running.
  private func installed(_ a: AgentSpec) -> Bool? {
    model.installedAgentIDs.map { $0.contains(a.id) }
  }

  private func addAgent() {
    var n = 1
    while model.config.agents.contains(where: { $0.id == "custom\(n)" }) { n += 1 }
    let spec = AgentSpec(id: "custom\(n)", name: "Custom \(n)", command: ["my-agent", "acp"])
    model.config.agents.append(spec)
    selected = spec.id
  }

  private func removeSelected() {
    guard let s = selected else { return }
    model.config.agents.removeAll { $0.id == s }
    if model.config.defaultAgent == s { model.config.defaultAgent = model.config.agents[0].id }
    selected = model.config.agents.first?.id
  }
}

/// Edits a draft and writes it to the config once typing pauses: every config change
/// re-probes the agents and resyncs the session host, which shouldn't happen per keystroke.
private struct AgentEditor: View {
  let spec: AgentSpec
  let installed: Bool?
  let save: (AgentSpec) -> Void
  @State private var draft: AgentSpec
  /// What this editor last wrote or adopted; a draft equal to it has no pending edits.
  @State private var saved: AgentSpec
  @State private var command = ""
  @State private var env = ""
  @State private var testing = false
  @State private var result: (ok: Bool, text: String)?

  init(spec: AgentSpec, installed: Bool?, save: @escaping (AgentSpec) -> Void) {
    self.spec = spec
    self.installed = installed
    self.save = save
    _draft = State(initialValue: spec)
    _saved = State(initialValue: spec)
  }

  var body: some View {
    Form {
      Section {
        Toggle("Enabled", isOn: $draft.enabled)
      } footer: {
        Text(statusText).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      TextField("Name", text: $draft.name)
      TextField("ACP command", text: commandBinding, prompt: Text("agent acp"))
        .font(.system(.body, design: .monospaced))
      LabeledContent("Environment") {
        TextEditor(text: envBinding)
          .font(.system(.callout, design: .monospaced))
          .frame(height: 54)
          .overlay(RoundedRectangle(cornerRadius: Theme.corner(4)).stroke(.separator))
      }
      TextField(
        "Resume command", text: opt($draft.resumeCommand), prompt: Text("agent --resume {id}")
      )
      .font(.system(.body, design: .monospaced))
      TextField("TUI command", text: opt($draft.tuiCommand), prompt: Text("agent"))
        .font(.system(.body, design: .monospaced))
      HStack {
        Button(testing ? "Testing…" : "Test") { runTest() }
          .disabled(testing || draft.command.isEmpty)
        if let r = result {
          Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
            .foregroundStyle(r.ok ? .green : .red)
          Text(r.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            .textSelection(.enabled)
        }
      }
    }
    .formStyle(.grouped)
    .onAppear {
      // Display only; the spec is written back solely on user edits (below).
      command = CommandLine.join(spec.command)
      env = formatEnv(spec.env)
    }
    .task(id: draft) {
      guard draft != saved else { return }
      // A toggle is one discrete edit; text waits until typing pauses.
      if draft.enabled == saved.enabled {
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      }
      flush()
    }
    .onChange(of: spec) { _, new in
      guard new != saved else { return }
      // Changed elsewhere (the list's checkbox, Reset): adopt it, keeping unsaved text edits.
      if draft == saved {
        draft = new
        command = CommandLine.join(new.command)
        env = formatEnv(new.env)
      } else {
        draft.enabled = new.enabled
      }
      saved = new
    }
    .onDisappear { flush() }
  }

  private func flush() {
    guard draft != saved else { return }
    saved = draft
    save(draft)
  }

  /// Built-ins are on by default but only offered where installed, so a fresh setup
  /// lists exactly the agents the user has.
  private var statusText: String {
    let exe = CommandLine.split(draft.tuiCommand ?? "").first ?? draft.command.first ?? draft.id
    switch (draft.enabled, installed) {
    case (false, _):
      return "Off: hidden from new threads, subagents and usage."
    case (true, false?):
      return "Not found on this Mac. Install \(exe) and \(draft.name) shows up automatically."
    case (true, true?):
      return "Installed and available in Walrus."
    case (true, nil):
      return "Checking whether \(draft.name) is installed…"
    }
  }

  private var commandBinding: Binding<String> {
    Binding(
      get: { command },
      set: {
        command = $0
        let args = CommandLine.split($0)
        if args != draft.command { draft.command = args }
      })
  }

  private var envBinding: Binding<String> {
    Binding(
      get: { env },
      set: {
        env = $0
        let parsed = parseEnv($0)
        if parsed != draft.env { draft.env = parsed }
      })
  }

  private func opt(_ b: Binding<String?>) -> Binding<String> {
    Binding(
      get: { b.wrappedValue ?? "" },
      set: { b.wrappedValue = $0.isEmpty ? nil : $0 })
  }

  /// Spawn the command, give it 2s, then kill it. Still running = OK.
  private func runTest() {
    testing = true
    result = nil
    let spec = draft
    Task {
      let r = await Task.detached { Self.probe(spec) }.value
      result = r
      testing = false
    }
  }

  private nonisolated static func probe(_ spec: AgentSpec) -> (ok: Bool, text: String) {
    do {
      try AdapterInstaller.validateNodeRuntime(for: spec)
    } catch {
      return (false, String(describing: error))
    }
    guard let (exe, args) = ACPAgent.resolve(spec) else {
      return (false, "not found: \(spec.command.first ?? "")")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = Shell.environment.merging(spec.env.mapValues(Paths.expand)) { $1 }
    let err = Pipe()
    p.standardError = err
    p.standardOutput = FileHandle.nullDevice
    p.standardInput = Pipe()  // open but silent: agents wait for input
    do { try p.run() } catch { return (false, error.localizedDescription) }
    let deadline = Date().addingTimeInterval(2)
    while p.isRunning && Date() < deadline { usleep(50_000) }
    if p.isRunning {
      p.terminate()
      return (true, "OK: started and stayed up for 2s")
    }
    let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (false, "exited with status \(p.terminationStatus)" + (msg.isEmpty ? "" : ": \(msg.prefix(200))"))
  }
}
