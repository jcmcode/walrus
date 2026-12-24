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
  var brief = ""
  var error: String?
  var phase = HandoffPhase.setup
  @ObservationIgnored var summaryTask: Task<Void, Never>?
  @ObservationIgnored var helper: ThreadSession?

  init(source: ThreadInfo, recipient: String, summarizer: String) {
    self.source = source
    self.recipient = recipient
    self.summarizer = summarizer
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
    Task {
      let (branch, canBranch) = await Task.detached {
        (Git.currentBranch(source.cwd), Git.isRepo(source.cwd) && Git.resolveCommit(source.cwd) != nil)
      }.value
      draft.sourceBranch = branch
      draft.canCreateWorktree = canBranch
    }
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
    let brief = draft.brief.trimmingCharacters(in: .whitespacesAndNewlines)
    let recipient = draft.recipient
    guard !brief.isEmpty, availableAgents.contains(where: { $0.id == recipient }) else {
      draft.error = "Choose an installed agent and enter a starting prompt."
      return
    }
    guard let source = threadInfo(for: draft.source.id), let project = project(for: source) else {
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
    draft.phase = .launching
    draft.error = nil
    preparingThreadWorkspaces += 1
    Task {
      defer { preparingThreadWorkspaces -= 1 }
      do {
        let space = try await Task.detached(priority: .userInitiated) {
          try HandoffWorkspace.prepare(source: source, newWorktree: newWorktree,
            root: root, includeChanges: includeChanges, managedCheckouts: managedCheckouts)
        }.value
        let target = ThreadInfo(projectID: project.id, agent: recipient, cwd: space.cwd)
        var failure = unavailableAgentMessage(for: target)
        if threadInfo(for: source.id) == nil || self.project(for: source) == nil {
          failure = "The source thread or its project was removed."
        }
        if let failure {
          try await Task.detached { [skills = projectSkills.store] in try space.rollback(skills: skills) }.value
          throw HandoffSummary.Failure(failure)
        }
        let title = source.title.hasPrefix("Handoff · ") ? source.title : "Handoff · \(source.title)"
        // A handoff from a fork pull request's thread is still the fork's code: no setup.
        let withheld = isWorktreeSetupWithheld(source)
        let skipped = withheld && space.isWorktree && claimWithheldWorktree(space.freshWorktree, at: space.worktreePath ?? space.cwd, in: project)
        let thread = startThread(in: project, agent: recipient, cwd: space.cwd, branch: space.branch,
          isWorktree: space.isWorktree, worktreePath: space.worktreePath,
          firstMessage: brief, title: title, linkedItem: source.linkedItem,
          worktreeBaseSHA: space.worktreeBaseSHA, freshWorktree: space.freshWorktree)
        if withheld { withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived) }
        finishHandoff(to: thread, brief: brief)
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
