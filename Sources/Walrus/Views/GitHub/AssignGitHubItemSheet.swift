import SwiftUI
import WalrusCore

/// Assign an issue/PR to an agent: pick the agent, (optionally) a fresh worktree, and edit the
/// prefilled first message. Sibling of NewThreadSheet.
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
    Form {
      Section {
        HStack(alignment: .top, spacing: 8) {
          GitHubKindIcon(item: item).padding(.top, 2)
          VStack(alignment: .leading, spacing: 2) {
            Text(item.title).font(.headline).lineLimit(2)
            Text("\(project.name) #\(item.number)\(item.author.isEmpty ? "" : " · \(item.author)")")
              .font(.caption).foregroundStyle(Theme.textDim)
          }
        }
      }
      Section {
        Picker("Agent", selection: Binding(get: { agent }, set: { selectedAgent = $0 })) {
          ForEach(model.availableAgents) { Text($0.name).tag($0.id) }
        }
        .pickerStyle(.segmented)
        Toggle("Work in a new worktree", isOn: $newWorktree)
        TextField("Branch", text: $branch, prompt: Text("issue-12-fix-thing"))
          .font(Theme.mono(12))
          .disabled(!newWorktree)
          .foregroundStyle(newWorktree ? Theme.text : Theme.textMuted)
        if item.kind == .pullRequest {
          Text(
            newWorktree
              ? (item.isCrossRepository
                ? "Fetches the fork's head\(item.headBranch.map { " (\($0))" } ?? "") into the local branch above, in a new worktree."
                : "Checks out the PR's head branch\(item.headBranch.map { " (\($0))" } ?? "") in a new worktree.")
              : "Works in the project checkout as-is."
          )
          .font(.caption).foregroundStyle(Theme.textDim)
        } else if !newWorktree {
          Text("Works in the project checkout as-is.").font(.caption).foregroundStyle(Theme.textDim)
        }
      }
      Section("First message") {
        TextEditor(text: $message)
          .font(.system(size: 12.5))
          .frame(minHeight: 140, maxHeight: 260)
          .scrollContentBackground(.hidden)
      }
      if let error {
        Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
      }
    }
    .formStyle(.grouped)
    .disabled(working)
    .interactiveDismissDisabled(working)
    .frame(width: 540)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { dismiss() }.disabled(working)
      }
      ToolbarItem(placement: .confirmationAction) {
        HStack(spacing: 6) {
          if working { ProgressView().controlSize(.small) }
          Button("Create") { create() }
            .keyboardShortcut(.defaultAction)
            .disabled(!canCreate)
        }
      }
    }
    .onAppear {
      branch = GitHubAssign.branchName(for: item)
      if branch.isEmpty, item.kind == .pullRequest { branch = item.headBranch ?? "" }
      message = GitHubAssign.prompt(for: item)
    }
  }

  private func create() {
    // Capture everything at submit time.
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
    // A fork's code must not be set up (local files copied in, a command run) unasked.
    // One whose origin isn't known (an old cached item) is treated the same.
    let fork = wt && it.mayBeFromFork
    Task {
      defer { m.preparingThreadWorkspaces -= 1 }
      var result = await Task.detached {
        GitHubAssign.prepareWorkspace(repo: p.path, item: it, branch: b, worktree: wt, root: root, deferUpdate: fork)
      }.value
      if case .success(let ws) = result, fork {
        // An existing checkout of this pull request may already be another thread's. Every
        // thread working there gets the fork mark before the fork's commits arrive, so none
        // of them can cut a subagent worktree that is then set up on that code.
        let here = URL(fileURLWithPath: ws.cwd).resolvingSymlinksInPath().path
        for owner in m.threads
        where owner.isWorktree
          && URL(fileURLWithPath: owner.effectiveWorktreePath).resolvingSymlinksInPath().path == here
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
