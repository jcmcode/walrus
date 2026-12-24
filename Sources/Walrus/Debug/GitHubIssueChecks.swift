import AppKit
import SwiftUI
import WalrusCore

/// The issue editor's draft and list handling against a real model (part of
/// `WALRUS_SNAPSHOT_ONLY=GitHub`). Never runs `gh`. Prints `github issues: ok` or `FAIL` lines.
@MainActor
enum GitHubIssueChecks {
  static func run(_ model: AppModel, project: Project, feed: GitHubFeed, form: GitHubIssueForm) {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    func mounted(_ request: GitHubIssueRequest, _ body: (NSWindow) -> Void) {
      let view = GitHubIssueSheet(request: request).environment(model)
      let window = Snapshots.hiddenWindow(NSHostingView(rootView: view), size: CGSize(width: 560, height: 620))
      Snapshots.spin(0.3)
      body(window)
      window.contentView = nil
      window.close()
    }
    func titleField(_ view: NSView?) -> NSTextField? {
      guard let view else { return nil }
      if let f = view as? NSTextField, f.isEditable { return f }
      return view.subviews.lazy.compactMap { titleField($0) }.first
    }

    // Text survives the sheet closing, and comes back.
    let new = GitHubIssueRequest(project: project, preview: form)
    mounted(new) { w in
      guard let field = titleField(w.contentView) else { return expect(false, "no title field") }
      w.makeFirstResponder(field)
      field.currentEditor()?.insertText("Unsent")
      Snapshots.spin(0.2)
    }
    expect(model.githubIssueDrafts.edit(project.id, issue: nil)?.draft.title == "Unsent", "a closed sheet lost its text")
    mounted(new) { w in
      expect(titleField(w.contentView)?.stringValue == "Unsent", "the draft didn't come back")
    }

    // Opening an issue and closing it again leaves no draft.
    let issue = feed.issues[0]
    var editing = form
    editing.latest = issue
    editing.latest?.title = "Renamed on GitHub"
    mounted(GitHubIssueRequest(project: project, item: issue, preview: editing)) { w in
      expect(titleField(w.contentView)?.stringValue == "Renamed on GitHub", "the editor showed an old title")
    }
    expect(model.githubIssueDrafts.edit(project.id, issue: issue.number) == nil, "an untouched issue left a draft")

    // Someone else changed the same title. Closing without saving must not settle it.
    var mine = GitHubIssueEdit(original: GitHubIssueDraft(issue))
    mine.draft.title = "My title"
    model.githubIssueDrafts.set(mine, project.id, issue: issue.number)
    mounted(GitHubIssueRequest(project: project, item: issue, preview: editing)) { w in
      expect(titleField(w.contentView)?.stringValue == "My title", "a clash replaced the typed title")
    }
    var kept = model.githubIssueDrafts.edit(project.id, issue: issue.number)
    expect(kept?.absorb(GitHubIssueDraft(editing.latest!)) == [.title], "closing the sheet settled a clash")
    model.githubIssueDrafts.set(nil, project.id, issue: issue.number)

    // Opening a draft with labels the account may no longer set keeps them.
    let labeled = GitHubIssueEdit(draft: GitHubIssueDraft(title: "T", labels: ["bug"]))
    model.githubIssueDrafts.set(labeled, project.id, issue: nil)
    var reader = form
    reader.canTriage = false
    mounted(GitHubIssueRequest(project: project, preview: reader)) { _ in }
    expect(model.githubIssueDrafts.edit(project.id, issue: nil) == labeled, "opening a draft dropped its labels")

    // A saved issue shows at once, selected, and its draft is gone.
    model.githubFeeds[project.id] = feed
    model.githubProject = project.id
    let made = GitHubItem(kind: .issue, number: 99, title: "Unsent")
    model.issueSaved(made, in: project, isNew: true)
    expect(model.githubFeeds[project.id]?.issues.first?.number == 99, "a new issue isn't listed")
    expect(model.githubFocusItem == made.id, "a new issue isn't selected")
    expect(model.githubIssueDrafts.edit(project.id, issue: nil) == nil, "a sent draft was kept")
    model.githubFocusItem = nil
    model.githubFeeds[project.id] = nil
    model.githubWrites[project.id] = nil

    // Without a loaded feed, a saved new issue still queues itself for selection once refreshed.
    model.issueSaved(made, in: project, isNew: true)
    expect(model.githubFocusItem == made.id, "a new issue saved before the feed loaded isn't selected")
    model.githubFocusItem = nil
    model.githubProject = nil
    model.githubWrites[project.id] = nil

    if failures.isEmpty { return print("github issues: ok") }
    for f in failures {
      print("FAIL github issues: \(f)")
      Snapshots.record("github issues: \(f)")
    }
  }
}
