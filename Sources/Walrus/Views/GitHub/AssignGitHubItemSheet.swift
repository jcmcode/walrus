import SwiftUI
import WalrusCore

struct AssignGitHubItemSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let request: GitHubAssignRequest
  @State private var selectedAgent: String?
  @State private var newWorktree = true
  @State private var branch = ""
  @State private var message = ""
  @State private var error: String?
  @State private var working = false

  private var item: GitHubItem { request.item }
  private var project: Project { request.project }
  private var agent: String {
    if let preferred = selectedAgent ?? request.agent, model.config.agent(preferred)?.enabled == true {
      return preferred
    }
    return model.preferredAgent(for: project)
  }

  private var canCreate: Bool {
    !working && !agent.isEmpty
      && !(newWorktree && branch.trimmingCharacters(in: .whitespaces).isEmpty)
      && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .top, spacing: 8) {
        GitHubKindIcon(item: item).frame(height: 18)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.title).font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text).lineLimit(2)
          Text(verbatim: "\(project.name) #\(item.number)\(item.author.isEmpty ? "" : " · \(item.author)")")
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 18).padding(.vertical, 13)
      .background(Theme.sidebar)

      Hairline()

      VStack(alignment: .leading, spacing: 16) {
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Agent")
          HStack(spacing: 8) { ForEach(model.availableAgents) { agentCard($0) } }
        }
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("First message")
          TextEditor(text: $message)
            .font(Theme.ui(13))
            .foregroundStyle(Theme.text)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 5).padding(.vertical, 8)
            .frame(minHeight: 140, maxHeight: 260)
            .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
            .accessibilityLabel("First message")
        }
        workspace
        if let error {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
            Text(error).font(Theme.ui(12)).textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
          .foregroundStyle(Theme.red)
        }
      }
      .padding(18)

      Hairline()

      HStack(spacing: 8) {
        GitScreenButton(title: "Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        if working { ProgressView().controlSize(.small) }
        GitScreenButton(
          title: working ? "Starting…" : "Start Chat", symbol: working ? nil : "sparkles", prominent: true
        ) { create() }
          .keyboardShortcut(.defaultAction)
          .disabled(!canCreate)
      }
      .padding(.horizontal, 18).padding(.vertical, 12)
      .background(Theme.sidebar)
    }
    .background(Theme.bg)
    .frame(width: 540)
    .disabled(working)
    .interactiveDismissDisabled(working)
    .onAppear {
      branch = GitHubAssign.branchName(for: item)
      if branch.isEmpty, item.kind == .pullRequest { branch = item.headBranch ?? "" }
      message = GitHubAssign.prompt(for: item)
    }
  }

  private func agentCard(_ spec: AgentSpec) -> some View {
    let active = agent == spec.id
    let tint = Theme.agentColor(spec.id)
    return Button { selectedAgent = spec.id } label: {
      HStack(spacing: 7) {
        AgentLogo(agent: spec.id, size: 13).opacity(active ? 1 : 0.55)
        Text(spec.name)
          .font(Theme.ui(12, active ? .semibold : .regular))
          .foregroundStyle(active ? Theme.text : Theme.textDim)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 9)
      .outlined(
        active ? tint.opacity(0.14) : Theme.panel, stroke: active ? tint.opacity(0.65) : Theme.border,
        radius: Theme.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(active ? .isSelected : [])
  }

  private var workspace: some View {
    VStack(alignment: .leading, spacing: 8) {
      Toggle(isOn: $newWorktree) {
        Text("Work in a new worktree").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
      }
      .toggleStyle(.switch)
      .controlSize(.small)
      if newWorktree {
        TextField("Branch", text: $branch, prompt: Text("issue-12-fix-thing"))
          .textFieldStyle(.plain)
          .font(Theme.mono(12))
          .foregroundStyle(Theme.text)
          .padding(.horizontal, 10).padding(.vertical, 7)
          .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
      }
      if let note = workspaceNote {
        InlineCodeText(
          note, baseFont: Theme.ui(11), monoFont: Theme.mono(11), baseColor: Theme.textMuted, codeColor: Theme.textDim
        )
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var workspaceNote: String? {
    guard newWorktree else { return "Works in the project's own checkout, as it is now." }
    guard item.kind == .pullRequest else { return nil }
    let head = item.headBranch.map { " `\($0)`" } ?? ""
    return item.isCrossRepository
      ? "Fetches the fork's branch\(head) into the local branch above."
      : "Checks out the pull request's branch\(head)."
  }

  private func create() {
    let p = project
    let it = item
    let ag = agent
    let msg = message
    let wt = newWorktree
    let b = branch.trimmingCharacters(in: .whitespaces)
    let root = model.config.worktreeRoot
    working = true
    error = nil
    let m = model
    m.preparingThreadWorkspaces += 1
    // Never run worktree setup (file copies/commands) unasked on fork or unknown-origin PRs.
    let fork = wt && it.mayBeFromFork
    Task {
      defer { m.preparingThreadWorkspaces -= 1 }
      var result = await Task.detached {
        GitHubAssign.prepareWorkspace(repo: p.path, item: it, branch: b, worktree: wt, root: root, deferUpdate: fork)
      }.value
      if case .success(let ws) = result, fork {
        // Mark all threads sharing this checkout before fast-forwarding fork commits so none
        // can spawn a subagent worktree that runs setup on untrusted code.
        let here = Git.canonicalPath(ws.cwd)
        for owner in m.threads
        where owner.isWorktree && Git.canonicalPath(owner.effectiveWorktreePath) == here
        {
          m.withholdWorktreeSetup(from: owner, skipped: false, why: .derived)
        }
        if let commit = ws.pendingUpdate,
          case .failure(let e) = await Task.detached(operation: { GitHubAssign.fastForward(ws.cwd, to: commit) }).value
        {
          // No thread on a checkout that isn't at the pull request's head.
          result = .failure(GitHubError("Couldn't bring the existing worktree up to date: \(e.message)"))
        }
      }
      working = false
      switch result {
      case .success(let ws):
        // Use the branch prepareWorkspace actually chose (e.g. `pr-<n>`); nil without a worktree.
        let skipped = fork && m.claimWithheldWorktree(ws.freshWorktree, at: ws.cwd, in: p)
        let thread = m.startThread(
          in: p, agent: ag, cwd: ws.cwd, branch: wt ? ws.branch : nil, isWorktree: wt,
          firstMessage: msg,
          title: "#\(it.number) \(it.title)", linkedItem: it.ref, freshWorktree: ws.freshWorktree)
        // Recorded on the thread, so worktrees cut from it later get no setup either.
        if fork { m.withholdWorktreeSetup(from: thread, skipped: skipped, why: it.isCrossRepository ? .fork : .unknownOrigin) }
        dismiss()
      case .failure(let e):
        error = e.message
      }
    }
  }
}
