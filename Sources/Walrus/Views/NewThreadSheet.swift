import SwiftUI
import WalrusCore

/// ⌘N: pick agent + project (+ optional new worktree) and an optional first message.
struct NewThreadSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State var project: Project
  /// Snapshots supply offers directly; live use reads what the agents last advertised.
  var previewOffers: [AgentOffer]?
  @State private var offers: [AgentOffer]?
  /// Picks are kept per agent so switching agents never carries or loses another agent's choices.
  @State private var launches: [String: ThreadLaunchOptions] = [:]

  /// Nil for a device: what this Mac's agents offer says nothing about the ones there.
  private var offer: AgentOffer? { elsewhere ? nil : (previewOffers ?? offers)?.first { $0.id == agent } }
  /// An agent untouched in this sheet starts from what was last used with it in this project.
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
  /// Names the branch when the first message has nothing a branch name can use (CJK, emoji).
  @State private var fallbackBranchID = String(UUID().uuidString.prefix(6)).lowercased()
  @State private var firstMessage = ""
  @State private var error: String?
  @State private var working = false
  /// Open the new thread in Walrus chat or straight in the agent's own terminal UI.
  @AppStorage("newThreadTerminalUI") private var prefersTerminalUI = false
  /// The remembered choices don't reach a project on a device: its TUI and Git are there.
  private var terminalUI: Bool { prefersTerminalUI && !elsewhere && !staysChat }
  /// A message was written for a remote project, where only Chat is offered. Moving to a local
  /// one mustn't bring back a Terminal UI that can't take it: Create would drop the message.
  @State private var staysChat = false
  private var isolates: Bool { newWorktree && !elsewhere }
  /// The project's copy to run on, when it isn't this Mac.
  @State private var copyID: UUID?
  private var target: DeviceCopy? { model.copies(of: project).first { $0.id == copyID } }
  private var elsewhere: Bool { project.isRemote || target != nil }
  @State private var hasEdits = false
  @State private var includesEdits = false
  /// Snapshots start on a copy.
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

  /// An empty field takes its branch from the first message, so naming one is optional.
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
    let root = model.config.worktreeRoot
    let base =
      (root == "sibling" || root.isEmpty)
      ? project.path + ".worktrees"
      : Paths.expand(root) + "/" + URL(fileURLWithPath: project.path).lastPathComponent
    return ((base + "/" + safe) as NSString).abbreviatingWithTildeInPath
  }

  var body: some View {
    VStack(spacing: 0) {
      // Header
      HStack {
        Text("New Agent Session")
          .font(Theme.ui(14, .semibold))
          .foregroundStyle(Theme.text)
        Spacer()
        // The other kind of session: agent and model picked in the chat, switchable later.
        Button {
          let p = project
          let m = model
          dismiss()
          m.openNewChat(in: p)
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
        .disabled(working)
      }
      .padding(.horizontal, 18).padding(.vertical, 13)
      .background(Theme.sidebar)

      Hairline()

      VStack(alignment: .leading, spacing: 14) {
        // Agent selector cards
        VStack(alignment: .leading, spacing: 6) {
          sectionLabel("Agent")
          if enabledAgents.isEmpty {
            // No agent to pick is otherwise a blank row over a dead Create button.
            VStack(alignment: .leading, spacing: 8) {
              Text(model.noAgentMessage(in: project, on: target?.device))
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
              if elsewhere {
                DevicesSettingsButton(title: "Open Settings…")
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
          HStack(spacing: 8) {
            ForEach(enabledAgents) { spec in
              let active = agent == spec.id
              let tint = Theme.agentColor(spec.id)
              Button { selectedAgent = spec.id } label: {
                HStack(spacing: 7) {
                  AgentLogo(agent: spec.id, size: 13)
                    .opacity(active ? 1 : 0.55)
                  Text(spec.name)
                    .font(Theme.ui(12.5, active ? .semibold : .regular))
                    .foregroundStyle(active ? Theme.text : Theme.textDim)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .sheetCard(active ? tint.opacity(0.14) : Theme.panel, border: active ? tint.opacity(0.65) : Theme.border)
              }
              .buttonStyle(.plain)
            }
          }
        }

        if !terminalUI, !enabledAgents.isEmpty { optionsSection }

        // Project selector
        VStack(alignment: .leading, spacing: 6) {
          sectionLabel("Project")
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
          .sheetCard()
        }

        if !model.copies(of: project).isEmpty { placeSection }

        // Worktree toggle + branch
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

        // Interface
        if !elsewhere { VStack(alignment: .leading, spacing: 6) {
          sectionLabel("Open in")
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

        // First prompt
        VStack(alignment: .leading, spacing: 6) {
          sectionLabel("First message (optional)")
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
          .sheetCard(border: Theme.borderStrong)
        }

        if let error {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.red)
            Text(error).font(Theme.ui(11.5)).foregroundStyle(Theme.red)
          }
        }
      }
      .padding(18)

      Hairline()

      // Footer
      HStack {
        Button("Cancel") { dismiss() }
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textDim)
          .padding(.horizontal, 12).padding(.vertical, 6)
          .outlined(Theme.raised, radius: Theme.radius)
          .buttonStyle(.plain)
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
      .padding(.horizontal, 18).padding(.vertical, 12)
      .background(Theme.sidebar)
    }
    .background(Theme.bg)
    .frame(width: 490)
    .disabled(working)
    .interactiveDismissDisabled(working)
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
      // Picks made for the old project would otherwise override the new project's remembered
      // launch (`launch` prefers `launches`), so start each agent from the new defaults.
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

  /// This Mac, or one of the project's copies on devices.
  private var placeSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      sectionLabel("Run on")
      Picker("Run on", selection: Binding(get: { target?.id }, set: { new in
        // As when leaving a remote project: a message written for Chat isn't dropped.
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
      .textFieldStyle(.plain)
      .font(Theme.mono(12))
      .foregroundStyle(Theme.text)
      .padding(.horizontal, 10).padding(.vertical, 7)
      .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)

    if let derivedBranch {
      Text("New branch “\(derivedBranch)”, named from the first message")
        .font(Theme.ui(10.5))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1).truncationMode(.middle)
    }
  }

  /// Model / effort / mode and the agent's other settings, from what this agent advertised on an earlier session.
  /// Everything stays on Default, and can still be changed in chat afterwards.
  @ViewBuilder private var optionsSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      sectionLabel("Options")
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
        // Rows of three, as wide as the row above.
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

  private func sectionLabel(_ title: String) -> some View {
    SectionLabel(title)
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
      .sheetCard()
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
      offers = model.rambleAgentOffers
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
      .sheetCard(selected ? Theme.selected : Theme.panel, border: selected ? Theme.accent.opacity(0.6) : Theme.border)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func loadBranches() {
    guard !project.isRemote else { return existingBranches = [] }
    let targetID = project.id
    let path = project.path
    Task {
      let list = await Task.detached(priority: .utility) { Git.branches(path) }.value
      if project.id == targetID { existingBranches = list + model.deviceBranches(of: project) }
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
        // A derived name is settled against the branches that exist now. The sheet's list
        // loads in the background and can be stale or still empty, and `addWorktree` checks
        // out a branch that already has the name, which would be someone else's work.
        let b =
          typed.isEmpty
          ? NewThreadBranch.derived(from: msg, existing: Git.branches(p.path), fallbackID: fallbackID) ?? "" : typed
        guard !b.isEmpty else { return (b, .failure(GitError("Enter a branch name."))) }
        // The start comes from the creation itself, so it is the commit the branch was cut at.
        return (b, Git.addWorktreeRecordingStart(repo: p.path, branch: b, root: root))
      }.value
      working = false
      switch result {
      case .success(let made):
        m.startThread(
          in: p, agent: ag, cwd: made.path, branch: b, isWorktree: true, firstMessage: msg, terminalUI: tui, launch: opts,
          worktreeBaseSHA: made.start, freshWorktree: made.freshToken)
        dismiss()
      case .failure(let e):
        error = e.message
      }
    }
  }
}

extension View {
  /// Rounded fill with a hairline border: the sheet's pickers, fields and option cards.
  fileprivate func sheetCard(_ fill: Color = Theme.panel, border: Color = Theme.border) -> some View {
    background(fill, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
      .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(border, lineWidth: 1))
  }
}
