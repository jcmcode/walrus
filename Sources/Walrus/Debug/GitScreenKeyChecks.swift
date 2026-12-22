import AppKit
import SwiftUI
import WalrusCore

/// Presses real keys on the GitHub screen and the branch graph in an invisible window (part of
/// `WALRUS_SNAPSHOT_ONLY=GitHub`): the arrows select, Return and ⌘↩ assign, Esc clears the
/// filter before it closes. Prints `git screen keys: ok` or a `FAIL` line per problem.
@MainActor
enum GitScreenKeyChecks {
  static func run(_ model: AppModel, project: Project, feed: GitHubFeed) {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    let size = CGSize(width: 900, height: 500)
    let characters: [UInt16: String] = [
      36: "\r", 53: "\u{1b}",
      125: String(UnicodeScalar(NSDownArrowFunctionKey)!), 126: String(UnicodeScalar(NSUpArrowFunctionKey)!),
    ]
    func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) {
      guard let e = Snapshots.keyDown(characters[code] ?? "", code: code, flags, in: window) else { return }
      // As NSApplication does: a key with ⌘ is offered to the buttons' shortcuts.
      if flags.contains(.command) { _ = window.performKeyEquivalent(with: e) } else { window.sendEvent(e) }
      Snapshots.spin(0.1)
    }
    func type(_ text: String, in window: NSWindow) {
      guard let field = field(in: window.contentView) else { return expect(false, "no filter field") }
      window.makeFirstResponder(field)
      field.currentEditor()?.insertText(text)
      Snapshots.spin(0.1)
    }
    func mounted(_ view: some View, _ body: (NSWindow) -> Void) {
      let window = Snapshots.hiddenWindow(NSHostingView(rootView: view.environment(model)), size: size)
      Snapshots.spin(0.3)
      body(window)
      window.contentView = nil
      window.close()
    }
    /// What the last key asked to assign; nil if it asked nothing.
    func assigned() -> Int? {
      defer { model.githubAssign = nil }
      return model.githubAssign?.item.number
    }
    let up: UInt16 = 126, down: UInt16 = 125, enter: UInt16 = 36, esc: UInt16 = 53
    let issues = feed.issues.map(\.number)

    model.githubFeeds[project.id] = feed
    model.githubProject = project.id
    model.githubFocusItem = feed.issues[0].id
    mounted(GitHubView(project: project)) { w in
      press(enter, in: w)
      expect(assigned() == issues[0], "Return didn't assign the first issue")
      press(down, in: w)
      press(down, in: w)
      press(up, in: w)
      press(enter, in: w)
      expect(assigned() == issues[1], "↓↓↑ Return didn't assign the second issue")
      press(enter, .command, in: w)
      expect(assigned() == issues[1], "⌘↩ didn't assign the selected issue")
      type("palette", in: w)
      press(enter, .command, in: w)
      expect(assigned() == issues[2], "the filter didn't select its match")
      press(esc, in: w)
      expect(model.githubProject != nil, "Esc in a filter closed the screen")
      press(esc, in: w)
      expect(model.githubProject == nil, "Esc didn't close the screen")
    }
    // The list goes away under the keyboard: every issue was closed.
    model.githubProject = project.id
    model.githubFocusItem = feed.issues[0].id
    mounted(GitHubView(project: project)) { w in
      model.githubFeeds[project.id] = GitHubFeed(items: feed.pullRequests, fetchedAt: Date())
      Snapshots.spin(0.3)
      press(esc, in: w)
      expect(model.githubProject == nil, "Esc didn't close a tab that became empty")
    }
    // ⌘↩ belongs to the palette while it is open, and to nothing once the list is hidden.
    model.githubFeeds[project.id] = feed
    model.githubProject = project.id
    mounted(GitHubView(project: project)) { w in
      model.showPalette = true
      Snapshots.spin(0.2)
      press(enter, .command, in: w)
      expect(assigned() == nil, "⌘↩ assigned an issue under the palette")
      model.showPalette = false
      model.githubFeeds[project.id] = GitHubFeed(
        items: feed.items, fetchedAt: Date(), error: "No GitHub remote", errorKind: .notGitHubRepo)
      Snapshots.spin(0.2)
      press(enter, .command, in: w)
      expect(assigned() == nil, "⌘↩ assigned an issue that isn't shown")
    }
    model.githubProject = nil
    model.githubFeeds[project.id] = nil

    let (graph, details) = GitGraphSnapshots.fixtureGraph()
    model.gitGraphProject = project.id
    mounted(GitGraphView(project: project, cwd: project.path, previewGraph: graph, previewDetails: details)) { w in
      type("theme", in: w)
      press(down, in: w)
      press(esc, in: w)
      expect(model.gitGraphProject != nil, "Esc in a filter closed the graph")
      press(esc, in: w)
      expect(model.gitGraphProject == nil, "Esc didn't close the graph")
    }
    model.gitGraphProject = nil

    if failures.isEmpty { return print("git screen keys: ok") }
    for f in failures {
      print("FAIL git screen keys: \(f)")
      Snapshots.record("git screen keys: \(f)")
    }
  }

  private static func field(in view: NSView?) -> NSTextField? {
    guard let view else { return nil }
    if let f = view as? NSTextField, f.isEditable { return f }
    return view.subviews.lazy.compactMap { field(in: $0) }.first
  }
}
