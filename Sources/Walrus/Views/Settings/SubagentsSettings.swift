import AppKit
import SwiftUI
import WalrusCore

/// Settings → Subagents: configure cross-agent MCP + skill injection per agent,
/// inspect live bridge health, apply immediately to open sessions, or relaunch the setup flow.
struct SubagentsSettings: View {
  @Environment(AppModel.self) private var model
  @State private var readiness: [String: SubagentCoordinator.AgentReadiness] = [:]
  @State private var applyStatus: String?
  @State private var skillError: String?
  @State private var showSetupSheet = false

  var body: some View {
    @Bindable var model = model
    let helperFound = model.subagentCoordinator.resolvedHelperPath != nil

    Form {
      Section("Bridge Status") {
        Toggle("Enable cross-agent subagents", isOn: $model.config.subagentsEnabled)

        HStack(spacing: 8) {
          Circle()
            .fill(statusColor(helperFound: helperFound))
            .frame(width: 8, height: 8)
          VStack(alignment: .leading, spacing: 2) {
            Text(statusHeadline(helperFound: helperFound))
              .font(.callout.weight(.medium))
            Text(statusSubtitle(helperFound: helperFound))
              .font(.system(.caption, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          Button("Setup Flow…") { showSetupSheet = true }
          Button("Apply to Sessions") { applyNow() }
            .disabled(!model.config.subagentsEnabled || !helperFound)
        }

        if let applyStatus {
          HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(applyStatus).font(.caption).foregroundStyle(.secondary)
          }
        }
      }

      Section {
        HStack {
          Text("Agent").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          Spacer()
          Text("Can invoke").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(width: 78, alignment: .center)
          Text("As subagent").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(width: 82, alignment: .center)
        }

        ForEach($model.config.agents) { $spec in
          let info = readiness[spec.id]
          HStack(spacing: 8) {
            AgentLogo(agent: spec.id, size: 14)
              .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Text(spec.name)
                  .foregroundStyle(spec.enabled ? .primary : .secondary)
                readinessPill(spec: spec, info: info)
              }
              if spec.enabled, let info {
                Text(info.transportCaption)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
            }
            Spacer()
            Toggle("", isOn: $spec.canInvokeSubagents)
              .labelsHidden()
              .toggleStyle(.switch)
              .controlSize(.small)
              .disabled(!spec.enabled || !model.config.subagentsEnabled)
              .frame(width: 78, alignment: .center)
            Toggle("", isOn: $spec.allowAsSubagent)
              .labelsHidden()
              .toggleStyle(.switch)
              .controlSize(.small)
              .disabled(!spec.enabled || !model.config.subagentsEnabled)
              .frame(width: 82, alignment: .center)
          }
          .padding(.vertical, 2)
        }
      } header: {
        Text("Participating Agents")
      } footer: {
        Text("“Can invoke” attaches the Walrus MCP bridge and skill to that agent. “As subagent” lets other agents launch it.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Section("Execution & Safety") {
        Toggle("Auto-approve permissions inside spawned subagents", isOn: $model.config.subagentAutoApprove)
          .disabled(!model.config.subagentsEnabled)
        Picker("Max nesting depth", selection: $model.config.subagentMaxDepth) {
          Text("1 (direct subagents only)").tag(1)
          Text("2 levels").tag(2)
          Text("3 levels").tag(3)
          Text("4 levels").tag(4)
          if ![1, 2, 3, 4].contains(model.config.subagentMaxDepth) {
            Text("\(model.config.subagentMaxDepth) levels").tag(model.config.subagentMaxDepth)
          }
        }
        .disabled(!model.config.subagentsEnabled)
        Picker("Worktree policy", selection: $model.config.subagentWorktreePolicy) {
          Text("Prefer inherit (default)").tag(SubagentWorktreePolicy.preferInherit)
          Text("Prefer worktree").tag(SubagentWorktreePolicy.preferWorktree)
          Text("Require worktree").tag(SubagentWorktreePolicy.require)
          Text("Forbid worktree").tag(SubagentWorktreePolicy.forbid)
        }
        .disabled(!model.config.subagentsEnabled)
      }

      Section {
        Toggle(
          "Install walrus-subagents skill globally",
          isOn: Binding(
            get: { model.globalSubagentSkillEnabled },
            set: { setGlobalSkill($0) }
          )
        )
        if let skillError {
          Text(skillError).font(.caption).foregroundStyle(.red)
        }
      } header: {
        Text("Packaged Skill")
      } footer: {
        Text("Walrus installs the global skill in ~/.agents/skills and keeps it current with app updates. You can turn it off and still use the subagent tools in Chat and Terminal UI.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
    .task(id: model.config.agents) { await refreshDiagnostics() }
    .sheet(isPresented: $showSetupSheet) {
      SubagentSetupSheet(isFirstRun: false)
        .environment(model)
    }
  }

  private func statusColor(helperFound: Bool) -> Color {
    if !model.config.subagentsEnabled { return .secondary }
    if !helperFound || !model.subagentBridgeRunning { return .orange }
    return .green
  }

  private func statusHeadline(helperFound: Bool) -> String {
    if !model.config.subagentsEnabled { return "Cross-agent subagents disabled" }
    if !helperFound { return "walrus-mcp helper binary not found" }
    if !model.subagentBridgeRunning { return "Bridge not running" }
    return "Bridge active — auto-applied to Chat, and to Claude, Codex and Antigravity Terminal UI"
  }

  private func statusSubtitle(helperFound: Bool) -> String {
    if !model.config.subagentsEnabled { return "Turn on to let agents spawn and message each other" }
    if !helperFound { return "Rebuild with scripts/bundle.sh --install or swift build" }
    return model.sessionHost?.bridgePath ?? model.subagentCoordinator.bridge.socketPath
  }

  @ViewBuilder
  private func readinessPill(spec: AgentSpec, info: SubagentCoordinator.AgentReadiness?) -> some View {
    if !spec.enabled {
      pill("Disabled", color: .secondary)
    } else if let info {
      pill(info.chatStatus, color: info.acpReady ? .green : .orange)
    }
  }

  private func pill(_ text: String, color: Color) -> some View {
    Text(text)
      .font(.system(size: 9.5, weight: .medium, design: .monospaced))
      .foregroundStyle(color)
      .padding(.horizontal, 5).padding(.vertical, 1)
      .background(color.opacity(0.14), in: Capsule())
  }

  private func refreshDiagnostics() async {
    let agents = model.config.agents
    let probed = await Task.detached(priority: .utility) {
      SubagentCoordinator.probeReadiness(for: agents)
    }.value
    guard !Task.isCancelled else { return }
    readiness = Dictionary(probed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
      applyStatus = "Saved and active — applies automatically when sessions start."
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
            .background(Theme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.amber.opacity(0.35), lineWidth: 1))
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
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
          .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))

          // Agents matrix
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text("AGENTS TO CONFIGURE")
                .font(Theme.mono(9.5, .semibold))
                .foregroundStyle(Theme.textMuted)
              Spacer()
              Text("INVOKE")
                .font(Theme.mono(9, .semibold))
                .foregroundStyle(Theme.textFaint)
                .frame(width: 58, alignment: .center)
              Text("TARGET")
                .font(Theme.mono(9, .semibold))
                .foregroundStyle(Theme.textFaint)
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
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
          }
          .opacity(enabled ? 1 : 0.5)

          // Execution defaults
          VStack(alignment: .leading, spacing: 8) {
            Text("DEFAULTS")
              .font(Theme.mono(9.5, .semibold))
              .foregroundStyle(Theme.textMuted)
              .padding(.horizontal, 4)

            VStack(spacing: 0) {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("Auto-approve subagent permissions")
                    .font(Theme.ui(12, .medium))
                    .foregroundStyle(Theme.text)
                  Text("Automatically approve permission requests from subagents running in permissive modes.")
                    .font(Theme.ui(11))
                    .foregroundStyle(Theme.textMuted)
                }
                Spacer()
                Toggle("", isOn: $autoApprove)
                  .labelsHidden()
                  .toggleStyle(.switch)
                  .controlSize(.small)
              }
              .padding(.horizontal, 12).padding(.vertical, 9)

              Hairline()

              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("Max nesting depth")
                    .font(Theme.ui(12, .medium))
                    .foregroundStyle(Theme.text)
                  Text("Allow subagents to spawn their own subagents up to this depth.")
                    .font(Theme.ui(11))
                    .foregroundStyle(Theme.textMuted)
                }
                Spacer()
                Picker("", selection: $maxDepth) {
                  Text("1 level").tag(1)
                  Text("2 levels").tag(2)
                  Text("3 levels").tag(3)
                  Text("4 levels").tag(4)
                }
                .labelsHidden()
                .frame(width: 110)
              }
              .padding(.horizontal, 12).padding(.vertical, 9)

              Hairline()

              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("Install walrus-subagents skill globally")
                    .font(Theme.ui(12, .medium))
                    .foregroundStyle(Theme.text)
                  Text("App updates keep the skill in ~/.agents/skills/walrus-subagents current.")
                    .font(Theme.ui(11))
                    .foregroundStyle(Theme.textMuted)
                }
                Spacer()
                Toggle("", isOn: $installGlobalSkill)
                  .labelsHidden()
                  .toggleStyle(.switch)
                  .controlSize(.small)
              }
              .padding(.horizontal, 12).padding(.vertical, 9)
            }
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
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
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))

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

  @ViewBuilder
  private func statusBadge(spec: AgentSpec, info: SubagentCoordinator.AgentReadiness?) -> some View {
    if !spec.enabled {
      badge("Disabled", color: Theme.textMuted)
    } else if let info {
      badge(info.chatStatus, color: info.acpReady ? Theme.green : Theme.amber)
    } else {
      badge("Checking…", color: Theme.textFaint)
    }
  }

  private func badge(_ text: String, color: Color) -> some View {
    Text(text)
      .font(Theme.mono(9.5, .medium))
      .foregroundStyle(color)
      .padding(.horizontal, 5).padding(.vertical, 1)
      .background(color.opacity(0.14), in: Capsule())
  }

  private func loadDraft() {
    draftAgents = model.config.agents
    enabled = model.config.subagentsEnabled
    autoApprove = model.config.subagentAutoApprove
    maxDepth = model.config.subagentMaxDepth
    installGlobalSkill = model.globalSubagentSkillEnabled
  }

  private func probeAgents() async {
    let agents = model.config.agents
    let probed = await Task.detached(priority: .utility) {
      SubagentCoordinator.probeReadiness(for: agents)
    }.value
    guard !Task.isCancelled else { return }
    readiness = Dictionary(probed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  private func applyAndClose() {
    errorMessage = nil
    do {
      try model.setGlobalSubagentSkillEnabled(installGlobalSkill)
    } catch {
      errorMessage = "Could not update global skill: \(error.localizedDescription)"
      return
    }
    model.config.agents = draftAgents
    model.config.subagentsEnabled = enabled
    model.config.subagentAutoApprove = autoApprove
    model.config.subagentMaxDepth = maxDepth
    model.config.subagentsSetupComplete = true
    model.applySubagentConfigToSessions()
    dismiss()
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
