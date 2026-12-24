import Foundation

/// Where a chat's own work starts, moved along with a rebase or an update from the main branch.
///
/// `ThreadInfo.worktreeBaseSHA` wins in `Git.branchBase` while it is an ancestor of HEAD, and it
/// still is one after both operations. Left alone, the Branch view would list everything main
/// did meanwhile as the chat's own work.
package struct ReviewStartEdit: Equatable, Sendable {
  package struct Start: Equatable, Sendable {
    package var base: String?
    package var baseline: String?
  }

  package let thread: UUID
  package let before: Start
  package let after: Start

  /// The edits for the chats whose own worktree the plan ran in. Others there have no recorded
  /// start: their review follows the merge-base, which Git keeps right by itself.
  package static func edits(
    after plan: GitOperationPlan, threads: [ThreadInfo], resolve: (String) -> String = Git.canonicalPath
  ) -> [ReviewStartEdit] {
    guard let tip = start(after: plan) else { return [] }
    let checkout = resolve(plan.checkout)
    return threads.compactMap { thread in
      let before = Start(base: thread.worktreeBaseSHA, baseline: thread.worktreeBaselineSHA)
      guard thread.isWorktree, before.base != nil || before.baseline != nil,
        resolve(thread.effectiveWorktreePath) == checkout
      else { return nil }
      // A subagent's baseline can be a commit of its parent's uncommitted edits. It isn't on
      // the tip's side of history, so `finish_agent_worktree inspect` then counts those edits
      // as the subagent's. Keeping the old one would count all of main's commits instead.
      let after = Start(base: before.base.map { _ in tip }, baseline: before.baseline.map { _ in tip })
      return after == before ? nil : ReviewStartEdit(thread: thread.id, before: before, after: after)
    }
  }

  /// The commit reviews start from afterwards, nil when they stay where they were. Merging any
  /// other branch in is work that arrived in this one, so it stays part of its review.
  package static func start(after plan: GitOperationPlan) -> String? {
    switch plan.operation {
    case .rebase(_, let onto):
      return plan.tips[onto.fullRef]
    case .merge(let source, _, _):
      let name = source.remote ? source.name.drop(while: { $0 != "/" }).dropFirst() : source.name[...]
      guard let main = plan.mainBranch, name == main else { return nil }
      return plan.tips[source.fullRef]
    case .switchBranch, .checkoutCommit, .newBranch, .newWorktree, .removeWorktree:
      return nil
    }
  }

  package func apply(to thread: inout ThreadInfo) {
    replace(before, with: after, in: &thread)
  }

  /// Undo leaves a start alone that something else has moved since.
  package func revert(_ thread: inout ThreadInfo) {
    replace(after, with: before, in: &thread)
  }

  private func replace(_ old: Start, with new: Start, in thread: inout ThreadInfo) {
    guard thread.id == self.thread, thread.worktreeBaseSHA == old.base, thread.worktreeBaselineSHA == old.baseline
    else { return }
    thread.worktreeBaseSHA = new.base
    thread.worktreeBaselineSHA = new.baseline
  }
}
