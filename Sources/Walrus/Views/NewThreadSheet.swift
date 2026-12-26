import SwiftUI
import WalrusCore

struct NewThreadSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State var project: Project
  /// Snapshot override; live use reads cached agent offers.
  var previewOffers: [AgentOffer]?
  @State private var offers: [AgentOffer]?
  /// Kept per agent so switching agents preserves each agent's choices.
  @State private var launches: [String: ThreadLaunchOptions] = [:]

  /// Nil on remote devices: local offers don't reflect remote agents.
  private var offer: AgentOffer? { elsewhere ? nil : (previewOffers ?? offers)?.first { $0.id == agent } }
  private var launch: ThreadLaunchOptions {
    if elsewhere { return .init() }
    return (launches[agent] ?? model.rememberedLaunch(agent: agent, in: project.id) ?? .init()).normalized(for: offer)
  }
  private func updateLaunch(_ f: (inout ThreadLaunchOptions) -> Void) {
    var l = launch
    f(&l)
    launches[agent] = l.normalized(for: offer)
  }
  @State private var selectedAgent: String?
  @State private var newWorktree = false
  @State private var branch = ""
  @State private var existingBranches: [String] = []
  /// Nil keeps the default behavior (branch from the main checkout's current HEAD).
  @State private var startBranch: String?
  @State private var baseBranchOptions: [String] = []
  @State private var currentHeadBranch: String?
  /// Fallback branch suffix when the first message yields no valid branch characters (e.g. CJK, emoji).
  @State private var fallbackBranchID = String(UUID().uuidString.prefix(6)).lowercased()
  @State private var firstMessage = ""
  @State private var error: String?
  @State private var working = false
  @AppStorage("newThreadTerminalUI") private var prefersTerminalUI = false
  /// Remote devices run chat only (TUI and Git live on the device).
  private var terminalUI: Bool { prefersTerminalUI && !elsewhere && !staysChat }
  /// Prevents switching back to Terminal UI when a message was typed for a remote project (Create would drop it).
  @State private var staysChat = false
  private var isolates: Bool { newWorktree && !elsewhere }
  @State private var copyID: UUID?
  private var target: DeviceCopy? { model.copies(of: project).first { $0.id == copyID } }
  private var elsewhere: Bool { project.isRemote || target != nil }
  @State private var hasEdits = false
  @State private var includesEdits = false
  var previewCopy: UUID?
  @FocusState private var messageFocused: Bool

  private var enabledAgents: [AgentSpec] {
    target.map { model.availableAgents(on: $0.device) } ?? model.availableAgents(in: project)
  }

  private var agent: String {
    if let selectedAgent, enabledAgents.contains(where: { $0.id == selectedAgent }) { return selectedAgent }
    return model.preferredAgent(for: project, on: target?.device)
  }

  private var trimmedBranch: String { branch.trimmingCharacters(in: .whitespaces) }

  private var derivedBranch: String? {
    guard trimmedBranch.isEmpty, !promptDisabled else { return nil }
    return NewThreadBranch.derived(from: firstMessage, existing: existingBranches, fallbackID: fallbackBranchID)
  }
  private var worktreeBranch: String { trimmedBranch.isEmpty ? derivedBranch ?? "" : trimmedBranch }

  private var canCreate: Bool {
    !working && !agent.isEmpty && !((isolates || target != nil) && worktreeBranch.isEmpty)
  }

  private var worktreePreviewPath: String? {
    guard isolates, !worktreeBranch.isEmpty else { return nil }
    let safe = worktreeBranch.replacingOccurrences(of: "/", with: "__")
    let base = Git.worktreeFolder(repo: project.path, root: model.config.worktreeRoot)
    return ((base + "/" + safe) as NSString).abbreviatingWithTildeInPath
  }

  var body: some View {
    SheetForm(width: 490, working: working) {
      HStack {
        Text("New Agent Session")
          .font(Theme.ui(14, .semibold))
          .foregroundStyle(Theme.text)
        Spacer()
        Button {
          dismiss()
          model.openNewChat(in: project)
        } label: {
          Text("New chat instead")
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("A unified chat: one chat where you pick, and can later switch, the agent and model")
        .disabled(working)
        .padding(.trailing, 8)
        Button { dismiss() } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("Close (⎋)")
        .accessibilityLabel("Close")
        .disabled(working)
      }
    } content: {
      VStack(alignment: .leading, spacing: 14) {
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Agent")
          if enabledAgents.isEmpty {
            // No agent to pick is otherwise a blank row over a dead Create button.
            VStack(alignment: .leading, spacing: 8) {
              Text(model.noAgentMessage(in: project, on: target?.device))
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
              if elsewhere {
                AgentSettingsButton(devices: true, title: "Open Settings…")
              } else {
                Button {
                  dismiss()
                  model.showSetup = true
                } label: {
                  Text("Set Up Walrus…").font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
              }
            }
          }
          AgentCards(agents: enabledAgents, active: agent, selection: $selectedAgent)
        }

        if !terminalUI, !enabledAgents.isEmpty { optionsSection }

        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Project")
          HStack {
            Image(systemName: "folder")
              .font(.system(size: 11.5))
              .foregroundStyle(Theme.blue)
            Picker("", selection: $project) {
              ForEach(model.projects) { Text(model.menuName($0)).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            Spacer()
            Text(model.displayPath(project))
              .font(Theme.mono(10.5))
              .foregroundStyle(Theme.textFaint)
              .lineLimit(1).truncationMode(.head)
          }
          .padding(.horizontal, 10).padding(.vertical, 6)
          .outlined(Theme.panel, radius: Theme.radius)
        }

        if !model.copies(of: project).isEmpty { placeSection }

        if !elsewhere { VStack(alignment: .leading, spacing: 8) {
          Toggle(isOn: $newWorktree) {
            HStack(spacing: 6) {
              Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11))
                .foregroundStyle(newWorktree ? Theme.accent : Theme.textMuted)
              Text("Isolate in a git worktree")
                .font(Theme.ui(12.5, .medium))
                .foregroundStyle(Theme.text)
            }
          }
          .toggleStyle(.switch)
          .controlSize(.small)

          if newWorktree {
            VStack(alignment: .leading, spacing: 6) {
              branchField

              if !baseBranchOptions.isEmpty && !existingBranches.contains(trimmedBranch) {
                HStack(spacing: 6) {
                  Text("From")
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.textMuted)
                  Picker("Start from", selection: $startBranch) {
                    Text(currentHeadBranch.map { "Current HEAD (\($0))" } ?? "Current HEAD").tag(String?.none)
                    Divider()
                    ForEach(baseBranchOptions, id: \.self) { b in
                      Text(b).tag(Optional(b))
                    }
                  }
                  .labelsHidden()
                  .pickerStyle(.menu)
                  .font(Theme.mono(11))
                  .fixedSize()
                  Spacer(minLength: 0)
                }
              }

              if !existingBranches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                  HStack(spacing: 5) {
                    ForEach(existingBranches.prefix(6), id: \.self) { b in
                      Button { branch = b } label: {
                        Text(b)
                          .font(Theme.mono(10))
                          .foregroundStyle(branch == b ? Theme.accent : Theme.textMuted)
                          .padding(.horizontal, 7).padding(.vertical, 3)
                          .background(Theme.raised, in: Capsule())
                          .overlay(Capsule().stroke(branch == b ? Theme.accent.opacity(0.5) : Theme.border, lineWidth: 1))
                      }
                      .buttonStyle(.plain)
                    }
                  }
                }
              }

              if let preview = worktreePreviewPath {
                Text(preview)
                  .font(Theme.mono(10))
                  .foregroundStyle(Theme.textFaint)
                  .lineLimit(1).truncationMode(.middle)
              }
            }
          }
        } }

        if !elsewhere { VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Open in")
          HStack(spacing: 6) {
            interfaceOption("Chat", symbol: "bubble.left", detail: "Walrus chat", selected: !terminalUI) {
              staysChat = false
              prefersTerminalUI = false
            }
            interfaceOption(
              "Terminal UI", symbol: "terminal",
              detail: "\(model.config.agent(agent)?.name ?? "Agent")'s own TUI", selected: terminalUI
            ) { staysChat = false; prefersTerminalUI = true }
          }
        } }

        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("First message (optional)")
          ZStack(alignment: .topLeading) {
            if firstMessage.isEmpty {
              Text(promptDisabled
                ? "Type your first message in the terminal UI"
                : "Describe what you want to work on…")
                .font(Theme.ui(12.5))
                .foregroundStyle(Theme.textFaint)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .allowsHitTesting(false)
            }
            TextField("", text: $firstMessage, axis: .vertical)
              .textFieldStyle(.plain)
              .font(Theme.ui(12.5))
              .foregroundStyle(Theme.text)
              .lineLimit(3...6)
              .padding(.horizontal, 10).padding(.vertical, 8)
              .focused($messageFocused)
              .disabled(promptDisabled)
              .onKeyPress(keys: [.return], phases: .down) { press in
                if press.modifiers.contains(.command), canCreate {
                  create()
                  return .handled
                }
                return .ignored
              }
          }
          .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
        }

        if let error {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.red)
            Text(error).font(Theme.ui(11.5)).foregroundStyle(Theme.red)
          }
        }
      }
    } footer: {
      HStack {
        Button("Cancel") { dismiss() }
          .sheetSecondary(.regular)
          .keyboardShortcut(.cancelAction)
          .disabled(working)

        Spacer()

        Button { create() } label: {
          HStack(spacing: 6) {
            if working {
              ProgressView().controlSize(.mini).scaleEffect(0.7)
            } else {
              Image(systemName: terminalUI ? "terminal" : "bubble.left").font(.system(size: 11))
            }
            Text(working ? "Creating…" : "Start Session")
              .font(Theme.ui(12, .semibold))
          }
          .foregroundStyle(canCreate ? Theme.onAccent : Theme.textMuted)
          .padding(.horizontal, 14).padding(.vertical, 6)
          .background(canCreate ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canCreate)
      }
    }
    .onAppear {
      messageFocused = true
      if let previewCopy { (copyID, hasEdits) = (previewCopy, true) }
      loadBranches()
    }
    .onChange(of: project) { old, new in
      guard old.id != new.id else { return }
      staysChat = (old.isRemote || staysChat || copyID != nil) && !new.isRemote && !firstMessage.isEmpty
      copyID = nil
      selectedAgent = nil
      startBranch = nil
      // Clear per-agent overrides so the new project's remembered defaults apply.
      launches = [:]
      loadBranches()
    }
    .task(id: terminalUI) { await loadOffers() }
    .task(id: target?.id) {
      guard target != nil, !Snapshots.isIsolatedRun else { return }
      let path = project.path
      hasEdits = await Task.detached(priority: .utility) { Git.isDirty(path) }.value
    }
  }

  private var placeSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Run on")
      Picker("Run on", selection: Binding(get: { target?.id }, set: { new in
        // Preserve typed message instead of switching back to Terminal UI.
        staysChat = new == nil && copyID != nil && !firstMessage.isEmpty
        copyID = new
      })) {
        Text("This Mac").tag(UUID?.none)
        ForEach(model.copies(of: project)) { Text($0.device.displayName).tag(Optional($0.id)) }
      }
      .pickerStyle(.menu).labelsHidden().fixedSize()
      if let target {
        branchField
        Text("In a new worktree of \(target.copy.location.path)")
          .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.middle)
        if hasEdits { DeviceEditsToggle(device: target.device.displayName, includes: $includesEdits) }
      }
    }
  }

  @ViewBuilder private var branchField: some View {
    TextField(derivedBranch ?? "Branch name (optional with a first message)", text: $branch)
      .branchFieldStyle()

    if let derivedBranch {
      Text("New branch “\(derivedBranch)”, named from the first message")
        .font(Theme.ui(10.5))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1).truncationMode(.middle)
    }
  }

  @ViewBuilder private var optionsSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel("Options")
      let efforts = offer?.efforts(for: launch.model) ?? []
      let settings = offer?.settings(for: launch.model) ?? []
      if let offer, !offer.models.isEmpty || !efforts.isEmpty || !offer.modes.isEmpty || !settings.isEmpty {
        HStack(spacing: 8) {
          if !offer.models.isEmpty {
            optionMenu("Model", value: launch.model, choices: offer.models) { v in updateLaunch { $0.model = v } }
          }
          if !efforts.isEmpty {
            optionMenu(
              "Effort", value: launch.effort,
              choices: efforts.map { SessionChoice(id: $0, name: $0.capitalized) }
            ) { v in updateLaunch { $0.effort = v } }
          }
          if !offer.modes.isEmpty {
            let auto = ThreadSession.preferredAutoModeID(in: offer.modes)
            let autoName = offer.modes.first { $0.id == auto }?.name
            optionMenu(
              "Mode", value: launch.mode, choices: offer.modes.filter { $0.id != auto },
              defaultLabel: autoName.map { "\($0) (default)" }
            ) { v in updateLaunch { $0.mode = v } }
          }
        }
        // Rows of three to match the row above.
        ForEach(Array(stride(from: 0, to: settings.count, by: 3)), id: \.self) { start in
          HStack(spacing: 8) {
            ForEach(settings[start..<min(start + 3, settings.count)]) { s in
              optionMenu(s.name, value: launch.settings?[s.id], choices: s.choices) { v in
                updateLaunch { $0.setSetting(s.id, v) }
              }
            }
          }
        }
      } else {
        Text(
          elsewhere
            ? "Uses the agent’s defaults on \(target?.device.displayName ?? model.deviceName(project)). You can change them in the chat once it has started."
            : "Model, effort, mode and other settings appear here once this agent has run a session. Default for now.")
          .fixedSize(horizontal: false, vertical: true)
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textFaint)
      }
    }
  }

  private func optionMenu(
    _ title: String, value: String?, choices: [SessionChoice],
    defaultLabel customDefault: String? = nil, set: @escaping (String?) -> Void
  ) -> some View {
    // An agent may advertise a choice literally named "Default"; keep ours distinguishable.
    let clash = choices.contains { $0.id.lowercased() == "default" || $0.name.lowercased() == "default" }
    let defaultLabel = customDefault ?? (clash ? "Agent default" : "Default")
    return Menu {
      Button(defaultLabel) { set(nil) }
      Divider()
      ForEach(choices) { c in Button(c.name) { set(c.id) } }
    } label: {
      VStack(alignment: .leading, spacing: 1) {
        Text(title).font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
        Text(choices.first { $0.id == value }?.name ?? defaultLabel)
          .font(Theme.ui(12, .medium)).foregroundStyle(value == nil ? Theme.textDim : Theme.text)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 10).padding(.vertical, 6)
      .outlined(Theme.panel, radius: Theme.radius)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
  }

  private func loadOffers() async {
    guard !terminalUI, previewOffers == nil, offers == nil else { return }
    if let host = model.sessionHost {
      let fetched = try? await host.fetchOffers()
      guard !Task.isCancelled else { return }
      offers = fetched ?? []
    } else {
      offers = model.localAgentOffers
    }
  }

  /// The chosen agent's TUI can't take a first prompt on its command line.
  private var promptDisabled: Bool {
    guard terminalUI, let spec = model.config.agent(agent) else { return false }
    return !OpenInTerminal.acceptsInitialPrompt(spec)
  }

  private func interfaceOption(
    _ title: String, symbol: String, detail: String, selected: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .foregroundStyle(selected ? Theme.accent : Theme.textMuted)
          .frame(width: 18)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
          Text(detail).font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10).padding(.vertical, 7)
      .frame(maxWidth: .infinity)
      .outlined(
        selected ? Theme.selected : Theme.panel, stroke: selected ? Theme.accent.opacity(0.6) : Theme.border,
        radius: Theme.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func loadBranches() {
    guard !project.isRemote else {
      existingBranches = []
      baseBranchOptions = []
      currentHeadBranch = nil
      return
    }
    let targetID = project.id
    let path = project.path
    Task {
      let (list, bases, head) = await Task.detached(priority: .utility) {
        (Git.branches(path), Git.baseBranchChoices(path), Git.currentBranch(path))
      }.value
      if project.id == targetID {
        existingBranches = list + model.deviceBranches(of: project)
        baseBranchOptions = bases
        currentHeadBranch = head
      }
    }
  }

  private func create(on target: DeviceCopy, agent ag: String, message msg: String, launch opts: ThreadLaunchOptions) {
    let p = project, m = model
    let typed = trimmedBranch, fallbackID = fallbackBranchID
    let edits = hasEdits && includesEdits
    let taken = m.deviceBranches(of: p)
    if taken.contains(typed) {
      error = "Another chat of this project already works on “\(typed)” on a device. Pick another branch name."
      return
    }
    working = true
    error = nil
    m.preparingThreadWorkspaces += 1
    Task {
      defer { m.preparingThreadWorkspaces -= 1 }
      let branch = await Task.detached {
        typed.isEmpty ? NewThreadBranch.derived(from: msg, existing: Git.branches(p.path) + taken, fallbackID: fallbackID) ?? "" : typed
      }.value
      // A name the user typed is used as it is, or refused.
      let result = await m.placeOnDevice(
        target, project: p, branch: branch, spare: typed.isEmpty ? "\(branch)-\(fallbackID)" : branch, includingEdits: edits)
      working = false
      switch result {
      case .failure(let e): error = e.message
      case .success(let placement):
        guard let current = m.projects.first(where: { $0.id == p.id }) else {
          error = await m.discard(placement, on: target) ?? "The project was removed."
          return
        }
        m.startThread(in: current, agent: ag, firstMessage: msg, launch: opts, placement: placement)
        dismiss()
      }
    }
  }

  private func create() {
    let p = project
    let ag = agent
    let msg = promptDisabled ? "" : firstMessage
    let tui = terminalUI
    let wt = isolates
    let typed = trimmedBranch
    let chosenStart = existingBranches.contains(typed) ? nil : startBranch
    let fallbackID = fallbackBranchID
    let root = model.config.worktreeRoot
    let opts = launch
    // Without an offer the picks were never shown, so there is nothing new to remember.
    if !tui, offer != nil { model.rememberLaunch(opts, agent: ag, in: p.id) }
    if let target { return create(on: target, agent: ag, message: msg, launch: opts) }
    guard wt else {
      model.startThread(in: p, agent: ag, firstMessage: msg, terminalUI: tui, launch: opts)
      dismiss()
      return
    }
    working = true
    error = nil
    let m = model
    m.preparingThreadWorkspaces += 1
    Task {
      defer { m.preparingThreadWorkspaces -= 1 }
      let (b, result) = await Task.detached { () -> (String, Result<(path: String, start: String?, freshToken: FreshWorktrees.Token?), GitError>) in
        // Re-check live branches: the sheet's list may be stale/empty, and addWorktree checks out an existing branch.
        let b =
          typed.isEmpty
          ? NewThreadBranch.derived(from: msg, existing: Git.branches(p.path), fallbackID: fallbackID) ?? "" : typed
        guard !b.isEmpty else { return (b, .failure(GitError("Enter a branch name."))) }
        return (b, Git.addWorktreeRecordingStart(repo: p.path, branch: b, root: root, startRef: chosenStart))
      }.value
      switch result {
      case .success(let made):
        let withheld = await m.shouldWithholdDerivedSetup(branch: b, source: p.path, startCommit: made.start)
        guard let current = m.projects.first(where: { $0.id == p.id }) else {
          var message = "The project was removed."
          let rollback = await Task.detached(priority: .utility) {
            Git.rollbackNewWorktree(
              repo: p.path, path: made.path, branch: b, start: made.start, freshToken: made.freshToken)
          }.value
          if case .failure(let err) = rollback {
            message += " \(err.message)"
          }
          working = false
          error = message
          return
        }
        let skipped = withheld ? m.claimWithheldWorktree(made.freshToken, at: made.path, in: current) : false
        let thread = m.startThread(
          in: current, agent: ag, cwd: made.path, branch: b, isWorktree: true, firstMessage: msg, terminalUI: tui,
          launch: opts, worktreeBaseSHA: made.start, freshWorktree: withheld ? nil : made.freshToken)
        if withheld { m.withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived) }
        working = false
        dismiss()
      case .failure(let e):
        working = false
        error = e.message
      }
    }
  }
}

struct AgentCards: View {
  let agents: [AgentSpec]
  let active: String
  @Binding var selection: String?
  var compact = false

  var body: some View {
    HStack(spacing: 8) {
      ForEach(agents) { spec in
        let selected = active == spec.id
        let tint = Theme.agentColor(spec.id)
        Button { selection = spec.id } label: {
          let card = HStack(spacing: 6) {
            AgentLogo(agent: spec.id, size: 13).opacity(selected ? 1 : 0.55)
            Text(spec.name)
              .font(Theme.ui(compact ? 12 : 12.5, selected ? .semibold : .regular))
              .foregroundStyle(selected ? Theme.text : Theme.textDim)
              .lineLimit(1).minimumScaleFactor(compact ? 0.9 : 0.8)
          }
          .padding(.horizontal, 4)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 9)
          .outlined(
            selected ? tint.opacity(0.14) : Theme.panel, stroke: selected ? tint.opacity(0.65) : Theme.border,
            radius: Theme.radius)
          if compact { card.contentShape(Rectangle()) } else { card }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(compact && selected ? .isSelected : [])
      }
    }
  }
}

extension View {
  @MainActor func branchFieldStyle() -> some View {
    textFieldStyle(.plain)
      .font(Theme.mono(12))
      .foregroundStyle(Theme.text)
      .padding(.horizontal, 10).padding(.vertical, 7)
      .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
  }
}
