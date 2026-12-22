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
          AgentEditor(spec: $model.config.agents[i], installed: installed(model.config.agents[i]))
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

private struct AgentEditor: View {
  @Binding var spec: AgentSpec
  let installed: Bool?
  @State private var command = ""
  @State private var env = ""
  @State private var testing = false
  @State private var result: (ok: Bool, text: String)?

  var body: some View {
    Form {
      Section {
        Toggle("Enabled", isOn: $spec.enabled)
      } footer: {
        Text(statusText).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      TextField("Name", text: $spec.name)
      TextField("ACP command", text: commandBinding, prompt: Text("agent acp"))
        .font(.system(.body, design: .monospaced))
      LabeledContent("Environment") {
        TextEditor(text: envBinding)
          .font(.system(.callout, design: .monospaced))
          .frame(height: 54)
          .overlay(RoundedRectangle(cornerRadius: Theme.corner(4)).stroke(.separator))
      }
      TextField(
        "Resume command", text: opt($spec.resumeCommand), prompt: Text("agent --resume {id}")
      )
      .font(.system(.body, design: .monospaced))
      TextField("TUI command", text: opt($spec.tuiCommand), prompt: Text("agent"))
        .font(.system(.body, design: .monospaced))
      HStack {
        Button(testing ? "Testing…" : "Test") { runTest() }
          .disabled(testing || spec.command.isEmpty)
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
    // Reset keeps the same agent selected, so this editor (keyed by id) stays mounted while
    // its spec is replaced. Show the new values, or the next keystroke would write the old
    // text back over the reset. A user's own edit already matches and is left as typed.
    .onChange(of: spec.command) { _, new in
      if CommandLine.split(command) != new { command = CommandLine.join(new) }
    }
    .onChange(of: spec.env) { _, new in
      if parseEnv(env) != new { env = formatEnv(new) }
    }
  }

  /// Built-ins are on by default but only offered where installed, so a fresh setup
  /// lists exactly the agents the user has.
  private var statusText: String {
    let exe = CommandLine.split(spec.tuiCommand ?? "").first ?? spec.command.first ?? spec.id
    switch (spec.enabled, installed) {
    case (false, _):
      return "Off: hidden from new threads, subagents and usage."
    case (true, false?):
      return "Not found on this Mac. Install \(exe) and \(spec.name) shows up automatically."
    case (true, true?):
      return "Installed and available in Walrus."
    case (true, nil):
      return "Checking whether \(spec.name) is installed…"
    }
  }

  private var commandBinding: Binding<String> {
    Binding(
      get: { command },
      set: {
        command = $0
        let args = CommandLine.split($0)
        if args != spec.command { spec.command = args }
      })
  }

  private var envBinding: Binding<String> {
    Binding(
      get: { env },
      set: {
        env = $0
        let parsed = parseEnv($0)
        if parsed != spec.env { spec.env = parsed }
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
    let spec = spec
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
    // Drained while the agent runs: a chatty one would otherwise fill the pipe and block
    // before it exits, which read as a healthy "stayed up".
    let captured = StderrCapture()
    err.fileHandleForReading.readabilityHandler = { handle in captured.append(handle.availableData) }
    do { try p.run() } catch {
      err.fileHandleForReading.readabilityHandler = nil
      return (false, error.localizedDescription)
    }
    let deadline = Date().addingTimeInterval(2)
    while p.isRunning && Date() < deadline { usleep(50_000) }
    if p.isRunning {
      err.fileHandleForReading.readabilityHandler = nil
      p.terminate()
      return (true, "OK: started and stayed up for 2s")
    }
    p.waitUntilExit()
    err.fileHandleForReading.readabilityHandler = nil
    captured.append(err.fileHandleForReading.readDataToEndOfFile())
    let msg = String(decoding: captured.data, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (false, "exited with status \(p.terminationStatus)" + (msg.isEmpty ? "" : ": \(msg.prefix(200))"))
  }
}

/// Collects an agent's stderr from the pipe's readability handler (another thread).
private final class StderrCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer = Data()
  func append(_ d: Data) {
    lock.lock()
    if buffer.count < 64 * 1024 { buffer.append(d) }
    lock.unlock()
  }
  var data: Data {
    lock.lock()
    defer { lock.unlock() }
    return buffer
  }
}
