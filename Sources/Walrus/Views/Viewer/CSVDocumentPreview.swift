import SwiftUI
import WalrusCore

/// A selection belongs to the exact text on screen. An agent's rewrite, a source edit or a
/// file switch drops the old grid before the replacement finishes parsing.
struct CSVDocumentPreview: View {
  let text: String
  let revision: Int
  let path: String
  let project: Project?
  let threadID: UUID?
  /// Open in the editor: questions go to a chat in the file's own checkout, whichever is in front.
  var document: MarkdownDocument?
  var hasUnsavedEdits = false
  var onDiscuss: ((UUID) -> Void)?
  @Environment(AppModel.self) private var model
  private struct Source: Hashable {
    let path: String
    let revision: Int
  }
  private var source: Source { Source(path: path, revision: revision) }
  @State private var parsed: (source: Source, table: CSVTable)?
  @State private var newChatPrompt: String?
  @State private var startingChat = false
  @State private var chatError: String?
  @State private var labelsFromFirstRow = false
  /// `documentThread`, kept for the tooltip: finding it looks at every chat's folder.
  @State private var found: ThreadInfo?

  private var documentThread: ThreadInfo? { document.flatMap { model.discussionTarget($0, in: project) } }
  private struct Place: Hashable {
    let path: String
    let front: UUID?
    let discussed: UUID?
  }

  private var thread: ThreadInfo? {
    if document != nil { return found }
    guard let threadID, let thread = model.threadInfo(for: threadID), thread.projectID == project?.id,
      !thread.archived, !thread.isHidden, thread.terminalHandoff != true,
      model.unavailableAgentMessage(for: thread) == nil
    else { return nil }
    return thread
  }

  var body: some View {
    Group {
      if let parsed, parsed.source == source {
        CSVPreview(table: parsed.table, path: path, ask: canDiscuss ? discuss : nil,
                   askHelp: thread.map { "Add a question to the draft in “\($0.title)”" }
                     ?? "Choose an agent to start a chat about these cells",
                   labelsFromFirstRow: $labelsFromFirstRow)
          .id(parsed.source)
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .task(id: source) {
      guard parsed?.source != source else { return }
      if parsed != nil {
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      }
      let table = await Self.parse(text)
      if !Task.isCancelled { parsed = (source, table) }
    }
    .onChange(of: Place(path: path, front: model.selection, discussed: document?.discussionThread), initial: true) {
      found = documentThread
    }
    .onChange(of: source) { newChatPrompt = nil }
    .onChange(of: path) {
      newChatPrompt = nil
      labelsFromFirstRow = false
    }
    .confirmationDialog("Start a chat about this selection", isPresented: Binding(
      get: { newChatPrompt != nil }, set: { if !$0 { newChatPrompt = nil } }
    ), titleVisibility: .visible, presenting: newChatPrompt) { prompt in
      if let project {
        ForEach(model.availableAgents(in: project)) { agent in
          Button("New chat with \(agent.name)") {
            startingChat = true
            Task {
              defer { startingChat = false }
              do {
                let chat: ThreadInfo
                if let document, let url = document.url {
                  if let blocked = model.writeBlocker(for: url) { throw GitError(blocked) }
                  chat = try await model.startCSVChat(
                    prompt, path: path, in: project, agent: agent.id, source: model.editorSource(document, url, in: project))
                } else {
                  chat = try await model.startCSVChat(prompt, path: path, in: project, agent: agent.id, from: threadID)
                }
                onDiscuss?(chat.id)
              } catch { chatError = (error as? GitError)?.message ?? error.localizedDescription }
            }
          }
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Choose an agent in \(project?.name ?? "this project"). You can edit the question before sending.")
    }
    .alert("Couldn’t start the CSV chat", isPresented: Binding(
      get: { chatError != nil }, set: { if !$0 { chatError = nil } }
    )) { Button("OK") {} } message: { Text(chatError ?? "") }
  }

  private var canDiscuss: Bool {
    !startingChat && (thread != nil || (project != nil && model.sessionHostError == nil && !model.availableAgents(in: project).isEmpty))
  }

  private func discuss(_ prompt: String) {
    let prompt = hasUnsavedEdits ? "This selection includes unsaved edits in the CSV preview.\n\n" + prompt : prompt
    // Looked at again: it may have been archived, or its worktree be gone, since.
    let target = document != nil ? documentThread : thread
    if document != nil { found = target }
    if let thread = target {
      model.insertCSVSelection(prompt, in: thread.id)
      onDiscuss?(thread.id)
    } else {
      newChatPrompt = prompt
    }
  }

  @concurrent private static func parse(_ text: String) async -> CSVTable { CSVTable.parse(text) }
}

extension AppModel {
  /// A file from a linked checkout may exist only there. Inherit that checkout and its
  /// cleanup and setup rules when the file is inside it; unrelated files use the project.
  func startCSVChat(
    _ prompt: String, path: String, in project: Project, agent: String, from threadID: UUID?
  ) async throws -> ThreadInfo {
    let source = threadID.flatMap(threadInfo(for:)).flatMap { $0.projectID == project.id && !isRemote($0) ? $0 : nil }
    return try await startCSVChat(prompt, path: path, in: project, agent: agent, source: source)
  }

  /// `source` needn't be in the index: it can stand for a checkout no chat works in.
  func startCSVChat(
    _ prompt: String, path: String, in project: Project, agent: String, source: ThreadInfo?, title: String? = nil, focus: Bool = true
  ) async throws -> ThreadInfo {
    let indexed = source.map { threadInfo(for: $0.id) != nil } ?? false
    let managed = threads.filter { $0.projectID == project.id && $0.isWorktree }.map(\.effectiveWorktreePath)
    let root = config.worktreeRoot
    let space = try await Task.detached(priority: .userInitiated) { () throws -> HandoffWorkspace? in
      guard var source else { return nil }
      let file = URL(fileURLWithPath: Git.canonicalPath(path))
      func containsFile(_ directory: String) -> Bool {
        FileReference.relativePath(of: file, inside: URL(fileURLWithPath: Git.canonicalPath(directory))) != nil
      }
      if !containsFile(source.cwd) {
        // A thread's cwd can be a subdirectory of the same checkout as the CSV.
        guard let checkout = Git.topLevel(source.cwd), containsFile(checkout) else { return nil }
        source.cwd = checkout
      }
      return try HandoffWorkspace.prepare(source: source, newWorktree: false, root: root, managedCheckouts: managed)
    }.value
    guard projects.contains(where: { $0.id == project.id }),
      space == nil || !indexed || source.flatMap({ threadInfo(for: $0.id) }) != nil
    else { throw GitError("The source thread or its project was removed.") }
    if let message = unavailableAgentMessage(for: ThreadInfo(projectID: project.id, agent: agent, cwd: space?.cwd ?? project.path)) {
      throw GitError(message)
    }
    let chat = startCSVChat(prompt, path: path, in: project, agent: agent, sharing: space, title: title, focus: focus)
    if space != nil, let source, isWorktreeSetupWithheld(source) {
      withholdWorktreeSetup(from: chat, skipped: false, why: .derived)
    }
    return chat
  }

  /// Starting with an empty first message leaves the selected excerpt available for review.
  func startCSVChat(
    _ prompt: String, path: String, in project: Project, agent: String, sharing space: HandoffWorkspace? = nil,
    title: String? = nil, focus: Bool = true
  ) -> ThreadInfo {
    let chat = startThread(in: project, agent: agent, cwd: space?.cwd, branch: space?.branch,
      isWorktree: space?.isWorktree ?? false, worktreePath: space?.worktreePath,
      title: title ?? URL(fileURLWithPath: path).lastPathComponent)
    if focus {
      insertCSVSelection(prompt, in: chat.id)
    } else {
      if showingWorkspace { quietPane = chat.id }
      insertIntoComposer(prompt, thread: chat.id, focus: false)
    }
    return chat
  }

  /// The chat is brought beside the editor, so the draft is in view (`revealPanes`).
  func insertCSVSelection(_ prompt: String, in thread: UUID) {
    if selection != thread { selection = thread }
    insertIntoComposer(prompt, thread: thread)
  }
}
