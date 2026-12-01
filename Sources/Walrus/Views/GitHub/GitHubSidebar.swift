import SwiftUI
import WalrusCore

/// Compact open-issue / open-PR counts in a project's sidebar header; click opens the GitHub view.
struct GitHubSidebarBadge: View {
  @Environment(AppModel.self) private var model
  let project: Project

  var body: some View {
    let feed = model.githubFeeds[project.id]
    let active = model.githubProject == project.id
    if (feed != nil && feed?.hasNoGitHubRemote != true) || active {
      Button { model.openGitHub(project) } label: {
        HStack(spacing: 6) {
          if let feed, feed.fetchedAt != nil {
            count("smallcircle.filled.circle", feed.issues.count)
            count("arrow.triangle.pull", feed.pullRequests.count)
          }
          if feed?.error != nil, feed?.hasNoGitHubRemote != true {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.amber)
          }
        }
        .font(Theme.mono(10.5))
        .foregroundStyle(active ? Theme.text : Theme.textDim)
        .padding(.horizontal, 5).padding(.vertical, 1.5)
        .background(
          active ? Theme.accent.opacity(0.22) : Theme.text.opacity(0.06),
          in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      }
      .buttonStyle(.plain)
      .help(help(feed))
    }
  }

  private func count(_ symbol: String, _ n: Int) -> some View {
    HStack(spacing: 2) {
      Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold))
      Text("\(n)")
    }
  }

  private func help(_ feed: GitHubFeed?) -> String {
    if let e = feed?.error { return "GitHub: \(e)" }
    guard let feed else { return "GitHub issues & PRs (⇧⌘G)" }
    return "\(feed.issues.count) open issues · \(feed.pullRequests.count) open PRs (⇧⌘G)"
  }
}

/// "#12" chip on a thread row that was assigned from an issue/PR.
struct GitHubRefChip: View {
  let ref: GitHubRef

  var body: some View {
    HStack(spacing: 2) {
      Image(systemName: ref.kind == .issue ? "smallcircle.filled.circle" : "arrow.triangle.pull")
        .font(.system(size: 8, weight: .semibold))
      Text("#\(ref.number)").font(Theme.mono(10))
    }
    .foregroundStyle(Theme.green.opacity(0.85))
    .help("\(ref.kind == .issue ? "Issue" : "PR") #\(ref.number): \(ref.title)")
  }
}
