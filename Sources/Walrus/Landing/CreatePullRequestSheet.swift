import SwiftUI
import WalrusCore

/// What the activity rail asked for: a pull request for the checkout the rail is watching.
struct CreatePullRequestRequest: Identifiable {
  let id = UUID()
  var cwd: String
  var threadTitle: String
  /// Sample prefills for design snapshots, which must not run git.
  var preview: PullRequestDefaults?
}

extension ChromeGitMonitor {
  /// Pushes the branch when it has to (the same `Git.push` as the rail's push button, and
  /// under the same busy flag so the two can't overlap), opens the pull request with `gh`,
  /// then refreshes status and the PR badge. Only ever called from the sheet's Create button.
  func createPullRequest(cwd: String, title: String, body: String, base: String, draft: Bool) async
    -> Result<String, GitHubError>
  {
    guard busy == nil else { return .failure(GitHubError("Another git action is still running.")) }
    busy = "push"
    let result = await Task.detached(priority: .userInitiated) { () -> Result<String, GitHubError> in
      if Git.needsPush(cwd), case .failure(let e) = Git.push(cwd) {
        return .failure(GitHubError(GitHub.pushErrorForPR(e.message)))
      }
      return GitHub.createPR(repo: cwd, title: title, body: body, base: base, draft: draft)
    }.value
    busy = nil
    guard self.cwd == cwd else { return result }
    if case .success = result {
      let shown = Message(text: draft ? "Draft pull request created" : "Pull request created", isError: false)
      message = shown
      Task {
        try? await Task.sleep(for: .seconds(6))
        if message == shown { message = nil }
      }
    }
    // Even a failed create may have pushed; the forced refresh also looks the PR up again.
    await refresh(cwd, force: true)
    return result
  }
}

/// What the rail's branch button offers while the branch has no pull request.
struct BranchLandingMenu: View {
  let branch: String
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

/// Create a pull request for the thread's branch: title, description, base and draft. Create
/// pushes the branch if GitHub doesn't have its latest commits, then runs `gh pr create`.
/// The description is sent exactly as typed. Sibling of AssignGitHubItemSheet.
struct CreatePullRequestSheet: View {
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

  private var canCreate: Bool {
    !working && defaults?.branch != nil
      && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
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
        TextField("Base", text: $base, prompt: Text("main"))
          .font(Theme.mono(12))
        Toggle("Create as draft", isOn: $draft)
      } footer: {
        if let note {
          Text(note).font(.caption).foregroundStyle(Theme.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      Section("Description") {
        TextEditor(text: $prBody)
          .font(.system(size: 12.5))
          .frame(minHeight: 120, maxHeight: 240)
          .scrollContentBackground(.hidden)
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
          Button(defaults?.needsPush == true ? "Push & Create" : "Create") { create() }
            .keyboardShortcut(.defaultAction)
            .disabled(!canCreate)
        }
      }
    }
    .task { await load() }
  }

  /// Says up front what Create will do beyond opening the PR, or why it can't.
  private var note: String? {
    guard let d = defaults else { return nil }
    guard let branch = d.branch else { return "This checkout is on a detached HEAD. Check out a branch first." }
    if !d.hasRemote { return "This repository has no remote yet. Add a GitHub remote before creating a pull request." }
    if d.needsPush { return "Create pushes '\(branch)' to the remote first. GitHub doesn't have its latest commits." }
    return "'\(branch)' is already pushed. Nothing else is pushed or merged."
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
    // Keep anything typed while git was running.
    if title.isEmpty { title = d.title }
    if base.isEmpty { base = d.base }
    defaults = d
  }

  private func create() {
    let cwd = request.cwd
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = base.trimmingCharacters(in: .whitespaces)
    let text = prBody
    let asDraft = draft
    working = true
    error = nil
    Task {
      let result = await git.createPullRequest(cwd: cwd, title: t, body: text, base: b, draft: asDraft)
      working = false
      switch result {
      case .success: dismiss()
      case .failure(let e): error = e.message
      }
    }
  }
}
