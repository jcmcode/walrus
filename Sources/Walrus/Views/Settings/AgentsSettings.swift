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

/// Every agent in one list: its switch, whether it is installed, and its commands when opened.
struct AgentsSettings: View {
  @Environment(AppModel.self) private var model
  /// The agent whose commands are showing.
  @State var expanded: String?
  @State private var confirmReset = false

  var body: some View {
    SettingsPage {
      SettingsSection(note: "Agents that are off or not installed stay out of new chats, subagents and usage.") {
        ForEach(model.config.agents) { agent in
          let spec = binding(agent)
          AgentRow(spec: spec, installed: installed(agent), expanded: expanded == agent.id) {
            withAnimation(Theme.snappy) { expanded = expanded == agent.id ? nil : agent.id }
          }
          if expanded == agent.id {
            AgentEditor(
              spec: spec, installed: installed(agent),
              remove: model.config.agents.count > 1 ? { remove(agent.id) } : nil)
              .id(agent.id)
          }
        }
        .setting(.agentList)
      }
      SettingsSection {
        LabeledContent {
          Button("Add Agent") { addAgent() }
        } label: {
          SettingLabel("Custom agent", "Any command that speaks the Agent Client Protocol.")
        }
        LabeledContent {
          Button("Reset…") { confirmReset = true }
        } label: {
          SettingLabel("Default agents", "Restore the built-in list and commands.")
        }
      }
    }
    .onAppear { model.refreshReadyAgents() }
    .confirmationDialog("Reset agents to defaults?", isPresented: $confirmReset) {
      Button("Reset", role: .destructive) { model.config.agents = AgentSpec.defaults }
    } message: {
      Text("Custom agents and edits to the built-in ones will be lost.")
    }
  }

  /// Found by id on every use: a field that still holds the keyboard may write once more after
  /// its agent is removed, when an index would name another agent or none.
  private func binding(_ agent: AgentSpec) -> Binding<AgentSpec> {
    Binding(
      get: { model.config.agents.first { $0.id == agent.id } ?? agent },
      set: { new in
        guard let i = model.config.agents.firstIndex(where: { $0.id == agent.id }) else { return }
        model.config.agents[i] = new
      })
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
    withAnimation(Theme.snappy) { expanded = spec.id }
  }

  private func remove(_ id: String) {
    guard model.config.agents.count > 1 else { return }
    withAnimation(Theme.snappy) {
      expanded = nil
      model.config.agents.removeAll { $0.id == id }
    }
    if model.config.defaultAgent == id { model.config.defaultAgent = model.config.agents[0].id }
  }
}

private struct AgentRow: View {
  @Binding var spec: AgentSpec
  let installed: Bool?
  let expanded: Bool
  let toggle: () -> Void

  var body: some View {
    let ready = spec.enabled && installed != false
    HStack(spacing: 10) {
      Button(action: toggle) {
        HStack(spacing: 10) {
          Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .rotationEffect(.degrees(expanded ? 90 : 0))
          AgentLogo(agent: spec.id, size: 16).frame(width: 18).opacity(ready ? 1 : 0.5)
          Text(spec.name).foregroundStyle(ready ? Theme.text : Theme.textMuted)
          Spacer(minLength: 8)
          Text(!spec.enabled ? "Off" : installed == false ? "Not installed" : "")
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(expanded ? "Hide \(spec.name)'s commands" : "Show \(spec.name)'s commands")
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      Toggle(spec.name, isOn: $spec.enabled)
        .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        .help(spec.enabled ? "Turn \(spec.name) off" : "Turn \(spec.name) on")
    }
  }
}

private struct AgentEditor: View {
  @Binding var spec: AgentSpec
  let installed: Bool?
  /// nil for the last agent, which can't be removed.
  let remove: (() -> Void)?
  @State private var command = ""
  @State private var env = ""
  @State private var testing = false
  @State private var result: (ok: Bool, text: String)?

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Text(statusText).settingsNote()
      field("Name") { TextField("Name", text: $spec.name) }
      field("Chat command", help: "Starts the agent's Agent Client Protocol (ACP) server") {
        TextField("Chat command", text: commandBinding, prompt: Text("agent acp")).font(Theme.mono(12))
      }
      field("Terminal UI command", help: "Starts the agent's own terminal interface") {
        TextField("Terminal UI command", text: opt($spec.tuiCommand), prompt: Text("agent")).font(Theme.mono(12))
      }
      field("Resume command", help: "Continues a chat in the agent's terminal interface; {id} is the session") {
        TextField("Resume command", text: opt($spec.resumeCommand), prompt: Text("agent --resume {id}"))
          .font(Theme.mono(12))
      }
      field("Environment", help: "One NAME=value per line", alignment: .top) {
        TextEditor(text: envBinding)
          .font(Theme.mono(12))
          .scrollContentBackground(.hidden)
          .padding(.vertical, 4).padding(.horizontal, -5)
          .frame(height: 50)
          .accessibilityLabel("Environment")
      }
      HStack(spacing: 8) {
        Button(testing ? "Testing…" : "Test") { runTest() }
          .disabled(testing || spec.command.isEmpty)
          .help("Start the chat command and check that it keeps running")
        if let r = result {
          Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
            .foregroundStyle(r.ok ? Theme.green : Theme.red)
          Text(r.text).settingsNote().lineLimit(3)
            .textSelection(.enabled)
        }
        Spacer(minLength: 8)
        Button("Remove Agent", role: .destructive) { remove?() }
          .disabled(remove == nil)
      }
      .padding(.leading, Self.labelWidth + 10)
    }
    .padding(.leading, 20)
    .autocorrectionDisabled()
    .onAppear {
      // Display only; the spec is written back solely on user edits (below).
      command = CommandLine.join(spec.command)
      env = formatEnv(spec.env)
    }
    // Reset keeps the same agent open, so this editor (keyed by id) stays mounted while
    // its spec is replaced. Show the new values, or the next keystroke would write the old
    // text back over the reset. A user's own edit already matches and is left as typed.
    .onChange(of: spec.command) { _, new in
      if CommandLine.split(command) != new { command = CommandLine.join(new) }
    }
    .onChange(of: spec.env) { _, new in
      if parseEnv(env) != new { env = formatEnv(new) }
    }
  }

  private static let labelWidth: CGFloat = 130

  private func field<Control: View>(
    _ title: String, help: String = "", alignment: VerticalAlignment = .firstTextBaseline,
    @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(alignment: alignment, spacing: 10) {
      Text(title).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        .frame(width: Self.labelWidth, alignment: .leading)
        .accessibilityHidden(true)
      control().labelsHidden().settingsField()
    }
    .help(help)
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
