import AppKit
import SwiftUI
import WalrusCore

struct CreatePullRequestRequest: Identifiable {
  let id = UUID()
  var cwd: String
  var threadTitle: String
  /// Thread whose agent may draft the title and description; nil uses the default agent.
  var threadID: UUID? = nil
  /// Set by design snapshots to show the created page without calling `gh`.
  var previewCreatedURL: String? = nil
  /// Sample prefills for design snapshots, which must not run git.
  var preview: PullRequestDefaults?
}

extension ChromeGitMonitor {
  /// Runs `GitHub.createPullRequest` under the rail's busy flag (so it can't overlap the push
  /// button), then refreshes status and the PR badge. `confirmed` is what the sheet showed: nothing
  /// is pushed unless the checkout still matches it and every check that can be made without
  /// writing has passed. Only called from the sheet's Create button.
  func createPullRequest(
    cwd: String, confirmed: PullRequestDefaults, title: String, body: String, base: String, draft: Bool
  ) async -> PullRequestOutcome {
    guard busy == nil else { return .failed(GitHubError("Another git action is still running.")) }
    busy = "push"
    let result = await Task.detached(priority: .userInitiated) {
      GitHub.createPullRequest(cwd: cwd, confirmed: confirmed, title: title, body: body, base: base, draft: draft)
    }.value
    busy = nil
    guard self.cwd == cwd else { return result }
    if case .created(let url) = result {
      let label = draft ? "Draft pull request" : "Pull request"
      let text = PullRequestDefaults.number(from: url).map { "\(label) #\($0) created" } ?? "\(label) created"
      show(text, isError: false, detail: url.isEmpty ? nil : url)
    }
    // Nothing ran. Otherwise even a failed create may have pushed: refresh.
    if case .changed = result { return result }
    await refresh(cwd, force: true)
    return result
  }
}

struct BranchLandingMenu: View {
  let branch: String
  var actions: [GitBranchAction] = []
  var review: (GitOperation) -> Void = { _ in }
  let createPullRequest: () -> Void
  let showChanges: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 5) {
        Image(systemName: "arrow.triangle.branch").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
        Text(branch).font(Theme.mono(11)).foregroundStyle(Theme.textDim).lineLimit(1).truncationMode(.middle)
        Text("· no pull request").font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize()
      }
      .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 5)
      Divider().padding(.bottom, 2)
      BranchLandingMenuItem(title: "Create Pull Request…", symbol: "arrow.triangle.pull", action: createPullRequest)
      ForEach(actions) { action in
        BranchLandingMenuItem(title: action.shortTitle, symbol: "arrow.triangle.merge") { review(action.operation) }
      }
      BranchLandingMenuItem(title: "Show Changes", symbol: "plusminus", action: showChanges)
    }
    .padding(6)
    .frame(width: 250)
  }
}

private struct BranchLandingMenuItem: View {
  let title: String
  let symbol: String
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.textDim).frame(width: 14)
        Text(title).font(Theme.ui(12.5))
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

/// The footer names where Create will push and what the pull request joins, or why it can't. Create
/// validates, pushes the branch if the remote lacks its latest commits, then runs `gh pr create`.
struct CreatePullRequestSheet: View {
  private static let draftStore = PullRequestDraftStore(
    url: Snapshots.isIsolatedRun ? nil : Paths.supportDir.appendingPathComponent("pr-drafts.json"))

  @Environment(AppModel.self) private var appModel
  @Environment(\.dismiss) private var dismiss
  let git: ChromeGitMonitor
  let request: CreatePullRequestRequest
  @State private var defaults: PullRequestDefaults?
  @State private var title = ""
  @State private var prBody = ""
  @State private var base = ""
  @State private var draft = false
  @State private var error: String?
  @State private var working = false
  /// `gh` is asked where the pull request goes. Create waits, so that shows before the press.
  @State private var resolving = false
  @State private var loadedDraft = false
  /// The branch the sheet loaded defaults for; drafts stay pinned to it even if `.changed` swaps branch.
  @State private var loadedBranch: String?
  @State private var initialDraft = PullRequestDraft()
  /// Set after successful creation when GitHub returned a URL, so the user can open or copy it.
  @State private var createdURL: String?
  @State private var copiedURL = false

  /// AI drafting (reuses `CommitMessageAI` and the same thread's agent).
  @State private var generator: AgentSpec?
  @State private var drafting = false
  @State private var draftError: String?
  /// Arrived after the user edited title or description: offered inline, never overwriting.
  @State private var arrivedTitle: String?
  @State private var arrivedBody: String?

  private var canCreate: Bool {
    !working && !resolving && defaults?.refusal(base: base) == nil && defaults != nil
      && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var currentDraft: PullRequestDraft {
    PullRequestDraft(title: title, body: prBody, base: base, draft: draft)
  }

  private func resolveGenerator() -> AgentSpec? {
    let agent = request.threadID.flatMap { appModel.threadInfo(for: $0)?.agent } ?? appModel.config.defaultAgent
    return CommitMessageAI.generator(for: agent, available: appModel.availableAgents)
  }

  var body: some View {
    if let url = createdURL ?? request.previewCreatedURL {
      createdView(url)
    } else {
      formView
    }
  }

  private func createdView(_ url: String) -> some View {
    let number = PullRequestDefaults.number(from: url)
    let heading = draft
      ? (number.map { "Draft pull request #\($0) created" } ?? "Draft pull request created")
      : (number.map { "Pull request #\($0) created" } ?? "Pull request created")
    return VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 8) {
        Image(systemName: "checkmark.circle.fill")
          .font(.system(size: 16))
          .foregroundStyle(Theme.green)
        Text(heading).font(.headline)
      }
      Text(url)
        .font(Theme.mono(11.5))
        .foregroundStyle(Theme.textDim)
        .textSelection(.enabled)
        .lineLimit(2)
        .truncationMode(.middle)
      HStack(spacing: 8) {
        Button {
          if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        } label: {
          Label("Open in Browser", systemImage: "arrow.up.right.square")
        }
        Button {
          NSPasteboard.copyText(url)
          copiedURL = true
        } label: {
          Label(copiedURL ? "Copied" : "Copy Link", systemImage: copiedURL ? "checkmark" : "doc.on.doc")
        }
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 480)
  }

  private var formView: some View {
    Form {
      Section {
        HStack(spacing: 6) {
          Image(systemName: "arrow.triangle.pull").foregroundStyle(Theme.textDim)
          Text("New pull request").font(.headline)
          Spacer()
          if let branch = defaults?.branch {
            Text(branch).font(Theme.mono(11.5)).foregroundStyle(Theme.textDim).lineLimit(1)
              .truncationMode(.middle)
          } else if defaults == nil {
            ProgressView().controlSize(.small)
          }
        }
      }
      Section {
        TextField("Title", text: $title, prompt: Text("What this branch does"))
        // The font on the field alone, or the label takes it too.
        LabeledContent("Base") {
          TextField("Base", text: $base, prompt: Text(defaults?.repository?.defaultBranch ?? "main"))
            .labelsHidden()
            .font(Theme.mono(12))
        }
        Toggle("Create as draft", isOn: $draft)
      } footer: {
        // What Create will do beyond opening the PR, or why it can't.
        if let note = defaults?.note(base: base) {
          Text(note).font(.caption).foregroundStyle(Theme.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      Section {
        TextEditor(text: $prBody)
          .font(.system(size: 12.5))
          .frame(minHeight: 120, maxHeight: 240)
          .scrollContentBackground(.hidden)
        draftNote
      } header: {
        HStack {
          Text("Description")
          Spacer()
          if let generator { draftButton(generator) }
        }
      }
      if let error {
        Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
      }
    }
    .formStyle(.grouped)
    .disabled(working)
    .interactiveDismissDisabled(working)
    .frame(width: 520)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { dismiss() }.disabled(working)
      }
      ToolbarItem(placement: .confirmationAction) {
        HStack(spacing: 6) {
          if working { ProgressView().controlSize(.small) }
          Button(defaults?.needsPush == true && canCreate ? "Push & Create" : "Create") { create() }
            .keyboardShortcut(.defaultAction)
            .disabled(!canCreate)
        }
      }
    }
    .onAppear { generator = resolveGenerator() }
    .onChange(of: appModel.availableAgents.map(\.id)) { generator = resolveGenerator() }
    .onChange(of: appModel.config.defaultAgent) { generator = resolveGenerator() }
    .onChange(of: currentDraft) { _, now in
      guard loadedDraft, request.preview == nil, let branch = loadedBranch, !branch.isEmpty else { return }
      // Persist only fields changed from defaults, and leave `base` empty unless edited so `gh`'s
      // real default branch still wins on reopen.
      if now == initialDraft {
        Self.draftStore.set(nil, cwd: request.cwd, branch: branch)
      } else {
        var toSave = now
        if toSave.base == initialDraft.base { toSave.base = "" }
        Self.draftStore.set(toSave, cwd: request.cwd, branch: branch)
      }
    }
    .task { await load() }
  }

  private func draftButton(_ generator: AgentSpec) -> some View {
    let targetBase = base.trimmingCharacters(in: .whitespaces)
    let hasBase = !(targetBase.isEmpty ? (defaults?.repository?.defaultBranch ?? defaults?.base ?? "") : targetBase).isEmpty
    return Button {
      self.generator = resolveGenerator()
      if let now = self.generator, now.id == generator.id { generateDraft(agent: now.id) }
    } label: {
      HStack(spacing: 4) {
        if drafting {
          ProgressView().controlSize(.mini)
          Text("Drafting…")
        } else {
          Image(systemName: "sparkles").font(.system(size: 10.5))
          Text("Draft with \(generator.name)")
        }
      }
      .font(Theme.ui(11, .medium))
      .foregroundStyle(Theme.accent)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(drafting || working || defaults == nil || !hasBase || request.preview != nil || Snapshots.isIsolatedRun)
    .help(
      drafting
        ? "Drafting a title and description…"
        : "Draft title and description with \(generator.name) from this branch's commits and diff (runs its CLI once)")
  }

  @ViewBuilder private var draftNote: some View {
    if let draftError {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9.5))
        Text("Couldn't draft: \(draftError)")
          .font(Theme.ui(10.5))
          .lineLimit(2)
          .help(draftError)
        Spacer(minLength: 4)
        Button { self.draftError = nil } label: {
          Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold))
        }
        .buttonStyle(.plain)
        .help("Dismiss")
      }
      .foregroundStyle(Theme.amber)
    } else if arrivedTitle != nil || arrivedBody != nil {
      HStack(spacing: 5) {
        Image(systemName: "sparkles").font(.system(size: 9.5)).foregroundStyle(Theme.accent)
        Text("A draft is ready.")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
        Spacer(minLength: 4)
        Button("Use It") {
          if let t = arrivedTitle { title = t }
          if let b = arrivedBody { prBody = b }
          arrivedTitle = nil
          arrivedBody = nil
        }
        .font(Theme.ui(10.5, .medium))
        .foregroundStyle(Theme.accent)
        .buttonStyle(.plain)
        Button {
          arrivedTitle = nil
          arrivedBody = nil
        } label: {
          Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("Dismiss")
      }
    }
  }

  private func generateDraft(agent: String) {
    guard !drafting, !working, request.preview == nil, !Snapshots.isIsolatedRun,
      CommitMessageAI.supportedAgents.contains(agent)
    else { return }
    let cwd = request.cwd
    let typedBase = base.trimmingCharacters(in: .whitespaces)
    let targetBase = typedBase.isEmpty ? (defaults?.repository?.defaultBranch ?? defaults?.base ?? "") : typedBase
    guard !targetBase.isEmpty else { return }
    let beforeTitle = title
    let beforeBody = prBody
    let defaultTitle = initialDraft.title
    let defaultBody = initialDraft.body
    let isFork = defaults?.headNeedsAPI == true
    drafting = true
    draftError = nil
    arrivedTitle = nil
    arrivedBody = nil
    Task {
      let res = await Task.detached(priority: .userInitiated) { () -> Result<(title: String, body: String), GitError> in
        let diff = Git.diffForPullRequest(cwd, base: targetBase, preferLocalBase: isFork)
        guard !diff.isEmpty else { return .failure(GitError("No committed changes against '\(targetBase)' to describe.")) }
        return CommitMessageAI.generatePullRequestDraft(agent: agent, cwd: cwd, diff: diff)
      }.value
      drafting = false
      switch res {
      case .success(let drafted):
        // Never overwrite text the user already wrote or typed while drafting; offer it inline instead.
        let canReplaceTitle =
          title == beforeTitle
          && (beforeTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || beforeTitle == defaultTitle)
        let canReplaceBody =
          prBody == beforeBody
          && (beforeBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || beforeBody == defaultBody)
        if !drafted.title.isEmpty {
          if canReplaceTitle { title = drafted.title } else { arrivedTitle = drafted.title }
        }
        if !drafted.body.isEmpty {
          if canReplaceBody { prBody = drafted.body } else { arrivedBody = drafted.body }
        }
      case .failure(let e):
        draftError = e.message
      }
    }
  }

  private func load() async {
    guard defaults == nil else { return }
    let cwd = request.cwd
    let threadTitle = request.threadTitle
    let d: PullRequestDefaults
    if let preview = request.preview {
      d = preview
    } else {
      d = await Task.detached(priority: .userInitiated) {
        Git.pullRequestDefaults(cwd, threadTitle: threadTitle)
      }.value
    }
    let saved = request.preview == nil ? d.branch.flatMap { Self.draftStore.draft(cwd: cwd, branch: $0) } : nil
    loadedBranch = d.branch
    initialDraft = PullRequestDraft(title: d.title, body: d.body, base: d.base, draft: false)
    if let saved {
      if title.isEmpty { title = saved.title }
      if prBody.isEmpty { prBody = saved.body }
      if base.isEmpty { base = saved.base.isEmpty ? d.base : saved.base }
      draft = saved.draft
    } else {
      // Keep anything typed while git was running.
      if title.isEmpty { title = d.title }
      if prBody.isEmpty { prBody = d.body }
      if base.isEmpty { base = d.base }
    }
    defaults = d
    loadedDraft = true
    guard request.preview == nil, d.pushRefusal == nil else { return }
    resolving = true
    let resolved = await Task.detached(priority: .userInitiated) { GitHub.resolveRepository(d, cwd: cwd) }.value
    resolving = false
    // Create may have replaced what is shown while `gh` answered.
    guard defaults == d else { return }
    // The local guess can be wrong (a default branch named `trunk`): unedited, GitHub's wins.
    if let actual = resolved.repository?.defaultBranch, base == d.base, saved?.base.isEmpty != false {
      base = actual
      initialDraft.base = actual
    }
    defaults = resolved
  }

  private func create() {
    guard let confirmed = defaults else { return }
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = base.trimmingCharacters(in: .whitespaces)
    let (text, asDraft) = (prBody, draft)  // as shown when Create was pressed
    working = true
    error = nil
    Task {
      let result = await git.createPullRequest(
        cwd: request.cwd, confirmed: confirmed, title: t, body: text, base: b, draft: asDraft)
      working = false
      switch result {
      case .created(let url):
        if request.preview == nil, let branch = loadedBranch ?? confirmed.branch {
          Self.draftStore.set(nil, cwd: request.cwd, branch: branch)
        }
        if url.isEmpty {
          dismiss()
        } else {
          createdURL = url
        }
      case .changed(let now):
        // The footer and button describe the new state; Create has to be pressed again.
        defaults = now
        error = "The checkout, or where its pull request goes, is not what this sheet showed, so nothing was "
          + "pushed or created. Check the branch, where it will be pushed and the pull request below, then create again."
      case .failed(let e): error = e.message
      }
    }
  }
}
