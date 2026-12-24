import Foundation

/// What to ask an agent when Git can't combine two branches by itself.
package struct ConflictRequest: Equatable, Sendable {
  /// The branch whose checkout the agent has to work in.
  package let branch: String
  package let text: String

  /// Nil when the plan has no conflicts, or no local branch where they could be resolved.
  package init?(_ plan: GitOperationPlan) {
    guard let conflicts = plan.conflicts else { return nil }
    let files = Self.files(conflicts.paths)
    let ending = "Don't push. Tell me how you resolved each file."
    func merge(_ source: String, into target: String) -> String {
      "Merge \(Self.code(source)) into \(Self.code(target)) in this checkout. These files conflict: \(files). "
        + "Keep the intent of both sides, run the relevant tests and commit the merge. " + ending
    }
    switch plan.operation {
    case .merge(let source, let target, _) where target == plan.mainBranch:
      // Resolved on the branch, where its chat knows the work, so main only ever gets a merge
      // that is already clean.
      guard !source.remote else { return nil }
      branch = source.name
      text = merge(target, into: source.name)
    case .merge(let source, let target, _):
      branch = target
      text = merge(source.name, into: target)
    case .rebase(let name, let onto):
      branch = name
      let stop = conflicts.commit.map { "It stops at the commit \(Self.code($0)), where these files conflict" }
        ?? "These files conflict"
      text = "Rebase \(Self.code(name)) onto \(Self.code(onto.name)) in this checkout. \(stop): \(files). "
        + "Later commits may conflict too. Keep the intent of both sides, finish the rebase and run the relevant tests. "
        + ending
    default:
      return nil
    }
  }

  private static func files(_ paths: [String]) -> String {
    let limit = 30
    let shown = paths.prefix(limit).map(code).joined(separator: ", ")
    return paths.count > limit ? shown + " and \(paths.count - limit) more" : shown
  }

  /// Names come from the repository: one with a line break or backtick must not end its own
  /// quoting and read as part of the request.
  private static func code(_ name: String) -> String {
    let plain = String(name.map { $0 == "`" ? "'" : $0.isNewline ? " " : $0 })
    return "`\(plain)`"
  }
}
