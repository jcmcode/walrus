import SwiftUI
import WalrusCore

/// ⌘N: pick agent + project (+ optional new worktree) and an optional first message.
struct NewThreadSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State var project: Project
  @State private var selectedAgent: String?
  @State private var newWorktree = false
  @State private var branch = ""
  @State private var existingBranches: [String] = []
  @State private var firstMessage = ""
  @State private var error: String?
  @State private var working = false
  /// Open the new thread in Walrus chat or straight in the agent's own terminal UI.
  @AppStorage("newThreadTerminalUI") private var terminalUI = false
  @FocusState private var messageFocused: Bool

  private var enabledAgents: [AgentSpec] { model.config.agents.filter(\.enabled) }

  private var agent: String {
    if let selectedAgent, enabledAgents.contains(where: { $0.id == selectedAgent }) { return selectedAgent }
    return model.preferredAgent(for: project)
  }

  private var trimmedBranch: String { branch.trimmingCharacters(in: .whitespaces) }

  private var canCreate: Bool {
    !working && !agent.isEmpty && !(newWorktree && trimmedBranch.isEmpty)
  }

  private var worktreePreviewPath: String? {
    guard newWorktree, !trimmedBranch.isEmpty else { return nil }
    let safe = trimmedBranch.replacingOccurrences(of: "/", with: "__")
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
        Text("New Thread")
          .font(Theme.ui(14, .semibold))
          .foregroundStyle(Theme.text)
        Spacer()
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
          Text("AGENT")
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(Theme.textMuted)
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
                .background(
                  active ? tint.opacity(0.14) : Theme.panel,
                  in: RoundedRectangle(cornerRadius: Theme.corner(7))
                )
                .overlay(
                  RoundedRectangle(cornerRadius: Theme.corner(7))
                    .stroke(active ? tint.opacity(0.65) : Theme.border, lineWidth: 1)
                )
              }
              .buttonStyle(.plain)
            }
          }
        }

        // Project selector
        VStack(alignment: .leading, spacing: 6) {
          Text("PROJECT")
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(Theme.textMuted)
          HStack {
            Image(systemName: "folder")
              .font(.system(size: 11.5))
              .foregroundStyle(Theme.blue)
            Picker("", selection: $project) {
              ForEach(model.projects) { Text($0.name).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            Spacer()
            Text((project.path as NSString).abbreviatingWithTildeInPath)
              .font(Theme.mono(10.5))
              .foregroundStyle(Theme.textFaint)
              .lineLimit(1).truncationMode(.head)
          }
          .padding(.horizontal, 10).padding(.vertical, 6)
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
          .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.border, lineWidth: 1))
        }

        // Worktree toggle + branch
        VStack(alignment: .leading, spacing: 8) {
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
              TextField("Branch name (e.g. feat/auth)", text: $branch)
                .textFieldStyle(.plain)
                .font(Theme.mono(12))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.borderStrong, lineWidth: 1))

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
        }

        // Interface
        VStack(alignment: .leading, spacing: 6) {
          Text("OPEN IN")
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(Theme.textMuted)
          HStack(spacing: 6) {
            interfaceOption("Chat", symbol: "bubble.left", detail: "Walrus chat", selected: !terminalUI) {
              terminalUI = false
            }
            interfaceOption(
              "Terminal UI", symbol: "terminal",
              detail: "\(model.config.agent(agent)?.name ?? "Agent")'s own TUI", selected: terminalUI
            ) { terminalUI = true }
          }
        }

        // First prompt
        VStack(alignment: .leading, spacing: 6) {
          Text("FIRST MESSAGE (OPTIONAL)")
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(Theme.textMuted)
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
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
          .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.borderStrong, lineWidth: 1))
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
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
          .buttonStyle(.plain)
          .keyboardShortcut(.cancelAction)
          .disabled(working)

        Spacer()

        Button { create() } label: {
          HStack(spacing: 6) {
            if working { ProgressView().controlSize(.mini).scaleEffect(0.7) }
            if !working { Image(systemName: terminalUI ? "terminal" : "bubble.left").font(.system(size: 11)) }
            Text(working ? "Creating…" : "Create Thread")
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
      loadBranches()
    }
    .onChange(of: project.id) {
      selectedAgent = nil
      loadBranches()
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
      .background(selected ? Theme.selected : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.corner(7))
          .stroke(selected ? Theme.accent.opacity(0.6) : Theme.border, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func loadBranches() {
    let targetID = project.id
    let path = project.path
    Task {
      let list = await Task.detached(priority: .utility) { Git.branches(path) }.value
      if project.id == targetID { existingBranches = list }
    }
  }

  private func create() {
    let p = project
    let ag = agent
    let msg = promptDisabled ? "" : firstMessage
    let tui = terminalUI
    let wt = newWorktree
    let b = trimmedBranch
    let root = model.config.worktreeRoot
    guard wt else {
      model.startThread(in: p, agent: ag, firstMessage: msg, terminalUI: tui)
      dismiss()
      return
    }
    working = true
    error = nil
    let m = model
    m.preparingThreadWorkspaces += 1
    Task {
      defer { m.preparingThreadWorkspaces -= 1 }
      let result = await Task.detached { Git.addWorktree(repo: p.path, branch: b, root: root) }.value
      working = false
      switch result {
      case .success(let path):
        m.startThread(
          in: p, agent: ag, cwd: path, branch: b, isWorktree: true, firstMessage: msg, terminalUI: tui)
        dismiss()
      case .failure(let e):
        error = e.message
      }
    }
  }
}
