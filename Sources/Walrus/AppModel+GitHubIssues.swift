import Foundation
import WalrusCore

/// Open the issue editor: for `item`, or for a new issue without one.
struct GitHubIssueRequest: Identifiable {
  let id = UUID()
  let project: Project
  var item: GitHubItem?
  /// Sample choices for snapshots, which must not run `gh`.
  var preview: GitHubIssueForm?
}

extension AppModel {
  func newIssue(in project: Project) {
    githubIssueEditor = GitHubIssueRequest(project: project)
  }

  func edit(_ item: GitHubItem, in project: Project) {
    guard item.kind == .issue else { return }
    githubIssueEditor = GitHubIssueRequest(project: project, item: item)
  }

  /// Forget the unsent text and show `item`, as GitHub returned it, without waiting for the
  /// next poll. A new issue is also selected.
  func issueSaved(_ item: GitHubItem, in project: Project, isNew: Bool) {
    let id = project.id
    githubIssueDrafts.set(nil, id, issue: isNew ? nil : item.number)
    guard projects.contains(where: { $0.id == id }) else { return }
    githubWrites[id, default: []].append((item, Date()))
    // Set before the early return so a new issue is still selected once the refresh arrives.
    if isNew, githubProject == id { githubFocusItem = item.id }
    guard var feed = githubFeeds[id], feed.fetchedAt != nil else { return refreshGitHub(project) }
    feed.items = GitHubIssues.applying(item, to: feed.items)
    githubFeeds[id] = feed
    githubCache.save(id, feed)
  }
}
