import SwiftUI
import WalrusCore

/// A project's new-worktree setup: files to copy from the main checkout and a command to run.
struct WorktreeSetupSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  @State private var files: String
  @State private var command: String

  init(project: Project) {
    self.project = project
    _files = State(initialValue: (project.worktreeSetup?.copy ?? []).joined(separator: "\n"))
    _command = State(initialValue: project.worktreeSetup?.command ?? "")
  }

  private var entries: [String] {
    files.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// Entries that can never be copied, named while the user can still fix them.
  private var refused: [String] { entries.filter { WorktreeSetup.refusal(for: $0) != nil } }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("New Worktree Setup").font(Theme.ui(15, .semibold))
        Spacer()
        Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
      Text("New worktrees start without untracked files such as .env and without installed dependencies. "
        + "Walrus can copy files from this project's folder and run a command in each worktree it creates.")
        .foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)

      Text("Files to copy").font(Theme.ui(12, .semibold))
      TextEditor(text: $files)
        .font(Theme.mono(11.5))
        .scrollContentBackground(.hidden)
        .padding(4)
        .frame(height: 92)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
      Text("One path or pattern per line, relative to the project folder, for example .env* or config/local.json. "
        + "Files the worktree already has are never replaced.")
        .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)
      if !refused.isEmpty {
        Text("Won't be saved: \(refused.joined(separator: ", ")). Only paths inside the project, without \"..\" or .git, are allowed.")
          .font(Theme.ui(11)).foregroundStyle(Theme.amber)
          .fixedSize(horizontal: false, vertical: true)
      }

      Text("Command").font(Theme.ui(12, .semibold))
      TextField("npm install", text: $command)
        .textFieldStyle(.plain)
        .font(Theme.mono(11.5))
        .padding(.horizontal, 8).frame(height: 26)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
      Text("Runs in your shell in the new thread's terminal drawer (⌘J) while the agent starts; the first prompt doesn't wait for it. "
        + "This setup is kept in Walrus on this Mac, never in the repository. It also applies to subagent worktrees, "
        + "except while an older session host is still running after an update. "
        + "It is skipped for a pull request from a fork and worktrees cut from it.")
        .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)

      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          // What the sheet has just said it won't copy isn't kept either.
          let allowed = entries.filter { WorktreeSetup.refusal(for: $0) == nil }
          model.setWorktreeSetup(WorktreeSetup(copy: allowed, command: command), for: project)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
    }
    .font(Theme.ui(12))
    .foregroundStyle(Theme.text)
    .padding(18)
    .frame(width: 440)
    .background(Theme.sidebar)
  }
}
