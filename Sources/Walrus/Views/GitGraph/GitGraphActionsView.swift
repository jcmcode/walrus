import SwiftUI
import WalrusCore

extension AppModel {
  /// Runs a branch/commit menu action from the full graph or Source Control's compact graph.
  func performGitGraphAction(_ action: GitGraphAction, project: Project, cwd: String) {
    switch action.kind {
    case .review(let operation):
      reviewGitOperation(operation, project: project.id, cwd: cwd)
    case .goTo(let path):
      // Keep the project's spelling of its folder (/tmp and /private/tmp are the same one).
      let isProject = Git.canonicalPath(project.path) == Git.canonicalPath(path)
      openGitGraph(project, cwd: isProject ? project.path : path)
    case .removeWorktree(let path):
      // A chat's own worktree is taken down by the same dialog the sidebar uses.
      let owner = threads.first {
        $0.isWorktree && Git.canonicalPath($0.effectiveWorktreePath) == Git.canonicalPath(path)
          && worktreeRelease(for: $0) != nil
      }
      if let owner {
        worktreeRemovalRequest = owner.id
      } else {
        reviewGitOperation(.removeWorktree(path: path), project: project.id, cwd: cwd)
      }
    }
  }
}

/// A branch in the inspector: where it stands, where it is open and what can be done with it.
struct GitBranchSection: View {
  let branch: GitBranchSummary
  /// Other branches whose latest commit is this one too.
  let others: [GitBranchSummary]
  let graph: GitGraphData
  let worktrees: [GitWorktree]
  let choose: (GitBranchSummary) -> Void
  let perform: (GitGraphAction) -> Void

  var body: some View {
    let actions = GitGraphActions.branch(branch, in: graph, worktrees: worktrees)
    VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 7) {
          Circle().fill(GitGraphStyle.laneColor(branch.colorIndex)).frame(width: 7, height: 7)
          Text(branch.name)
            .font(Theme.mono(12.5, .semibold)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle)
            .textSelection(.enabled)
            .help(branch.name)
          Spacer(minLength: 0)
          if !others.isEmpty {
            Menu {
              ForEach(others) { other in Button(other.name) { choose(other) } }
            } label: {
              HStack(spacing: 4) {
                Text("+\(others.count)").font(Theme.ui(11, .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
              }
              .foregroundStyle(Theme.textDim)
              .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .help("Other branches at this commit")
            .accessibilityLabel("\(others.count) other branches at this commit")
          }
        }
        if let distance = GitGraphWording.distance(branch, main: graph.mainBranch) { line(distance) }
        place
      }
      if let primary = actions.first(where: \.primary) {
        GitScreenButton(title: primary.title, symbol: primary.symbol, prominent: true, truncates: true) { perform(primary) }
          .help(primary.title)
      }
      VStack(spacing: 0) {
        ForEach(actions.filter { !$0.primary }) { action in GitActionRow(action: action) { perform(action) } }
      }
      .padding(.horizontal, -8)  // the icons line up with the text above
    }
    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var place: some View {
    if branch.isRemote {
      line("On the remote, as of the last fetch")
    } else if branch.isCurrent {
      line(graph.keepsBranch ? "Checked out in this folder (kept on this branch for its chat)" : "Checked out in this folder")
    } else if let tree = worktrees.first(where: { $0.branch == branch.name }) {
      line("Open in the folder `\((tree.path as NSString).lastPathComponent)`").help(tree.path)
    } else {
      line("Not open in any folder")
    }
  }

  private func line(_ text: String) -> some View {
    InlineCodeText(
      text, baseFont: Theme.ui(12), monoFont: Theme.mono(11.5), baseColor: Theme.textMuted, codeColor: Theme.textDim)
      .fixedSize(horizontal: false, vertical: true)
  }
}

private struct GitActionRow: View {
  let action: GitGraphAction
  let perform: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: perform) {
      HStack(spacing: 8) {
        Image(systemName: action.symbol).font(.system(size: 11)).foregroundStyle(Theme.textDim).frame(width: 14)
        Text(action.title).font(Theme.ui(12)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 8).frame(height: 26)
      .background(hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

// MARK: - Menus

/// Its own view, so it is worked out when it opens and not for every row (agent-docs/ui.md).
struct GitBranchMenu: View {
  let branch: GitBranchSummary
  let graph: GitGraphData
  let worktrees: [GitWorktree]
  let perform: (GitGraphAction) -> Void

  var body: some View {
    let actions = GitGraphActions.branch(branch, in: graph, worktrees: worktrees)
    let firstNew = actions.firstIndex { $0.title == "New Branch…" || $0.title == "New Worktree…" } ?? actions.count
    items(actions[..<firstNew])
    if firstNew > 0 { Divider() }
    items(actions[firstNew...])
    Divider()
    Button("Copy Branch Name") { NSPasteboard.copyText(branch.name) }
  }

  private func items(_ actions: ArraySlice<GitGraphAction>) -> some View {
    ForEach(actions) { action in
      Button(action.title, systemImage: action.symbol) { perform(action) }
    }
  }
}

struct GitRefMenu: View {
  let ref: GitRef
  let commit: GitGraphCommit
  let graph: GitGraphData
  let worktrees: [GitWorktree]
  let showRemotes: Bool
  let perform: (GitGraphAction) -> Void

  var body: some View {
    // Tags and a detached HEAD have nothing of their own: their menu is the commit's.
    if ref.kind == .local || ref.kind == .remote,
      let branch = graph.branches.first(where: { $0.name == ref.name && $0.isRemote == (ref.kind == .remote) })
    {
      GitBranchMenu(branch: branch, graph: graph, worktrees: worktrees, perform: perform)
    } else {
      GitCommitMenu(commit: commit, graph: graph, worktrees: worktrees, showRemotes: showRemotes, perform: perform)
    }
  }
}

struct GitCommitMenu: View {
  let commit: GitGraphCommit
  let graph: GitGraphData
  let worktrees: [GitWorktree]
  let showRemotes: Bool
  let perform: (GitGraphAction) -> Void

  var body: some View {
    let tips = graph.branches.filter { $0.tipHash == commit.hash && (showRemotes || !$0.isRemote) }
    ForEach(tips) { branch in
      Menu(branch.name.middleTruncated(to: 40)) {
        GitBranchMenu(branch: branch, graph: graph, worktrees: worktrees, perform: perform)
      }
    }
    if !tips.isEmpty { Divider() }
    ForEach(GitGraphActions.commit(commit, in: graph)) { action in
      Button(action.title, systemImage: action.symbol) { perform(action) }
    }
    Divider()
    Button("Copy Commit Hash") { NSPasteboard.copyText(commit.hash) }
  }
}

// MARK: - Bars

/// A line over the graph about the repository's state, with what to do about it.
private struct GitScreenBar<Actions: View>: View {
  let symbol: String
  let tint: Color
  let text: String
  var detail: String?
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    HStack(spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(text).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
          if let detail { Text(detail).font(Theme.ui(11)).foregroundStyle(Theme.textDim) }
        }
        .lineLimit(2).help([text, detail].compactMap { $0 }.joined(separator: "\n"))
        .textSelection(.enabled)
      }
      Spacer(minLength: 6)
      HStack(spacing: 6, content: actions)
    }
    .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 6)
    .frame(minHeight: 40)
    .background(tint.opacity(0.09))
  }
}

/// A merge or rebase left half done, by an agent or in a terminal.
struct GitUnfinishedBar: View {
  let operation: GitUnfinishedOperation
  let chats: [ThreadInfo]
  let ask: (ThreadInfo) -> Void
  let openTerminal: () -> Void

  var body: some View {
    let count = operation.conflicts.count
    let state = count == 0 ? "no conflicts left" : count == 1 ? "1 file conflicts" : "\(count) files conflict"
    GitScreenBar(
      symbol: "exclamationmark.triangle.fill", tint: Theme.amber,
      text: operation.name.prefix(1).uppercased() + operation.name.dropFirst() + " in progress · " + state,
      detail: count == 0 ? nil : operation.conflicts.formatted(.list(type: .and))
    ) {
      GitAskAgentButton(title: "Ask Agent", request: "Puts a request to finish it", chats: chats, ask: ask)
      GitScreenButton(title: "Open in Terminal", symbol: "terminal", action: openTerminal)
    }
  }
}

/// What the last operation did, with the one way back.
struct GitOutcomeBar: View {
  @Environment(AppModel.self) private var model
  let outcome: GitOperationOutcome
  let go: (String) -> Void
  @State private var undoing = false
  /// Why undo wouldn't, once it has been tried.
  @State private var refusal: String?

  var body: some View {
    let trouble = refusal ?? outcome.result.warning
    GitScreenBar(
      symbol: trouble == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
      tint: trouble == nil ? Theme.green : Theme.amber, text: outcome.result.message, detail: trouble
    ) {
      if let path = outcome.result.worktree?.path {
        GitScreenButton(title: "Go to Folder", symbol: "folder") { go(path) }
      }
      if undoing { ProgressView().controlSize(.small) }
      if let undo = outcome.result.undo {
        GitScreenButton(title: undo.title, symbol: "arrow.uturn.backward", action: runUndo).disabled(undoing)
      }
      ChromeIconButton(symbol: "xmark", help: "Dismiss", iconSize: 10.5) { model.gitOperationOutcome = nil }
        .accessibilityLabel("Dismiss")
    }
  }

  private func runUndo() {
    undoing = true
    refusal = nil
    Task {
      refusal = await model.undoGitOperation()
      undoing = false
      // Undone, so what this bar says is no longer so.
      if refusal == nil, model.gitOperationOutcome?.id == outcome.id { model.gitOperationOutcome = nil }
    }
  }
}
