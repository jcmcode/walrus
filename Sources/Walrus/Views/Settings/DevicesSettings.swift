import AppKit
import SwiftUI
import WalrusCore

/// Connection-check state for `DeviceEditor`. Exposed internally so snapshots can render each
/// state without starting `ssh`.
enum DeviceCheckState: Equatable {
  case idle
  case checking
  case unknownHost(RemoteHostKey)
  case trusting(RemoteHostKey)
  case succeeded(RemoteCheck)
  case failed(RemoteError)
}

/// Identifies the SSH connection target of a `RemoteDevice` (ignoring display name and check metadata).
struct RemoteDeviceEndpoint: Equatable {
  let id: UUID
  let destination: String
  let port: Int?
  let identityFile: String

  init(_ device: RemoteDevice) {
    id = device.id
    destination = device.destination
    port = device.port
    identityFile = device.identityFile ?? ""
  }

  func sameTarget(as other: RemoteDeviceEndpoint) -> Bool {
    destination == other.destination && port == other.port && identityFile == other.identityFile
  }
}

/// User-facing Terminal commands and host-key fallback copy shared by `DeviceEditor` and
/// `AddRemoteProjectSheet`.
enum RemoteSSHCommands {
  /// Builds `[-p port] [-i key] user@host` for copyable Terminal commands.
  static func target(for device: RemoteDevice) -> String {
    var parts: [String] = []
    if let port = device.port { parts += ["-p", "\(port)"] }
    if let key = device.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
      parts += ["-i", shellPath(key)]
    }
    parts.append(device.destination)
    return parts.joined(separator: " ")
  }

  /// Shown when SSH reported an unknown host key but `unknownHostKey(of:)` couldn't read it.
  static func unknownHostFallbackMessage(for device: RemoteDevice, retryAction: String) -> String {
    "Couldn’t read \(device.destination)’s host key. Connect once in Terminal with ssh \(target(for: device)) "
      + "to inspect and save it, then \(retryAction)."
  }

  /// Short hint naming the CLI sign-in commands when more than one agent was found.
  static func signInPrompt(for foundAgentIDs: [String], agents: [AgentSpec]) -> String {
    guard foundAgentIDs.count > 1 else { return "Sign in there once if you haven’t:" }
    let commands = foundAgentIDs.compactMap { id -> String? in
      switch id {
      case "claude": return "claude"
      case "codex": return "codex login --device-auth"
      default:
        let tui = agents.first(where: { $0.id == id })?.tuiCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        return tui?.isEmpty == false ? tui : nil
      }
    }
    guard !commands.isEmpty else { return "Sign in there once if you haven’t:" }
    return "Sign in there once if you haven’t (then run \(commands.joined(separator: " or "))):"
  }

  /// Copyable Terminal command to sign in on `device` for already-installed agents.
  static func signInCommand(for foundAgentIDs: [String], agents: [AgentSpec], device: RemoteDevice) -> String {
    let login = target(for: device)
    guard foundAgentIDs.count == 1, let id = foundAgentIDs.first else {
      return "ssh \(login)"
    }
    switch id {
    case "claude":
      return "ssh -t \(login) claude"
    case "codex":
      return "ssh -t \(login) 'codex login --device-auth'"
    default:
      if let tui = agents.first(where: { $0.id == id })?.tuiCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
        !tui.isEmpty
      {
        return "ssh -t \(login) \(tui.contains(where: \.isWhitespace) ? RemoteCommand.quote(tui) : tui)"
      }
      return "ssh \(login)"
    }
  }

  /// Copyable Terminal command to install and sign in to a supported CLI on a fresh server.
  static func installCommand(for agentID: String, device: RemoteDevice) -> String? {
    let login = target(for: device)
    switch agentID {
    case "claude":
      // Its own installer: a new server has no Node.js, and this needs neither that nor root.
      return "ssh -t \(login) 'curl -fsSL https://claude.ai/install.sh | bash && ~/.local/bin/claude'"
    case "codex":
      return "ssh -t \(login) 'npm install -g @openai/codex && codex login --device-auth'"
    default:
      return nil
    }
  }

  /// Leaves plain paths like `~/.ssh/id_ed25519` unquoted, while preserving tilde expansion
  /// and quoting spaces or shell metacharacters.
  private static func shellPath(_ path: String) -> String {
    let safe = path.unicodeScalars.allSatisfy { s in
      s.isASCII
        && (CharacterSet.alphanumerics.contains(s)
          || "._/~@:+-".unicodeScalars.contains(s))
    }
    if safe { return path }
    if path.hasPrefix("~/") {
      return "~/" + RemoteCommand.quote(String(path.dropFirst(2)))
    }
    return RemoteCommand.quote(path)
  }
}

/// Host-key confirmation card reused in `DeviceEditor` and `AddRemoteProjectSheet` so
/// trusting a new SSH host looks and behaves identically everywhere.
struct HostKeyConfirmationCard: View {
  let destination: String
  let key: RemoteHostKey
  let trusting: Bool
  let onTrust: () -> Void
  let onDismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.shield.fill")
          .foregroundStyle(Theme.amber)
        Text("Confirm host key for \(destination)")
          .font(Theme.ui(12, .semibold))
          .foregroundStyle(Theme.text)
      }
      if let detail = hostKeyDetail(from: key) {
        Text(detail)
          .settingsNote(Theme.textDim)
      }
      Text(key.fingerprint)
        .font(Theme.mono(11.5))
        .foregroundStyle(Theme.text)
        .textSelection(.enabled)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
      Text("Only trust this key if you recognize the server’s fingerprint.")
        .settingsNote()
      HStack(spacing: 8) {
        Button(trusting ? "Trusting…" : "Trust and Connect") { onTrust() }
          .disabled(trusting)
        Button("Don’t Trust") { onDismiss() }
          .disabled(trusting)
      }
    }
    .padding(10)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.amber.opacity(0.45), lineWidth: 1))
  }

  /// Strips SSH's interactive yes/no question and avoids repeating the SHA256 fingerprint
  /// already shown in the monospaced box below.
  private func hostKeyDetail(from key: RemoteHostKey) -> String? {
    let lines = key.prompt
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .compactMap { line -> String? in
        guard !line.isEmpty else { return nil }
        if line.lowercased().hasPrefix("are you sure you want to continue") { return nil }
        if line.contains(key.fingerprint) {
          let prefix = line.replacingOccurrences(of: key.fingerprint, with: "")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
          if prefix.lowercased().hasSuffix(" is") {
            return String(prefix.dropLast(3)) + ":"
          }
          return prefix.isEmpty ? nil : prefix
        }
        return line
      }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
}

/// SSH hosts where Walrus can run remote project agents. Each device is edited as a local
/// draft so `SettingsView`'s live config save never writes half-typed hosts.
struct DevicesSettings: View {
  private struct PendingAddressSave {
    let device: RemoteDevice
    let oldName: String
    let running: Int
  }

  @Environment(AppModel.self) private var model
  /// The saved device whose editor is open.
  @State var expanded: UUID?
  /// True while the inline "Add Device" editor is open.
  @State var adding = false
  /// Snapshots can seed the open editor's check result without touching the network.
  var previewCheckState: DeviceCheckState?
  @State private var confirmRemoval: RemoteDevice?
  @State private var confirmDisableRunning: Int?
  @State private var confirmAddressSave: PendingAddressSave?

  static let featureSummary =
    "Run coding agents on another Mac or Linux server over SSH. Agents keep working there when "
    + "this Mac sleeps, loses its network, or quits Walrus, and pick up where they left off when "
    + "you’re back. This feature is new."

  var body: some View {
    SettingsPage {
      SettingsSection {
        SettingToggle(.remoteDevices, Self.featureSummary, isOn: remoteEnabledBinding)
      }

      if model.config.remoteDevicesEnabled {
        if !model.config.devices.isEmpty || adding {
          SettingsSection {
            ForEach(model.config.devices) { device in
              DeviceRow(device: device, expanded: expanded == device.id) {
                withAnimation(Theme.snappy) {
                  adding = false
                  expanded = expanded == device.id ? nil : device.id
                }
              }
              if expanded == device.id {
                DeviceEditor(
                  existing: device,
                  previewCheckState: previewCheckState,
                  onSave: { requestSave($0) },
                  onCancel: { withAnimation(Theme.snappy) { expanded = nil } },
                  onRemove: { requestRemove(device) }
                )
                .id(device.id)
              }
            }
            if adding {
              DeviceEditor(
                existing: nil,
                previewCheckState: previewCheckState,
                saveTitle: "Add Device",
                onSave: { add($0) },
                onCancel: { withAnimation(Theme.snappy) { adding = false } },
                onRemove: nil
              )
              .id("new-device")
            }
          }
        }

        // Kept always mounted while enabled so search and the Settings catalog check find
        // `.deviceList` even when no devices have been added yet.
        SettingsSection(
          note: (model.config.devices.isEmpty ? "" : "Next: right-click a project and choose Copies on Devices… to run its chats there, or use Add Remote Project… for a folder that is already on a server. ")
            + "Walrus uses this Mac’s SSH setup (~/.ssh/config, ssh-agent) and stores no passwords. "
            + "Agents use the login they already have on the server."
        ) {
          LabeledContent {
            Button("Add Device") {
              withAnimation(Theme.snappy) {
                expanded = nil
                adding = true
              }
            }
            .disabled(adding)
          } label: {
            SettingLabel(
              .deviceList,
              model.config.devices.isEmpty
                ? "No devices yet. Add an SSH host to run agents on another machine."
                : "Add another SSH host to run agents on another machine.")
          }
          .setting(.deviceList)
        }
      }
    }
    .confirmationDialog(
      "Turn off Remote Devices?",
      isPresented: Binding(get: { confirmDisableRunning != nil }, set: { if !$0 { confirmDisableRunning = nil } }),
      presenting: confirmDisableRunning
    ) { _ in
      Button("Turn Off", role: .destructive) { disableRemoteDevices() }
      Button("Cancel", role: .cancel) { confirmDisableRunning = nil }
    } message: { count in
      Text(
        "\(count == 1 ? "1 agent is" : "\(count) agents are") running on remote devices. Turning this off will stop "
          + "\(count == 1 ? "that running turn" : "those running turns"). Your remote chats will stay in Walrus, "
          + "but won’t be able to run until Remote Devices is turned on again."
      )
    }
    .confirmationDialog(
      confirmAddressSave.map { "Save changes to \($0.oldName)?" } ?? "Save changes?",
      isPresented: Binding(get: { confirmAddressSave != nil }, set: { if !$0 { confirmAddressSave = nil } }),
      presenting: confirmAddressSave
    ) { pending in
      Button("Save and Disconnect", role: .destructive) { commitSave(pending.device) }
      Button("Cancel", role: .cancel) { confirmAddressSave = nil }
    } message: { pending in
      Text(
        "Changing \(pending.oldName)’s connection settings will stop "
          + "\(pending.running == 1 ? "1 running agent" : "\(pending.running) running agents") on it. "
          + "Save and disconnect?"
      )
    }
    .confirmationDialog(
      confirmRemoval.map { "Remove \($0.displayName)?" } ?? "Remove device?",
      isPresented: Binding(get: { confirmRemoval != nil }, set: { if !$0 { confirmRemoval = nil } }),
      presenting: confirmRemoval
    ) { device in
      Button("Remove Device", role: .destructive) { remove(device.id) }
      Button("Cancel", role: .cancel) { confirmRemoval = nil }
    } message: { device in
      Text(removalMessage(for: device))
    }
  }

  private var remoteEnabledBinding: Binding<Bool> {
    Binding(
      get: { model.config.remoteDevicesEnabled },
      set: { on in
        if on {
          withAnimation(Theme.snappy) { model.config.remoteDevicesEnabled = true }
          model.saveConfig()
        } else {
          let running = runningRemoteAgentCount()
          if running > 0 {
            confirmDisableRunning = running
          } else {
            disableRemoteDevices()
          }
        }
      })
  }

  private func disableRemoteDevices() {
    confirmDisableRunning = nil
    withAnimation(Theme.snappy) {
      adding = false
      expanded = nil
      model.config.remoteDevicesEnabled = false
    }
    model.saveConfig()
  }

  private func add(_ device: RemoteDevice) {
    withAnimation(Theme.snappy) {
      model.config.devices.append(device)
      adding = false
      expanded = nil
    }
    model.saveConfig()
  }

  private func requestSave(_ device: RemoteDevice) {
    guard let index = model.config.devices.firstIndex(where: { $0.id == device.id }) else { return }
    let existing = model.config.devices[index]
    let endpointChanged = !RemoteDeviceEndpoint(existing).sameTarget(as: RemoteDeviceEndpoint(device))
    let running = endpointChanged ? runningAgentCount(on: existing) : 0
    if running > 0 {
      confirmAddressSave = PendingAddressSave(device: device, oldName: existing.displayName, running: running)
    } else {
      commitSave(device)
    }
  }

  private func commitSave(_ device: RemoteDevice) {
    confirmAddressSave = nil
    guard let index = model.config.devices.firstIndex(where: { $0.id == device.id }) else { return }
    withAnimation(Theme.snappy) {
      model.config.devices[index] = device
      expanded = nil
    }
    model.saveConfig()
  }

  private func requestRemove(_ device: RemoteDevice) {
    if affectedProjects(on: device).isEmpty && runningAgentCount(on: device) == 0 {
      remove(device.id)
    } else {
      confirmRemoval = device
    }
  }

  private func remove(_ id: UUID) {
    confirmRemoval = nil
    withAnimation(Theme.snappy) {
      if expanded == id { expanded = nil }
      model.config.devices.removeAll { $0.id == id }
    }
    model.saveConfig()
  }

  /// Remote projects on `device`, plus local projects that have a remote copy there.
  private func affectedProjects(on device: RemoteDevice) -> [Project] {
    model.projects.filter {
      $0.remote?.deviceID == device.id
        || ($0.copies?.contains { $0.location.deviceID == device.id } ?? false)
    }
  }

  private func runningAgentCount(on device: RemoteDevice) -> Int {
    model.threads.filter { thread in
      guard !thread.isHidden, model.existingSession(thread.id)?.isBusy == true else { return false }
      return model.project(for: thread)?.location(ofAnchor: thread.cwd)?.deviceID == device.id
    }.count
  }

  private func runningRemoteAgentCount() -> Int {
    model.threads.filter { thread in
      !thread.isHidden && model.isRemote(thread) && model.existingSession(thread.id)?.isBusy == true
    }.count
  }

  private func removalMessage(for device: RemoteDevice) -> String {
    let affected = affectedProjects(on: device)
    let list = { (projects: [Project]) in projects.map { "“\($0.name)”" }.joined(separator: ", ") }
    let there = affected.filter(\.isRemote), copied = affected.filter { !$0.isRemote }
    let running = runningAgentCount(on: device)
    var parts: [String] = []
    if running > 0 { parts.append(running == 1 ? "1 running agent will be stopped." : "\(running) running agents will be stopped.") }
    if !there.isEmpty {
      parts.append("\(list(there)) \(there.count == 1 ? "is" : "are") on this device. The chats stay in Walrus to read, but can’t run again, even if you add this server back later.")
    }
    if !copied.isEmpty {
      parts.append("Chats in \(list(copied)) that ran on \(device.displayName) stay to read, but can’t run again. Chats on this Mac aren’t affected.")
    }
    return parts.joined(separator: " ")
  }
}

private struct DeviceRow: View {
  let device: RemoteDevice
  let expanded: Bool
  let toggle: () -> Void

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 10) {
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Theme.textMuted)
          .rotationEffect(.degrees(expanded ? 90 : 0))
        Image(systemName: "server.rack")
          .font(.system(size: 13))
          .foregroundStyle(expanded ? Theme.accent : Theme.textDim)
          .frame(width: 18)
        VStack(alignment: .leading, spacing: 1) {
          Text(device.displayName)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
          if let address = addressLine {
            Text(address)
              .font(Theme.mono(11))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
        }
        Spacer(minLength: 8)
        checkSummary
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(expanded ? "Hide \(device.displayName)’s settings" : "Edit \(device.displayName)")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
  }

  /// Shown beneath the display name when the device has a custom name or a non-default port.
  private var addressLine: String? {
    let address = device.port.map { "\(device.destination):\($0)" } ?? device.destination
    return address == device.displayName ? nil : address
  }

  @ViewBuilder private var checkSummary: some View {
    if let checked = device.lastChecked {
      let count = device.agents?.count ?? 0
      HStack(spacing: 5) {
        Circle()
          .fill(count > 0 ? Theme.green : Theme.amber)
          .frame(width: 6, height: 6)
        Text(checkedText(count: count, date: checked))
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
      }
    } else {
      Text("Not checked")
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textMuted)
    }
  }

  private func checkedText(count: Int, date: Date) -> String {
    let when = date.formatted(.relative(presentation: .named))
    if device.agents == nil { return "Checked \(when)" }
    if count == 0 { return "No agents · \(when)" }
    return "\(count) \(count == 1 ? "agent" : "agents") · \(when)"
  }
}

/// Inline editor for adding or changing a `RemoteDevice`. Reused in `DevicesSettings` and
/// `AddRemoteProjectSheet` so connection checks and host-key confirmation behave identically.
struct DeviceEditor: View {
  @Environment(AppModel.self) private var model
  let existing: RemoteDevice?
  var previewCheckState: DeviceCheckState?
  var indented: Bool = true
  var saveTitle: String = "Save"
  /// The next step connects at once, so a new host key has to be settled before saving.
  var needsCheck = false
  let onSave: (RemoteDevice) -> Void
  let onCancel: (() -> Void)?
  let onRemove: (() -> Void)?

  @State private var draftID: UUID
  @State private var hostInput: String
  @State private var name: String
  @State private var portText: String
  @State private var identityFile: String
  @State private var checkedAgents: [String]?
  @State private var lastChecked: Date?
  /// Endpoint that produced `lastChecked`, so unpacking an already-checked `ssh` command
  /// into equivalent fields doesn't discard its check result.
  @State private var checkedEndpoint: RemoteDeviceEndpoint?
  @State private var checkState: DeviceCheckState
  /// User override for expanding/collapsing the install guide; nil defaults to expanded only
  /// when no agents were found.
  @State private var installGuideExpanded: Bool?
  @State private var isUnpacking = false
  /// Incremented on every connection-field edit or new check so stale background replies drop.
  @State private var checkGeneration = 0
  @State private var checkTask: Task<Void, Never>?

  init(
    existing: RemoteDevice?,
    previewCheckState: DeviceCheckState? = nil,
    indented: Bool = true,
    saveTitle: String = "Save",
    needsCheck: Bool = false,
    onSave: @escaping (RemoteDevice) -> Void,
    onCancel: (() -> Void)? = nil,
    onRemove: (() -> Void)? = nil
  ) {
    self.existing = existing
    self.previewCheckState = previewCheckState
    self.indented = indented
    self.saveTitle = saveTitle
    self.needsCheck = needsCheck
    self.onSave = onSave
    self.onCancel = onCancel
    self.onRemove = onRemove
    _draftID = State(initialValue: existing?.id ?? UUID())
    _hostInput = State(initialValue: existing?.destination ?? "")
    _name = State(initialValue: existing?.name ?? "")
    _portText = State(initialValue: existing?.port.map(String.init) ?? "")
    _identityFile = State(initialValue: existing?.identityFile ?? "")
    _checkedAgents = State(initialValue: existing?.agents)
    _lastChecked = State(initialValue: existing?.lastChecked)
    _checkedEndpoint = State(initialValue: existing.flatMap { $0.lastChecked != nil ? RemoteDeviceEndpoint($0) : nil })
    _checkState = State(initialValue: previewCheckState ?? .idle)
  }

  private static let labelWidth: CGFloat = 104

  private var isBusy: Bool {
    if case .checking = checkState { return true }
    if case .trusting = checkState { return true }
    return false
  }

  /// Resolves the current draft fields (including a typed `ssh …` command) into a device or
  /// a human-readable validation problem. Explicit Port and Identity file fields always take
  /// precedence over `-p` / `-i` embedded in `hostInput`.
  private var resolved: (device: RemoteDevice?, problem: String?) {
    let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedKey = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !trimmedHost.isEmpty else {
      return (nil, "Enter a host, like user@host or an alias from ~/.ssh/config.")
    }

    guard var device = RemoteDevice.parse(trimmedHost) else {
      let looksLikeCommand =
        trimmedHost.contains(where: \.isWhitespace) || trimmedHost.hasPrefix("ssh://")
      if looksLikeCommand {
        return (
          nil,
          "Walrus only reads host, -p, -i, and -l from a pasted ssh command. Remove extra flags, "
            + "or put them in ~/.ssh/config and enter that host alias here."
        )
      }
      let raw = RemoteDevice(destination: trimmedHost)
      return (nil, raw.problem ?? "“\(trimmedHost)” isn’t a valid SSH host.")
    }

    device.id = draftID
    device.name = trimmedName
    if !trimmedPort.isEmpty {
      guard let parsedPort = Int(trimmedPort) else {
        return (nil, "The port must be between 1 and 65535.")
      }
      device.port = parsedPort
    }
    if !trimmedKey.isEmpty {
      device.identityFile = trimmedKey
    }
    if let problem = device.problem {
      return (nil, problem)
    }
    device.agents = checkedAgents
    device.lastChecked = lastChecked
    return (device, nil)
  }

  var body: some View {
    let current = resolved
    VStack(alignment: .leading, spacing: 9) {
      field("Host", help: "user@host, an alias from ~/.ssh/config, or a pasted ssh command") {
        placeholderField("Host", text: $hostInput, placeholder: "user@host, alias, or ssh command", mono: true)
          .onSubmit { unpackHostInputIfNeeded() }
      }
      field("Name", help: "Optional label shown in Walrus") {
        placeholderField("Name", text: $name, placeholder: current.device?.destination ?? "Optional", mono: false)
      }
      field("Port", help: "Leave blank to use SSH’s default") {
        placeholderField("Port", text: $portText, placeholder: "Default", mono: true)
          .frame(width: 96, alignment: .leading)
      }
      field("Identity file", help: "Optional private key on this Mac") {
        HStack(spacing: 6) {
          placeholderField("Identity file", text: $identityFile, placeholder: "Default (SSH config / agent)", mono: true)
            .labelsHidden()
            .settingsField()
          Button("Choose…") { chooseIdentityFile() }
            .fixedSize()
        }
      }

      if let problem = current.problem,
        !hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !portText.isEmpty || !identityFile.isEmpty
      {
        Text(problem)
          .settingsNote(Theme.red)
          .padding(.leading, Self.labelWidth + 10)
      }

      // Connection check trigger and status output.
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Button(isBusy ? "Checking…" : "Check Connection") { startCheck() }
            .disabled(isBusy || current.device == nil)
            .help("Connect over SSH to verify access and detect installed agents")
          if isBusy {
            ProgressView().controlSize(.small)
          } else if needsCheck && lastChecked == nil {
            Text("Check the connection before adding this device.")
              .settingsNote()
          }
        }
        checkStatusView(device: current.device ?? existing)
      }
      .padding(.leading, Self.labelWidth + 10)

      HStack(spacing: 8) {
        if let onRemove {
          Button("Remove Device", role: .destructive) { onRemove() }
            .disabled(isBusy)
        }
        Spacer(minLength: 8)
        if let onCancel {
          Button("Cancel") {
            cancelInFlightCheck()
            onCancel()
          }
          .keyboardShortcut(.cancelAction)
        }
        Button(saveTitle) {
          // Save `resolved.device` directly without re-unpacking `hostInput`, so explicit Port
          // or Identity file edits always keep precedence over `-p`/`-i` in a typed ssh command.
          guard let device = resolved.device else { return }
          cancelInFlightCheck()
          onSave(device)
        }
        .disabled(current.device == nil || isBusy || (needsCheck && lastChecked == nil))
        .help(needsCheck && lastChecked == nil ? "Check the connection first" : "")
      }
      .padding(.leading, Self.labelWidth + 10)
      .padding(.top, 2)
    }
    .padding(.leading, indented ? 20 : 0)
    .autocorrectionDisabled()
    .onChange(of: hostInput) { old, new in
      if old != new {
        // Unpack a pasted `ssh -p … -i … user@host` immediately without fighting character typing.
        if !isUnpacking, new.count - old.count > 2 {
          unpackHostInputIfNeeded()
        }
        addressChanged()
      }
    }
    .onChange(of: portText) { old, new in
      if old != new { addressChanged() }
    }
    .onChange(of: identityFile) { old, new in
      if old != new { addressChanged() }
    }
    .onDisappear {
      cancelInFlightCheck()
    }
  }

  /// Drawn with an explicit placeholder overlay because plain `TextField` ignores prompt color
  /// inside `settingsForm()` and would render empty hints at full text brightness.
  private func placeholderField(
    _ label: String, text: Binding<String>, placeholder: String, mono: Bool
  ) -> some View {
    TextField(label, text: text, prompt: Text(verbatim: ""))
      .font(mono ? Theme.mono(12) : Theme.ui(13))
      .foregroundStyle(Theme.text)
      .overlay(alignment: .leading) {
        if text.wrappedValue.isEmpty {
          Text(placeholder)
            .font(mono ? Theme.mono(12) : Theme.ui(13))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
  }

  private func field<Control: View>(
    _ title: String, help: String = "", @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(title)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.textDim)
        .frame(width: Self.labelWidth, alignment: .leading)
        .accessibilityHidden(true)
      control()
        .labelsHidden()
        .modifier(DeviceFieldChrome(isWrapped: title == "Identity file"))
    }
    .help(help)
  }

  @ViewBuilder
  private func checkStatusView(device: RemoteDevice?) -> some View {
    let destination = device?.destination ?? hostInput
    switch checkState {
    case .idle, .checking:
      EmptyView()
    case .unknownHost(let key), .trusting(let key):
      HostKeyConfirmationCard(
        destination: destination,
        key: key,
        trusting: checkState == .trusting(key),
        onTrust: { trustAndReconnect(key) },
        onDismiss: { checkState = .idle }
      )
    case .succeeded(let check):
      checkSucceededView(check, device: device)
    case .failed(let error):
      HStack(alignment: .top, spacing: 6) {
        Image(systemName: "xmark.octagon.fill")
          .foregroundStyle(Theme.red)
          .padding(.top, 1)
        Text(error.message)
          .settingsNote(Theme.red)
          .textSelection(.enabled)
      }
      .padding(9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.red.opacity(0.35), lineWidth: 1))
    }
  }

  @ViewBuilder
  private func checkSucceededView(_ check: RemoteCheck, device: RemoteDevice?) -> some View {
    let missingEnabled = model.config.agents.filter { $0.enabled && !check.agents.contains($0.id) }
    let installable = device.map { dev in
      missingEnabled.compactMap { spec -> (spec: AgentSpec, command: String)? in
        RemoteSSHCommands.installCommand(for: spec.id, device: dev).map { (spec, $0) }
      }
    } ?? []
    let otherMissing = missingEnabled.filter { spec in
      device.map { RemoteSSHCommands.installCommand(for: spec.id, device: $0) == nil } ?? true
    }

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(Theme.green)
        Text(check.os.isEmpty ? "Connected" : "Connected · \(check.os)")
          .font(Theme.ui(12, .medium))
          .foregroundStyle(Theme.text)
      }

      Text(foundAgentsText(check.agents))
        .settingsNote(Theme.textDim)
        .textSelection(.enabled)

      if !check.agents.isEmpty, let device {
        VStack(alignment: .leading, spacing: 3) {
          Text(RemoteSSHCommands.signInPrompt(for: check.agents, agents: model.config.agents))
            .settingsNote()
          CommandCopyChip(
            command: RemoteSSHCommands.signInCommand(
              for: check.agents, agents: model.config.agents, device: device))
        }
      }

      if let note = nodeStatusNote(for: check) {
        HStack(alignment: .top, spacing: 5) {
          Image(systemName: note.isWarning ? "exclamationmark.triangle.fill" : "info.circle")
            .font(.system(size: 11))
            .foregroundStyle(note.isWarning ? Theme.amber : Theme.textMuted)
            .padding(.top, 1)
          Text(note.text)
            .settingsNote(note.isWarning ? Theme.amber : Theme.textMuted)
            .textSelection(.enabled)
        }
      }

      if !missingEnabled.isEmpty, device != nil {
        let isExpanded = installGuideExpanded ?? check.agents.isEmpty
        if check.agents.isEmpty {
          installGuideContent(installable: installable, others: otherMissing, hasNpm: check.hasNpm, showHeader: true)
            .padding(.top, 2)
        } else {
          VStack(alignment: .leading, spacing: 5) {
            Button {
              withAnimation(Theme.snappy) { installGuideExpanded = !isExpanded }
            } label: {
              HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                  .font(.system(size: 9, weight: .semibold))
                  .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(installToggleTitle(installable: installable))
                  .font(Theme.ui(11, .medium))
              }
              .foregroundStyle(Theme.textDim)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
              installGuideContent(
                installable: installable, others: otherMissing, hasNpm: check.hasNpm, showHeader: false)
            }
          }
          .padding(.top, 2)
        }
      }
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
  }

  @ViewBuilder
  private func installGuideContent(
    installable: [(spec: AgentSpec, command: String)],
    others: [AgentSpec],
    hasNpm: Bool,
    showHeader: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      if showHeader {
        Text("Install an agent in Terminal, then click Check Connection again:")
          .settingsNote(Theme.textDim)
      }
      if installable.contains(where: { $0.spec.id == "codex" }) && !hasNpm {
        Text("Codex installs with npm, so it needs Node.js on the server first. Claude doesn’t.")
          .settingsNote()
      }
      ForEach(installable, id: \.spec.id) { item in
        VStack(alignment: .leading, spacing: 2) {
          Text(item.spec.name)
            .font(Theme.ui(11, .semibold))
            .foregroundStyle(Theme.textDim)
          CommandCopyChip(command: item.command)
        }
      }
      if !others.isEmpty {
        let names = others.map(\.name).joined(separator: ", ")
        Text("Other enabled agents (\(names)): install their CLI on the server, then check again.")
          .settingsNote()
      }
    }
  }

  private func installToggleTitle(installable: [(spec: AgentSpec, command: String)]) -> String {
    if installable.count == 1, let first = installable.first {
      return "Install \(first.spec.name) or other agents"
    }
    return "Install more agents"
  }

  /// Node.js is downloaded into `~/.walrus` automatically when missing or too old, so those
  /// states are informational. Only a new-enough Node.js without `npm` needs a warning.
  private func nodeStatusNote(for check: RemoteCheck) -> (text: String, isWarning: Bool)? {
    guard check.nodeProblem != nil else { return nil }
    let minimum = AdapterInstaller.minimumNodeMajor
    if let node = check.node, let major = AdapterInstaller.parseNodeMajor(node), major >= minimum, !check.hasNpm {
      return (
        "Node.js \(node) is installed, but npm wasn’t found. Install npm there so Claude and Codex adapters can install.",
        true
      )
    }
    if let node = check.node, !node.isEmpty {
      return (
        "This device has Node.js \(node)—Walrus will download its own copy into ~/.walrus when an agent starts.",
        false
      )
    }
    return (
      "Node.js wasn’t found—Walrus will download its own copy into ~/.walrus when an agent starts.",
      false
    )
  }

  private func foundAgentsText(_ ids: [String]) -> String {
    if ids.isEmpty { return "No supported agents found on this device yet." }
    let names = ids.map { model.agentName($0) }
    return "Agents found: \(names.joined(separator: ", "))"
  }

  /// Moves `-p` and `-i` out of a pasted `ssh …` command into the dedicated fields without
  /// overwriting a Port or Identity file the user already entered.
  private func unpackHostInputIfNeeded() {
    let trimmed = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = RemoteDevice.parse(trimmed) else { return }
    let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedKey = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
    let fillPort = trimmedPort.isEmpty ? parsed.port : nil
    let fillKey = trimmedKey.isEmpty ? parsed.identityFile : nil
    let hasChanges = parsed.destination != trimmed || fillPort != nil || fillKey != nil
    guard hasChanges else { return }
    isUnpacking = true
    hostInput = parsed.destination
    if let p = fillPort { portText = String(p) }
    if let key = fillKey { identityFile = key }
    isUnpacking = false
    addressChanged()
  }

  /// Editing any connection field invalidates previous check state and any in-flight check,
  /// unless the resolved endpoint still matches what was just checked.
  private func addressChanged() {
    guard !isUnpacking else { return }
    if let candidate = resolved.device, let checkedEndpoint,
      RemoteDeviceEndpoint(candidate).sameTarget(as: checkedEndpoint)
    {
      return
    }
    cancelInFlightCheck()
    checkedAgents = nil
    lastChecked = nil
    checkedEndpoint = nil
    installGuideExpanded = nil
    if previewCheckState == nil { checkState = .idle }
  }

  private func cancelInFlightCheck() {
    checkGeneration += 1
    checkTask?.cancel()
    checkTask = nil
  }

  private func startCheck() {
    // `resolved` reads a typed ssh command as it is: unpacking it here would edit the fields,
    // which cancels the check just started.
    guard !Snapshots.isIsolatedRun, let candidate = resolved.device else { return }
    cancelInFlightCheck()
    let gen = checkGeneration
    let agents = model.config.agents
    installGuideExpanded = nil
    checkState = .checking
    checkTask = Task {
      let outcome = await Task.detached(priority: .userInitiated) {
        RemoteConnection.check(candidate, agents: agents)
      }.value
      guard !Task.isCancelled, gen == checkGeneration else { return }
      await handleCheckOutcome(outcome, for: candidate, generation: gen)
    }
  }

  /// Only called after the user explicitly clicks "Trust and Connect".
  private func trustAndReconnect(_ key: RemoteHostKey) {
    guard !Snapshots.isIsolatedRun, let candidate = resolved.device else { return }
    cancelInFlightCheck()
    let gen = checkGeneration
    let agents = model.config.agents
    checkState = .trusting(key)
    checkTask = Task {
      let trustError = await Task.detached(priority: .userInitiated) {
        RemoteConnection.trust(key, of: candidate)
      }.value
      guard !Task.isCancelled, gen == checkGeneration else { return }
      if let trustError {
        checkState = .failed(trustError)
        return
      }
      let outcome = await Task.detached(priority: .userInitiated) {
        RemoteConnection.check(candidate, agents: agents)
      }.value
      guard !Task.isCancelled, gen == checkGeneration else { return }
      await handleCheckOutcome(outcome, for: candidate, generation: gen)
    }
  }

  @MainActor
  private func handleCheckOutcome(
    _ outcome: Result<RemoteCheck, RemoteError>, for candidate: RemoteDevice, generation gen: Int
  ) async {
    switch outcome {
    case .success(let check):
      applyCheckSuccess(check, for: candidate)
    case .failure(let error) where error.kind == .unknownHost:
      let key = await Task.detached(priority: .userInitiated) {
        RemoteConnection.unknownHostKey(of: candidate)
      }.value
      guard !Task.isCancelled, gen == checkGeneration else { return }
      if let key {
        checkState = .unknownHost(key)
      } else {
        checkState = .failed(
          RemoteError(
            kind: .unknownHost,
            message: RemoteSSHCommands.unknownHostFallbackMessage(
              for: candidate, retryAction: "click Check Connection again")))
      }
    case .failure(let error):
      checkState = .failed(error)
    }
  }

  private func applyCheckSuccess(_ check: RemoteCheck, for candidate: RemoteDevice) {
    let now = Date()
    checkedAgents = check.agents
    lastChecked = now
    checkedEndpoint = RemoteDeviceEndpoint(candidate)
    installGuideExpanded = nil
    checkState = .succeeded(check)
    // Persist the check result on the saved device right away when its saved address matches
    // what was just checked; unsaved address edits wait for Save.
    if let index = model.config.devices.firstIndex(where: { $0.id == candidate.id }),
      RemoteDeviceEndpoint(model.config.devices[index]).sameTarget(as: RemoteDeviceEndpoint(candidate))
    {
      model.config.devices[index].agents = check.agents
      model.config.devices[index].lastChecked = now
      model.saveConfig()
    }
  }

  @MainActor
  private func chooseIdentityFile() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    panel.prompt = "Choose Key"
    let sshDir = URL(fileURLWithPath: Paths.expand("~/.ssh"))
    if FileManager.default.fileExists(atPath: sshDir.path) {
      panel.directoryURL = sshDir
    }
    if panel.runModal() == .OK, let url = panel.url {
      identityFile = (url.path as NSString).abbreviatingWithTildeInPath
    }
  }
}

/// Compact monospaced command row with a one-click copy button.
private struct CommandCopyChip: View {
  let command: String
  @State private var copied = false

  var body: some View {
    HStack(alignment: .center, spacing: 6) {
      Text(command)
        .font(Theme.mono(10.5))
        .foregroundStyle(Theme.textDim)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 4)
      Button {
        NSPasteboard.copyText(command)
        copied = true
        Task {
          try? await Task.sleep(for: .seconds(1.5))
          copied = false
        }
      } label: {
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(copied ? Theme.green : Theme.textMuted)
          .frame(width: 20, height: 20)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(copied ? "Copied" : "Copy command")
      .accessibilityLabel(copied ? "Copied" : "Copy command")
    }
    .padding(.leading, 7)
    .padding(.trailing, 3)
    .padding(.vertical, 3)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(5)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(5)).stroke(Theme.border, lineWidth: 1))
  }
}

/// Applies `settingsField()` unless the control already styled its own inner field (Identity file).
private struct DeviceFieldChrome: ViewModifier {
  let isWrapped: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    if isWrapped {
      content
    } else {
      content.settingsField()
    }
  }
}
