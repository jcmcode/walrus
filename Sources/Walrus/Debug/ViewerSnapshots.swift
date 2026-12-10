import SwiftUI
import WalrusCore

/// Snapshots of the file viewer (rendered + source) and of a transcript with clickable file paths.
@MainActor
enum ViewerSnapshots: SnapshotArea {
  static let markdown = """
    # Beach Landing Page

    A small **static site** for the *summer promo*. See [the plan](docs/plan.md) and the
    [style notes](docs/style.md) for context, or open `beach.html` directly.

    ## Goals

    - Ship a single `beach.html` with inline CSS
    - Keep the page under **50 KB**
      - no external fonts
      - no frameworks
    - [x] Hero section
    - [ ] Pricing table

    1. Draft the copy
    2. Build the layout
    3. Review with design

    > Heads up: the hero image is a placeholder until the photo shoot lands.

    ## Pricing

    | Plan | Price | Notes |
    | --- | --- | --- |
    | Day pass | $12 | Includes umbrella |
    | Week | $60 | Best for families |
    | Season | $240 | Parking included |

    ## Build

    ```swift
    struct Page {
      let title: String
      func render() -> String { "<h1>\\(title)</h1>" }
    }
    ```

    ```sh
    open beach.html
    ```

    ---

    Questions? Read [Swift docs](https://swift.org) or ping the team.
    """

  static func render(_ r: Snapshots.Renderer) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-viewer-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(
      at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    for f in ["beach.html", "docs/plan.md", "docs/style.md"] {
      try? "x".write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8)
    }
    let files = ["beach.html", "docs/plan.md", "docs/style.md", "README.md"]

    // `[open](plan.md:3)` parses with the URL scheme `plan.md`; once the file is verified it
    // must still become a file link carrying its line, not go to the system.
    let lineLink = "[open](beach.html:3) and [site](https://example.com:8080)"
    if let parsed = try? AttributedString(markdown: lineLink) {
      let rewritten = FileLinkRewriter.apply(parsed, map: ["beach.html:3": dir.appendingPathComponent("beach.html").path])
      let links = rewritten.runs.compactMap(\.link)
      let ok = links.count == 2 && FileLinkRewriter.line(from: links[0]) == 3
        && FileLinkRewriter.absolutePath(from: links[0]) == dir.appendingPathComponent("beach.html").path
        && links[1].scheme == "https"
      print("\(ok ? "PASS" : "FAIL") viewer name:line link rewritten \(ok ? "" : "\(links)")")
      if !ok { exit(EXIT_FAILURE) }
    }

    r.shot("viewer-rendered", CGSize(width: 520, height: 820)) {
      FilesPanel(
        cwd: dir.path, threadID: UUID(), previewFiles: files, previewSelected: "docs/plan.md",
        previewContent: markdown)
    }
    r.shot("viewer-source", CGSize(width: 520, height: 820)) {
      FilesPanel(
        cwd: dir.path, threadID: UUID(), previewFiles: files, previewSelected: "docs/plan.md",
        previewContent: markdown, previewSource: true)
    }
    FilesSnapshots.render(r)

    // Transcript with clickable file paths.
    let thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Build beach page", cwd: dir.path, branch: "main")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    let items: [ChatItem] = [
      ChatItem(id: "v1", kind: .user, text: "Make me a beach landing page and a plan for it."),
      ChatItem(
        id: "v2", kind: .tool,
        tool: ToolInfo(
          id: "w1", title: "Write beach.html", kind: "edit", status: "completed",
          content: [
            .diff(path: dir.path + "/docs/plan.md", oldText: nil, newText: "# Plan\n\n- build the page\n- ship it\n")
          ],
          locations: [dir.path + "/beach.html"])),
      ChatItem(
        id: "v3", kind: .assistant,
        text: """
          Done. I wrote `beach.html` and a plan in `docs/plan.md`.

          - Open [the style notes](docs/style.md) for colors
          - `missing.md` and `swift build` stay plain text since they are not files here
          - Set the title in `beach.html` and run `open beach.html`
          """),
    ]
    r.shot("viewer-transcript-links", CGSize(width: 780, height: 460), settle: 0.8) {
      TranscriptView(session: session, overrideItems: items)
        .background(Theme.bg)
    }
  }
}
