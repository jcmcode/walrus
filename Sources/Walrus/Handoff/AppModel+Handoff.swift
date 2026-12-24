import Foundation
import Observation
import WalrusCore

enum HandoffPhase {
  case setup, summarizing, review, launching
}

@Observable @MainActor
final class HandoffDraft: Identifiable {
  let id = UUID()
  let source: ThreadInfo
  var recipient: String
  var summarizer: String
  var newWorktree = false
  var includeChanges = false
  var canCreateWorktree = false
  var sourceBranch: String?
  /// What the new chat should know. A summary of the source chat, or code from the editor.
  var brief = ""
  /// What it should do, in the user's words. Sent after the brief.
  var instruction = ""
  /// Files of the source checkout that a new worktree won't have unless they are carried.
  var uncommitted = 0
  /// Set for a new task from the editor: the code it is about, as a title names it. There is no
  /// chat to sum up then, and `source` only says which checkout to start from.
  var subject: String?
  /// That code's file: a new worktree has to have it.
  var file: URL?
  @ObservationIgnored var onStart: ((ThreadInfo) -> Void)?
  var error: String?
  var phase = HandoffPhase.setup
  @ObservationIgnored var summaryTask: Task<Void, Never>?
  @ObservationIgnored var helper: ThreadSession?

  init(source: ThreadInfo, recipient: String, summarizer: String) {
    self.source = source
    self.recipient = recipient
    self.summarizer = summarizer
  }

  /// Exactly what the new chat is sent: the two fields of the sheet.
  var message: String { EditorHandoff.task(context: brief, instruction: instruction) }

  /// A task from the editor is only code until it says what to do with it.
  var isReady: Bool {
    let said = !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return subject == nil ? !message.isEmpty : said
  }

  func stopSummarizing() {
    summaryTask?.cancel()
    summaryTask = nil
    helper?.terminateNow(grace: 0.1)
    helper = nil
  }
}

extension AppModel {
  func canHandOff(_ source: ThreadInfo) -> Bool {
    // The brief's new thread would start in a checkout that is missing or on its way out.
    !source.isHidden && source.terminalHandoff != true && !worktreeUnavailable(source.id)
      && !isRemote(source)  // the summarizer and the workspace both need its checkout
  }

  func openHandoff(_ source: ThreadInfo) {
    guard handoffDraft == nil, canHandOff(source) else { return }
    let agents = availableAgents
    let candidates = agents.filter { agent in
      if let known = knownAgentModes(agent.id) {
        return ThreadSession.preferredReadOnlyModeID(in: known) != nil
      }
      return ["claude", "codex"].contains(agent.id)
    }
    let preferred = candidates.first { $0.id == source.agent } ?? candidates.first
      ?? agents.first { !StatusAgentCheck.cannotRun($0.id, knownAgentModes) } ?? agents.first
    let draft = HandoffDraft(
      source: source, recipient: (agents.first { $0.id != source.agent } ?? agents.first)?.id ?? "",
      summarizer: preferred?.id ?? "")
    handoffDraft = draft
    readCheckout(for: draft)
  }

  /// `file` is what a new task is about: with changes of its own that aren't committed, a new
  /// worktree carries them unless the user says otherwise. Its agent would read other code.
  private func readCheckout(for draft: HandoffDraft, file: URL? = nil) {
    let cwd = draft.source.cwd
    Task {
      let (branch, canBranch, uncommitted, touched) = await Task.detached {
        // Every untracked file by name, whatever the user has `git status` leave out.
        let changed = Set(Git.changedFiles(cwd).map(\.path))
        let root = URL(fileURLWithPath: Git.canonicalPath(Git.topLevel(cwd) ?? cwd))
        let path = file.flatMap {
          FileReference.relativePath(of: URL(fileURLWithPath: Git.canonicalPath($0.path)), inside: root)
        }
        let touched = path.map(changed.contains) ?? false
        return (
          Git.currentBranch(cwd), Git.isRepo(cwd) && Git.resolveCommit(cwd) != nil, changed.count, touched)
      }.value
      draft.sourceBranch = branch
      draft.canCreateWorktree = canBranch
      draft.uncommitted = uncommitted
      if touched { draft.includeChanges = true }
    }
  }

  /// "Hand Off as New Task…": what is selected in `doc`, or the file, to a new chat with the
  /// agent and checkout picked in the sheet. Saved first, like anything an agent is asked about.
  func openEditorTask(
    _ doc: MarkdownDocument, instruction: String = "", in host: CodeEditorHost? = nil, started: (() -> Void)? = nil
  ) {
    guard handoffDraft == nil, let url = doc.url,
      let project = projects.first(where: { markdownDocks[$0.id]?.docs.contains { $0 === doc } == true })
    else { return }
    if let blocked = writeBlocker(for: url) { return askFailed(blocked) }
    let source = editorSource(doc, url, in: project)
    // Taken now: the save may ask a question, and the caret can move meanwhile.
    guard var selection = editorSelection(doc, for: source.cwd, in: host) else { return askFailed("This file isn't open.") }
    selection.unsaved = false
    let subject = selection.text == nil ? doc.title : EditorSelection.reference(doc.title, (host ?? doc.editor).shown.caret.lines)
    MarkdownPanelActions.save(doc, in: mainWindow) { [weak self] saved in
      // Later: a question the save asked is still closing, and a window shows one sheet.
      DispatchQueue.main.async {
        guard let self, self.handoffDraft == nil else { return }
        guard saved, doc.url == url else { return self.askFailed(doc.saveError ?? "The file wasn't saved.") }
        let draft = HandoffDraft(source: source, recipient: self.preferredAgent(for: project), summarizer: "")
        draft.subject = subject
        draft.file = url
        draft.brief = EditorHandoff.block(selection, instruction: "").trimmingCharacters(in: .newlines)
        draft.instruction = instruction
        draft.phase = .review
        draft.onStart = { [weak doc] chat in
          doc?.discussionThread = chat.id
          doc?.asking = false
          started?()
        }
        self.handoffDraft = draft
        self.readCheckout(for: draft, file: url)
      }
    }
  }

  /// Straight to the brief, for a follow-up that needs no account of the chat so far.
  func skipSummary(_ draft: HandoffDraft) {
    guard handoffDraft === draft, draft.phase == .setup else { return }
    draft.error = nil
    draft.summarizer = ""  // nobody prepared it
    draft.brief = "This follows on from the chat “\(draft.source.title)”."
    draft.phase = .review
  }

  func dismissHandoff() {
    guard handoffDraft?.phase != .launching else { return }
    handoffDraft?.stopSummarizing()
    handoffDraft = nil
  }

  func summarizeHandoff(_ draft: HandoffDraft) {
    guard handoffDraft === draft, draft.phase == .setup else { return }
    guard let spec = availableAgents.first(where: { $0.id == draft.summarizer }) else {
      draft.error = "Choose an installed summarizer."
      return
    }
    guard let source = threadInfo(for: draft.source.id), canHandOff(source) else {
      draft.error = "The source chat is no longer available."
      return
    }
    draft.phase = .summarizing
    draft.error = nil
    // A newly attached host mirror can exist before its first delivery of rows.
    let live = (existingSession(source.id)?.items).flatMap { $0.isEmpty ? nil : $0 }
    let store = self.store
    draft.summaryTask = Task {
      defer {
        draft.summaryTask = nil
        draft.helper = nil
      }
      do {
        let prompt = try await Task.detached(priority: .userInitiated) {
          let items = try live ?? store.loadTranscriptIfPresent(source.id) ?? []
          var checkout = source
          checkout.branch = Git.currentBranch(source.cwd)
          return HandoffBrief.prompt(source: checkout, items: items)
        }.value
        try Task.checkCancellation()
        guard let prompt else { throw HandoffSummary.Failure("This chat has no transcript to hand off yet.") }
        // Keep helper history outside the project and its agent configuration. Only the
        // receiving thread is added to the index or connected through the session host.
        let directory = store.stateURL.deletingLastPathComponent().appendingPathComponent("handoff")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let info = ThreadInfo(projectID: source.projectID, agent: spec.id, title: "Prepare handoff", cwd: directory.path)
        let session = ThreadSession(thread: info, spec: spec)
        draft.helper = session
        draft.brief = try await HandoffSummary.run(session: session, prompt: prompt, sourceDirectory: source.cwd)
        draft.phase = .review
      } catch {
        guard !Task.isCancelled else { return }
        draft.error = error.localizedDescription
        draft.phase = .setup
      }
    }
  }

  func launchHandoff(_ draft: HandoffDraft) {
    guard handoffDraft === draft, draft.phase == .review else { return }
    let message = draft.message
    let recipient = draft.recipient
    let isTask = draft.subject != nil
    guard draft.isReady, availableAgents.contains(where: { $0.id == recipient }) else {
      draft.error = "Choose an installed agent and say what it should do."
      return
    }
    guard let source = threadInfo(for: draft.source.id) ?? (isTask ? draft.source : nil), let project = project(for: source) else {
      draft.error = "The source thread or its project is no longer available."
      return
    }
    guard !statusUpdatePending else {
      draft.error = "Walrus is preparing to update. Start the handoff after it reopens."
      return
    }
    let root = config.worktreeRoot
    let managedCheckouts = threads.filter { $0.projectID == project.id && $0.isWorktree }.map(\.effectiveWorktreePath)
    let newWorktree = draft.newWorktree
    let includeChanges = newWorktree && draft.includeChanges
    let file = draft.file?.path, skills = projectSkills.store
    draft.phase = .launching
    draft.error = nil
    preparingThreadWorkspaces += 1
    Task {
      defer { preparingThreadWorkspaces -= 1 }
      do {
        let (space, branch) = try await Task.detached(priority: .userInitiated) {
          let branch = Git.currentBranch(source.cwd)
          let space = try HandoffWorkspace.prepare(source: source, newWorktree: newWorktree,
            root: root, includeChanges: includeChanges, managedCheckouts: managedCheckouts, file: file, skills: skills)
          return (space, branch)
        }.value
        let target = ThreadInfo(projectID: project.id, agent: recipient, cwd: space.cwd)
        var failure = unavailableAgentMessage(for: target)
        if (!isTask && threadInfo(for: source.id) == nil) || self.project(for: source) == nil {
          failure = "The source thread or its project was removed."
        }
        if let failure {
          try await Task.detached { try space.rollback(skills: skills) }.value
          throw HandoffSummary.Failure(failure)
        }
        let title = draft.subject.map { EditorHandoff.taskTitle(instruction: draft.instruction, file: $0) }
          ?? (source.title.hasPrefix("Handoff · ") ? source.title : "Handoff · \(source.title)")
        // A handoff from a fork pull request's thread is still the fork's code: no setup. A task
        // from the editor is whoever's code the checkout holds, not just the chat's it was near.
        let withheld = isWorktreeSetupWithheld(source)
          || shouldWithholdSetup(from: source.cwd, currentBranch: branch, targetBranch: space.branch)
        let skipped = withheld && space.isWorktree && claimWithheldWorktree(space.freshWorktree, at: space.worktreePath ?? space.cwd, in: project)
        let thread = startThread(in: project, agent: recipient, cwd: space.cwd, branch: space.branch,
          isWorktree: space.isWorktree, worktreePath: space.worktreePath,
          firstMessage: message, title: title, linkedItem: isTask ? nil : source.linkedItem,
          worktreeBaseSHA: space.worktreeBaseSHA, freshWorktree: withheld ? nil : space.freshWorktree)
        if withheld { withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived) }
        draft.onStart?(thread)
        finishHandoff(to: thread, brief: message)
      } catch {
        draft.error = (error as? GitError)?.message ?? error.localizedDescription
        draft.phase = .review
      }
    }
  }

  /// A hosted send can return a transport error after the new thread has been opened.
  /// Keep the reviewed message in its composer. Only the user can retry an uncertain delivery.
  func finishHandoff(to thread: ThreadInfo, brief: String) {
    if let session = existingSession(thread.id), session.status == .error,
      !session.items.contains(where: { $0.kind == .user }) {
      drafts[thread.id] = brief
      draftRestores[thread.id, default: 0] += 1
    }
    handoffDraft = nil
  }
}
