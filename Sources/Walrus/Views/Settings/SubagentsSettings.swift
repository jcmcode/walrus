import AppKit
import SwiftUI
import WalrusCore

/// Settings › Subagents: which agents can start each other and how those subagents run, the
/// bridge's live health, applying changes to open sessions, and the setup flow again.
struct SubagentsSettings: View {
  @Environment(AppModel.self) private var model
  @State private var readiness: [String: SubagentCoordinator.AgentReadiness] = [:]
  @State private var applyStatus: String?
  @State private var skillError: String?
  @State private var showSetupSheet = false

  var body: some View {
    @Bindable var model = model
    let helperFound = model.subagentCoordinator.resolvedHelperPath != nil

    let on = model.config.subagentsEnabled
    SettingsPage {
      SettingsSection {
        SettingToggle(
          .subagents, "Any agent you allow below can hand work to another as a full session.",
          isOn: $model.config.subagentsEnabled)
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            Circle()
              .fill(statusColor(helperFound: helperFound))
              .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
              Text(statusHeadline(helperFound: helperFound))
              Text(statusSubtitle(helperFound: helperFound))
                .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
                .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Setup…") { showSetupSheet = true }
              .help("Go through the subagent setup again")
            Button("Apply to Sessions") { applyNow() }
              .disabled(!on || !helperFound)
              .help("Reconnect open sessions with these settings")
          }
          if let applyStatus {
            Label(applyStatus, systemImage: "checkmark.circle.fill").settingsNote()
          }
        }
        .setting(.subagentBridge)
      }

      SettingsSection(
        SettingID.subagentRoles.title,
        note: "An agent that can start others gets Walrus's subagent tools and skill in its sessions."
      ) {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 9) {
          GridRow {
            Text("Agent").frame(maxWidth: .infinity, alignment: .leading)
            Text("Can start others").gridColumnAlignment(.center)
            Text("Can be started").gridColumnAlignment(.center)
          }
          .font(Theme.ui(11, .semibold)).foregroundStyle(Theme.textMuted)
          ForEach($model.config.agents) { $spec in
            let info = readiness[spec.id]
            Hairline().gridCellColumns(3)
            GridRow {
              HStack(spacing: 10) {
                AgentLogo(agent: spec.id, size: 16).frame(width: 18).opacity(spec.enabled ? 1 : 0.5)
                VStack(alignment: .leading, spacing: 2) {
                  Text(spec.name).foregroundStyle(spec.enabled ? Theme.text : Theme.textMuted)
                  if !spec.enabled {
                    Text("Off in Agents").settingsNote()
                  } else if let info {
                    (Text(info.chatStatus).foregroundStyle(info.acpReady ? Theme.green : Theme.amber)
                      + Text(" · \(info.transportCaption)").foregroundStyle(Theme.textMuted))
                      .font(Theme.ui(11)).lineLimit(1)
                  }
                }
              }
              roleSwitch("\(spec.name) can start others", $spec.canInvokeSubagents)
                .disabled(!spec.enabled || !on)
              roleSwitch("\(spec.name) can be started", $spec.allowAsSubagent)
                .disabled(!spec.enabled || !on)
            }
          }
        }
        .padding(.vertical, 3)
        .setting(.subagentRoles)
      }

      SettingsSection("How subagents run") {
        SettingToggle(.subagentApprove, isOn: $model.config.subagentAutoApprove)
        Picker(selection: $model.config.subagentMaxDepth) {
          Text("1 level (no subagents of subagents)").tag(1)
          Text("2 levels").tag(2)
          Text("3 levels").tag(3)
          Text("4 levels").tag(4)
          if ![1, 2, 3, 4].contains(model.config.subagentMaxDepth) {
            Text("\(model.config.subagentMaxDepth) levels").tag(model.config.subagentMaxDepth)
          }
        } label: {
          SettingLabel(.subagentDepth)
        }
        .setting(.subagentDepth)
        Picker(selection: $model.config.subagentWorktreePolicy) {
          Text("Same folder unless asked (default)").tag(SubagentWorktreePolicy.preferInherit)
          Text("New worktree unless asked").tag(SubagentWorktreePolicy.preferWorktree)
          Text("Always a new worktree").tag(SubagentWorktreePolicy.require)
          Text("Never a new worktree").tag(SubagentWorktreePolicy.forbid)
        } label: {
          SettingLabel(.subagentWorktrees)
        }
        .setting(.subagentWorktrees)
      }
      .disabled(!on)

      SettingsSection {
        SettingToggle(
          .subagentSkill,
          "In ~/.agents/skills and ~/.claude/skills, kept current by app updates. Subagent tools work in Chat and Terminal UI without it.",
          isOn: Binding(
            get: { model.globalSubagentSkillEnabled },
            set: { setGlobalSkill($0) }
          ))
        if let skillError {
          Text(skillError).settingsNote(Theme.red)
        }
      }
    }
    .task(id: model.config.agents) { await refreshDiagnostics() }
    .sheet(isPresented: $showSetupSheet) {
      SubagentSetupSheet(isFirstRun: false)
        .environment(model)
    }
  }

  private func roleSwitch(_ title: String, _ isOn: Binding<Bool>) -> some View {
    Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini)
  }

  private func statusColor(helperFound: Bool) -> Color {
    if !model.config.subagentsEnabled { return Theme.textFaint }
    if !helperFound || !model.subagentBridgeRunning { return Theme.amber }
    return Theme.green
  }

  private func statusHeadline(helperFound: Bool) -> String {
    if !model.config.subagentsEnabled { return "Subagents are off" }
    if !helperFound { return "The walrus-mcp helper is missing" }
    if !model.subagentBridgeRunning { return "The bridge isn't running" }
    return "Ready in Chat, and in Claude, Codex and Antigravity Terminal UI"
  }

  private func statusSubtitle(helperFound: Bool) -> String {
    if !model.config.subagentsEnabled { return "Turn on to let agents spawn and message each other" }
    if !helperFound { return "Rebuild with scripts/bundle.sh --install or swift build" }
    return model.sessionHost?.bridgePath ?? model.subagentCoordinator.bridge.socketPath
  }

  private func refreshDiagnostics() async {
    guard let probed = await probeReadiness(model.config.agents) else { return }
    readiness = probed
  }

  private func applyNow() {
    let result = model.applySubagentConfigToSessions()
    if result.reconnected > 0 && result.deferred > 0 {
      applyStatus =
        "Applied to \(result.reconnected) open session\(result.reconnected == 1 ? "" : "s") (\(result.deferred) active/TUI will update on next restart)."
    } else if result.reconnected > 0 {
      applyStatus =
        "Applied to \(result.reconnected) open session\(result.reconnected == 1 ? "" : "s")."
    } else if result.deferred > 0 {
      applyStatus =
        "Saved. \(result.deferred) active/TUI session\(result.deferred == 1 ? "" : "s") will apply on next reconnect or restart."
    } else {
      applyStatus = "Saved. It applies when sessions start."
    }
  }

  private func setGlobalSkill(_ install: Bool) {
    skillError = nil
    do {
      try model.setGlobalSubagentSkillEnabled(install)
      model.saveConfig()
    } catch {
      skillError = error.localizedDescription
    }
  }
}

// MARK: - Guided Setup Flow (First-Run + Re-runnable Anytime)

/// Guided setup sheet for configuring and applying Cross-Agent Subagents to all
/// Walrus-managed agents. Shown once on initial setup and re-openable anytime from
/// Settings → Subagents, the Welcome screen, or ⌘K Command Palette.
struct SubagentSetupSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var isFirstRun: Bool = true

  @State private var draftAgents: [AgentSpec] = []
  /// What the sheet opened with: only a field changed from this is written back, so a toggle
  /// flipped in the Settings window meanwhile isn't rolled back by an untouched control.
  @State private var loaded = SubagentSheetSnapshot()
  @State private var enabled = true
  @State private var autoApprove = true
  @State private var maxDepth = 3
  @State private var installGlobalSkill = false
  @State private var readiness: [String: SubagentCoordinator.AgentReadiness] = [:]
  @State private var errorMessage: String?

  var body: some View {
    let helperReady = model.subagentCoordinator.resolvedHelperPath != nil

    VStack(spacing: 0) {
      // Header
      HStack(alignment: .top, spacing: 12) {
        ZStack {
          RoundedRectangle(cornerRadius: 9)
            .fill(Theme.purple.opacity(0.14))
            .frame(width: 38, height: 38)
            .overlay(
              RoundedRectangle(cornerRadius: 9).stroke(Theme.purple.opacity(0.35), lineWidth: 1))
          Image(systemName: "point.3.connected.trianglepath.dotted")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(Theme.purple)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text("Set Up Cross-Agent Subagents")
            .font(Theme.ui(15, .semibold))
            .foregroundStyle(Theme.text)
          Text(
            "Let any agent in Walrus launch and message other agents (Claude, Codex, Antigravity, Grok, Cursor, or custom) as full interactive subagents — automatically in Chat, and in Terminal UI for Claude, Codex and Antigravity."
          )
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 4)
      }
      .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
      .background(Theme.sidebar)

      Hairline()

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if !helperReady {
            HStack(spacing: 8) {
              Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.amber)
              Text("walrus-mcp binary wasn't found next to Walrus. Build with `scripts/bundle.sh --install` so agents can connect.")
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.textDim)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .outlined(Theme.amber.opacity(0.1), stroke: Theme.amber.opacity(0.35), radius: Theme.radiusLarge)
          }

          // Master toggle card
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Enable Cross-Agent Subagents")
                .font(Theme.ui(12.5, .semibold))
                .foregroundStyle(Theme.text)
              Text("Walrus runs a private local MCP bridge and injects it per session with zero global config edits.")
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.textMuted)
            }
            Spacer()
            Toggle("", isOn: $enabled)
              .labelsHidden()
              .toggleStyle(.switch)
          }
          .padding(12)
          .setupCard()

          // Agents matrix
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              SectionLabel("Agents to configure")
              Spacer()
              SectionLabel("Invoke")
                .frame(width: 58, alignment: .center)
              SectionLabel("Target")
                .frame(width: 58, alignment: .center)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
              ForEach(Array(draftAgents.enumerated()), id: \.element.id) { idx, spec in
                let info = readiness[spec.id]
                if idx > 0 { Hairline() }
                HStack(spacing: 9) {
                  AgentLogo(agent: spec.id, size: 15)
                    .frame(width: 20)
                  VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                      Text(spec.name)
                        .font(Theme.ui(12.5, .medium))
                        .foregroundStyle(spec.enabled ? Theme.text : Theme.textMuted)
                      statusBadge(spec: spec, info: info)
                    }
                    if spec.enabled, let info {
                      Text(info.transportCaption)
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.textFaint)
                    }
                  }
                  Spacer()
                  Toggle("", isOn: $draftAgents[idx].canInvokeSubagents)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(!enabled || !spec.enabled)
                    .frame(width: 58, alignment: .center)
                    .help("Attach Walrus MCP bridge to \(spec.name)")
                  Toggle("", isOn: $draftAgents[idx].allowAsSubagent)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(!enabled || !spec.enabled)
                    .frame(width: 58, alignment: .center)
                    .help("Allow other agents to spawn \(spec.name) as a subagent")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
              }
            }
            .setupCard()
          }
          .opacity(enabled ? 1 : 0.5)

          // Execution defaults
          VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Defaults")
              .padding(.horizontal, 4)

            VStack(spacing: 0) {
              defaultRow(
                "Auto-approve subagent permissions",
                "Automatically approve permission requests from subagents running in permissive modes."
              ) {
                smallSwitch($autoApprove)
              }
              Hairline()
              defaultRow("Max nesting depth", "Allow subagents to spawn their own subagents up to this depth.") {
                Picker("", selection: $maxDepth) {
                  Text("1 level").tag(1)
                  Text("2 levels").tag(2)
                  Text("3 levels").tag(3)
                  Text("4 levels").tag(4)
                }
                .labelsHidden()
                .frame(width: 110)
              }
              Hairline()
              defaultRow(
                "Install walrus-subagents skill globally",
                "App updates keep the skill in ~/.agents/skills and ~/.claude/skills current."
              ) {
                smallSwitch($installGlobalSkill)
              }
            }
            .setupCard()
          }
          .opacity(enabled ? 1 : 0.5)

          if let errorMessage {
            Text(errorMessage)
              .font(Theme.ui(11.5))
              .foregroundStyle(Theme.red)
          }
        }
        .padding(20)
      }

      Hairline()

      // Footer
      HStack(spacing: 10) {
        Text("You can change this anytime in Settings → Subagents.")
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textFaint)
        Spacer()
        Button(isFirstRun ? "Not Now" : "Cancel") {
          if isFirstRun {
            model.config.subagentsSetupComplete = true
            model.saveConfig()
          }
          dismiss()
        }
        .buttonStyle(.plain)
        .font(Theme.ui(12, .medium))
        .foregroundStyle(Theme.textDim)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .outlined(Theme.raised, radius: Theme.radius)

        Button {
          applyAndClose()
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "checkmark")
              .font(.system(size: 10.5, weight: .bold))
            Text(enabled ? "Apply to Agents" : "Save")
              .font(Theme.ui(12, .semibold))
          }
          .foregroundStyle(Theme.onAccent)
          .padding(.horizontal, 14).padding(.vertical, 6)
          .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20).padding(.vertical, 12)
      .background(Theme.sidebar)
    }
    .frame(width: 560, height: 540)
    .background(Theme.bg)
    .onAppear { loadDraft() }
    .task { await probeAgents() }
  }

  private func defaultRow<Control: View>(
    _ title: String, _ detail: String, @ViewBuilder control: () -> Control
  ) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(Theme.ui(12, .medium))
          .foregroundStyle(Theme.text)
        Text(detail)
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textMuted)
      }
      Spacer()
      control()
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
  }

  private func smallSwitch(_ isOn: Binding<Bool>) -> some View {
    Toggle("", isOn: isOn)
      .labelsHidden()
      .toggleStyle(.switch)
      .controlSize(.small)
  }

  @ViewBuilder
  private func statusBadge(spec: AgentSpec, info: SubagentCoordinator.AgentReadiness?) -> some View {
    if !spec.enabled {
      subagentTag("Disabled", color: Theme.textMuted)
    } else if let info {
      subagentTag(info.chatStatus, color: info.acpReady ? Theme.green : Theme.amber)
    } else {
      subagentTag("Checking…", color: Theme.textFaint)
    }
  }

  private func loadDraft() {
    draftAgents = model.config.agents
    enabled = model.config.subagentsEnabled
    autoApprove = model.config.subagentAutoApprove
    maxDepth = model.config.subagentMaxDepth
    installGlobalSkill = model.globalSubagentSkillEnabled
    loaded = SubagentSheetSnapshot(
      agents: draftAgents, enabled: enabled, autoApprove: autoApprove, maxDepth: maxDepth)
  }

  private func probeAgents() async {
    guard let probed = await probeReadiness(model.config.agents) else { return }
    readiness = probed
  }

  private func applyAndClose() {
    errorMessage = nil
    do {
      try model.setGlobalSubagentSkillEnabled(installGlobalSkill)
    } catch {
      errorMessage = "Could not update global skill: \(error.localizedDescription)"
      return
    }
    // Only fields the user changed here, onto the config as it is now.
    for draft in draftAgents {
      guard let i = model.config.agents.firstIndex(where: { $0.id == draft.id }),
        let before = loaded.agents.first(where: { $0.id == draft.id })
      else { continue }
      if draft.canInvokeSubagents != before.canInvokeSubagents {
        model.config.agents[i].canInvokeSubagents = draft.canInvokeSubagents
      }
      if draft.allowAsSubagent != before.allowAsSubagent {
        model.config.agents[i].allowAsSubagent = draft.allowAsSubagent
      }
    }
    if enabled != loaded.enabled { model.config.subagentsEnabled = enabled }
    if autoApprove != loaded.autoApprove { model.config.subagentAutoApprove = autoApprove }
    if maxDepth != loaded.maxDepth { model.config.subagentMaxDepth = maxDepth }
    model.config.subagentsSetupComplete = true
    model.applySubagentConfigToSessions()
    dismiss()
  }
}

/// The values the setup sheet loaded, to tell what the user changed.
private struct SubagentSheetSnapshot {
  var agents: [AgentSpec] = []
  var enabled = true
  var autoApprove = true
  var maxDepth = 3
}

/// Probes every agent off the main thread; nil when the calling task was cancelled meanwhile.
@MainActor
private func probeReadiness(_ agents: [AgentSpec]) async -> [String: SubagentCoordinator.AgentReadiness]? {
  let probed = await Task.detached(priority: .utility) {
    SubagentCoordinator.probeReadiness(for: agents)
  }.value
  guard !Task.isCancelled else { return nil }
  return Dictionary(probed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
}

extension View {
  /// Panel fill and hairline border of the setup sheet's cards.
  fileprivate func setupCard() -> some View {
    background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
  }
}

private extension SubagentCoordinator.AgentReadiness {
  var chatStatus: String {
    if acpReady { return acpInstalled ? "Ready" : "Install on first use" }
    if !nodeReady { return "Needs Node \(AdapterInstaller.minimumNodeMajor)+" }
    return usesNpmAdapter ? "Needs npm" : "Not found"
  }

  var transportCaption: String {
    let chat = acpReady ? "Chat (ACP) MCP" : "Chat (ACP) unavailable"
    guard tuiMCPSupported else { return chat }
    let terminal = tuiInstalled ? "Terminal UI MCP & skill" : "Terminal UI CLI not found"
    return "\(chat) · \(terminal)"
  }
}
