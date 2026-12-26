import AppKit
import SwiftUI
import WalrusCore

struct SourceControlPanel: View {
  let cwd: String
  let threadID: UUID?
  @Environment(AppModel.self) private var appModel

  var body: some View {
    // Reset popover/sheet state when switching checkouts.
    SourceControlContent(model: appModel.changes(in: cwd), threadID: threadID).id(cwd)
  }
}

private struct SourceControlContent: View {
  /// Shared with the Changes tab, so both write the same commit message.
  let model: DiffModel
  let threadID: UUID?
  @Environment(AppModel.self) private var appModel
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  @State private var switching = false
  @State private var checksShown = false
  @State private var pullRequestSheet: CreatePullRequestRequest?
  @State private var stagedShown = true
  @State private var changesShown = true

  private var cwd: String { model.cwd }

  @MainActor private struct Standing {
    var summary: GitSyncSummary
    /// Non-nil when the window's git monitor targets this checkout.
    var monitor: ChromeGitMonitor?
    var actions: [GitBranchAction]
    var main: String?
    var pr: PullRequest?
    /// True when the active chat runs on a remote machine.
    var elsewhere: Bool
    var locked: Bool
    var project: Project?

    var syncOff: Bool { locked || monitor == nil || monitor?.busy != nil }
    var reviewOff: Bool { locked || elsewhere || project == nil }
  }

  private var standing: Standing {
    let monitor = git?.summary(in: cwd) != nil ? git : nil
    return Standing(
      summary: GitSyncSummary(model.status), monitor: monitor,
      actions: monitor?.branchActions(in: cwd) ?? [], main: git?.cwd == cwd ? git?.mainBranch : nil,
      pr: monitor?.pr,
      elsewhere: appModel.chromeThread.map(appModel.isRemote) ?? false,
      locked: appModel.checkoutLocked(cwd, thread: threadID),
      project: appModel.newThreadTarget)
  }

  var body: some View {
    let s = standing
    VStack(spacing: 0) {
      header(s)
      Hairline()
      if model.notRepo {
        // The graph offers `git init` for this folder.
        placeholder(
          "Not a git repository", systemImage: "questionmark.folder", detail: cwd,
          openGraph: s.project.flatMap { $0.isRemote ? nil : { openGraph(s) } })
      } else if !model.loaded {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        commitArea(s)
        Hairline()
        changes
        CommitGraphSection(cwd: cwd)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.sidebar)
    .diffModelHost(model, threadID: threadID)
    // Refresh after push/fetch since ahead/behind counts change without file edits.
    .onChange(of: git?.busy) { _, busy in
      if busy == nil, !model.isStaticPreview { Task { await model.refresh(force: true) } }
    }
    .sheet(item: $pullRequestSheet) { request in
      if let git { CreatePullRequestSheet(git: git, request: request) }
    }
  }

  // MARK: Header

  private func header(_ s: Standing) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 8) {
        SectionLabel("Source Control")
        Spacer(minLength: 4)
        Button(action: refresh) {
          Image(systemName: "arrow.clockwise").font(.system(size: 11.5)).foregroundStyle(Theme.textMuted)
            .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Refresh git status")
        .accessibilityLabel("Refresh git status")
        .disabled(model.refreshing)
        moreMenu(s)
      }
      if model.loaded && !model.notRepo {
        Button { switching = true } label: {
          HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.status.displayBranch)
              .font(Theme.mono(11.5, .medium)).foregroundStyle(Theme.text)
              .lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9)).foregroundStyle(Theme.textMuted)
          }
          .padding(.horizontal, 8).padding(.vertical, 4)
          .outlined(Theme.raised, radius: Theme.radius)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Switch checkout or branch")
        .popover(isPresented: $switching) { CheckoutSwitcher(cwd: cwd) }
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 7)
  }

  private func moreMenu(_ s: Standing) -> some View {
    let repo = model.loaded && !model.notRepo
    return Menu {
      Button("Fetch") { s.monitor?.fetch() }.disabled(s.syncOff || s.elsewhere)
      Button("Pull") { pull(s) }.disabled(s.syncOff || s.elsewhere || !s.summary.canPull)
      Button(s.summary.hasUpstream ? "Push" : "Publish Branch") { s.monitor?.push() }
        .disabled(s.syncOff || s.elsewhere || !s.summary.canPush)
      Divider()
      if s.actions.isEmpty {
        // Keep disabled placeholders visible for discoverability.
        Button("Merge into \(s.main ?? "main")…") {}.disabled(true)
        Button("Update from \(s.main ?? "main")…") {}.disabled(true)
        Button("Rebase onto \(s.main ?? "main")…") {}.disabled(true)
      } else {
        ForEach(s.actions) { action in
          Button(action.shortTitle) { review(action.operation, s) }.disabled(s.reviewOff)
        }
      }
      Divider()
      Button("Switch Branch or Checkout…") { switching = true }
      Button("New Branch…") { appModel.reviewNewBranch(worktree: false) }.disabled(s.reviewOff)
      Button("New Worktree…") { appModel.reviewNewBranch(worktree: true) }.disabled(s.reviewOff)
      Divider()
      Button("Stage All Changes") { model.stageAll() }.disabled(model.locked || unstaged.isEmpty)
      Button("Unstage All Changes") { model.unstageAll() }.disabled(model.locked || staged.isEmpty)
      Divider()
      Button("Create Pull Request…") { createPullRequest() }
        .disabled(s.locked || s.elsewhere || s.monitor == nil || s.summary.detached)
      Button("Open Branch Graph") { openGraph(s) }.disabled(s.project == nil)
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textMuted)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .frame(minWidth: 20, minHeight: 20)
    .help("More Git actions")
    .accessibilityLabel("More Git actions")
    .disabled(!repo)
  }

  // MARK: Commit, sync and merge

  private func commitArea(_ s: Standing) -> some View {
    VStack(spacing: 6) {
      CommitMessageField(model: model, threadID: threadID, appModel: appModel, lines: 1...6)
        .disabled(model.locked)
      commitButton
      if s.elsewhere {
        note(appModel.filesElsewhere ?? "This chat works on another machine.", color: Theme.amber)
      } else {
        syncButtons(s)
        branchButtons(s)
        if let git, git.cwd == cwd, let message = git.message {
          note(message.text, color: message.isError ? Theme.red : Theme.green, detail: message.detail)
        }
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
  }

  private var commitButton: some View {
    let ready = model.canCommit
    let title =
      model.committing ? "Committing…"
      : model.commitSuccess != nil ? "Committed"
      : model.stagedCount > 0 ? "Commit \(model.stagedCount) Staged"
      : model.dirtyCount > 0 ? "Stage All & Commit" : "Commit"
    return PanelButton(
      title: title, symbol: "checkmark", prominent: true, busy: model.committing,
      help: model.dirtyCount == 0
        ? "Nothing to commit"
        : model.commitMessage.isEmpty ? "Write a commit message first" : "Commit (⌘⏎)"
    ) { model.commit() }
    .disabled(!ready)
  }

  private func syncButtons(_ s: Standing) -> some View {
    // Drop icons at narrow widths so labels don't truncate.
    ViewThatFits(in: .horizontal) {
      syncRow(s, icons: true)
      syncRow(s, icons: false)
    }
  }

  private func syncRow(_ s: Standing, icons: Bool) -> some View {
    let b = s.summary
    let publishes = !b.hasUpstream && !b.detached
    return HStack(spacing: 6) {
      PanelButton(
        title: b.behind > 0 ? "Pull ↓\(b.behind)" : "Pull", symbol: icons ? "arrow.down" : nil, busy: s.monitor?.busy == "pull", whole: true,
        help: b.hasUpstream ? "Pull (fast-forward only)" : "Pull · no upstream"
      ) { pull(s) }
      .disabled(s.syncOff || !b.canPull)
      PanelButton(
        title: publishes ? "Publish" : b.ahead > 0 ? "Push ↑\(b.ahead)" : "Push", symbol: icons ? "arrow.up" : nil,
        busy: s.monitor?.busy == "push", whole: true, help: publishes ? "Publish \(b.branch)" : "Push commits"
      ) { s.monitor?.push() }
      .disabled(s.syncOff || !b.canPush)
      PanelButton(
        title: "Fetch", symbol: icons ? "arrow.triangle.2.circlepath" : nil, busy: s.monitor?.busy == "fetch", whole: true,
        help: "Fetch from the remote"
      ) { s.monitor?.fetch() }
      .disabled(s.syncOff)
    }
  }

  @ViewBuilder
  private func branchButtons(_ s: Standing) -> some View {
    if s.summary.detached {
      note("Detached HEAD. Make a branch to keep new commits.", color: Theme.textMuted)
      PanelButton(title: "New Branch…", symbol: "plus", help: "Start a branch at this commit") {
        appModel.reviewNewBranch(worktree: false)
      }
      .disabled(s.reviewOff)
    } else if !s.actions.isEmpty {
      // Stacked so longer titles like "Rebase onto main…" aren't truncated.
      ForEach(s.actions) { a in
        PanelButton(
          title: a.shortTitle,
          symbol: a.id == "git-rebase"
            ? "arrow.triangle.swap" : a.id == "git-update" ? "arrow.down.to.line" : "arrow.triangle.merge",
          help: a.title
        ) { review(a.operation, s) }
        .disabled(s.reviewOff)
      }
      pullRequestButton(s)
    } else if s.main == s.summary.branch {
      note("On \(s.summary.branch). Switch to another branch to merge it from here.", color: Theme.textMuted)
      HStack(spacing: 6) {
        PanelButton(title: "New Branch…", symbol: "plus", help: "Start a branch at this commit") {
          appModel.reviewNewBranch(worktree: false)
        }
        .disabled(s.reviewOff)
        PanelButton(
          title: "Branch Graph", symbol: "point.topleft.down.to.point.bottomright.curvepath",
          help: "Merge any branch from the graph"
        ) { openGraph(s) }
        .disabled(s.project == nil)
      }
      if s.pr != nil { pullRequestButton(s) }
    }
  }

  @ViewBuilder
  private func pullRequestButton(_ s: Standing) -> some View {
    if let pr = s.pr {
      HStack(spacing: 6) {
        Button {
          if let url = URL(string: pr.url) { NSWorkspace.shared.open(url) }
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.pull").font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(pr.state == "MERGED" ? Theme.purple : Theme.text)
            Text("PR #\(pr.number)").font(Theme.ui(11, .semibold)).lineLimit(1)
            if pr.state != "OPEN" {
              Text(pr.state.lowercased())
                .font(Theme.mono(9.5))
                .foregroundStyle(pr.state == "MERGED" ? Theme.purple : Theme.textMuted)
            }
          }
          .foregroundStyle(Theme.text)
          .padding(.horizontal, 6)
          .frame(maxWidth: .infinity)
          .frame(height: 26)
          .outlined(Theme.raised, stroke: Theme.border, radius: Theme.radius)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(pr.title) (\(pr.state.lowercased()), CI \(pr.ci.rawValue))")
        if pr.ci != .none {
          Button { checksShown.toggle() } label: {
            HStack(spacing: 4) {
              GitHubCIDot(ci: pr.ci)
              Text("Checks").font(Theme.ui(11, .medium))
            }
            .foregroundStyle(pr.ci == .failing ? Theme.red : Theme.textDim)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .outlined(checksShown ? Theme.selected : Theme.raised, stroke: Theme.border, radius: Theme.radius)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("\(GitHubCIDot.label(pr.ci)) · show checks")
          .accessibilityLabel("\(GitHubCIDot.label(pr.ci)), show checks")
          .popover(isPresented: $checksShown, arrowEdge: .trailing) {
            PRChecksPopover(repo: cwd, number: pr.number, title: pr.title, thread: threadID)
          }
        }
      }
    } else {
      PanelButton(
        title: "Create Pull Request…", symbol: "arrow.triangle.pull", help: "Open a pull request for this branch"
      ) { createPullRequest() }
      .disabled(s.locked || s.monitor == nil)
    }
  }

  // MARK: Changed files

  private var staged: [GitFileChange] { model.sections[.staged] ?? [] }
  private var unstaged: [GitFileChange] { (model.sections[.unstaged] ?? []) + (model.sections[.untracked] ?? []) }

  private var changes: some View {
    ScrollView {
      // Every row has a fixed height, so lazy is safe here.
      LazyVStack(alignment: .leading, spacing: 1) {
        if !staged.isEmpty {
          section("Staged Changes", staged, shown: $stagedShown, symbol: "minus", help: "Unstage All") {
            model.unstageAll()
          }
        }
        if !unstaged.isEmpty {
          section("Changes", unstaged, shown: $changesShown, symbol: "plus", help: "Stage All") {
            model.stageAll()
          }
        }
        if model.status.files.isEmpty {
          note("No changes. The working tree is clean.", color: Theme.textMuted).padding(10)
        }
      }
      .padding(.vertical, 4)
    }
    .frame(maxHeight: .infinity)
  }

  @ViewBuilder
  private func section(
    _ title: String, _ files: [GitFileChange], shown: Binding<Bool>, symbol: String, help: String,
    bulk: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 6) {
      Button { shown.wrappedValue.toggle() } label: {
        HStack(spacing: 5) {
          Image(systemName: shown.wrappedValue ? "chevron.down" : "chevron.right")
            .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.textMuted).frame(width: 10)
          SectionLabel(title)
          Text("\(files.count)").font(Theme.mono(10)).foregroundStyle(Theme.textFaint)
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      Button(action: bulk) {
        Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textDim)
          .frame(width: 20, height: 18).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(help)
      .accessibilityLabel(help)
      .disabled(model.locked)
    }
    .padding(.horizontal, 10)
    .frame(height: 24)
    if shown.wrappedValue {
      ForEach(files) { change in
        ChangeRow(
          model: model, change: change, threadID: threadID, appModel: appModel, pinned: true,
          onSelect: { showDiff(change) },
          highlighted: appModel.changesShown && model.mode == .workingTree && model.selection == change.id)
      }
    }
  }

  // MARK: Actions

  private func showDiff(_ change: GitFileChange) {
    model.setMode(.workingTree)
    model.select(change)
    appModel.openChanges()
  }

  private func refresh() {
    Task {
      await model.refresh(force: true)
      await git?.refresh(cwd, force: true)
    }
  }

  private func pull(_ s: Standing) {
    if let monitor = s.monitor { appModel.pull(monitor) }
  }

  private func review(_ operation: GitOperation, _ s: Standing) {
    if let project = s.project { appModel.reviewGitOperation(operation, project: project.id, cwd: cwd) }
  }

  private func openGraph(_ s: Standing) {
    if let project = s.project { appModel.openGitGraph(project, cwd: cwd) }
  }

  private func createPullRequest() {
    let title = threadID.flatMap(appModel.threadInfo(for:))?.title ?? model.status.displayBranch
    pullRequestSheet = CreatePullRequestRequest(cwd: cwd, threadTitle: title, threadID: threadID)
  }

  // MARK: Pieces

  private func note(_ text: String, color: Color, detail: String? = nil) -> some View {
    Text(text)
      .font(Theme.ui(11))
      .foregroundStyle(color)
      .lineLimit(3)
      .frame(maxWidth: .infinity, alignment: .leading)
      .help(detail ?? text)
  }

  private func placeholder(
    _ title: String, systemImage: String, detail: String, openGraph: (() -> Void)? = nil
  ) -> some View {
    VStack(spacing: 8) {
      Image(systemName: systemImage).font(.system(size: 24, weight: .light)).foregroundStyle(Theme.textFaint)
      Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.textMuted)
      Text(detail).font(Theme.mono(10.5)).foregroundStyle(Theme.textFaint).lineLimit(2).truncationMode(.middle)
      if let openGraph { Button("Open Branch Graph", action: openGraph).controlSize(.small) }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct PanelButton: View {
  let title: String
  let symbol: String?
  var prominent = false
  var busy = false
  /// Prevents label truncation so `ViewThatFits` can detect overflow.
  var whole = false
  let help: String
  let action: () -> Void
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    let filled = prominent && enabled
    Button(action: action) {
      HStack(spacing: 5) {
        if busy {
          ProgressView().controlSize(.mini)
        } else if let symbol {
          Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
        }
        Text(title).font(Theme.ui(11, .semibold)).lineLimit(1).truncationMode(.middle)
      }
      .foregroundStyle(filled ? Theme.onAccent : enabled ? Theme.text : Theme.textFaint)
      .fixedSize(horizontal: whole, vertical: false)
      .padding(.horizontal, 6)
      .frame(maxWidth: .infinity)
      .frame(height: 26)
      .outlined(
        filled ? Theme.accent : hover && enabled ? Theme.selected : Theme.raised,
        stroke: filled ? .clear : Theme.border, radius: Theme.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(help)
  }
}
