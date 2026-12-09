import SwiftUI
import WalrusCore

/// Snapshots of the Files panel's line jumps and Contents search, plus the editor setting.
/// Rendered with the Viewer area (`WALRUS_SNAPSHOT_ONLY=Viewer`).
@MainActor
enum FilesSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let source = (1...90).map { n in
      n % 9 == 0 ? "" : "  let value\(n) = compute(\(n))  // step \(n) of the pipeline"
    }.joined(separator: "\n")
    let files = ["Sources/App/Pipeline.swift", "Sources/App/Main.swift", "docs/plan.md", "README.md"]

    // Static: the marked line (the scroll itself is checked by the live shot below).
    r.shot("files-line-marked", CGSize(width: 520, height: 520), settle: 0.6) {
      FilesPanel(
        cwd: "/tmp/walrus-demo", threadID: UUID(), previewFiles: files,
        previewSelected: "Sources/App/Pipeline.swift", previewContent: source, previewLine: 12)
    }

    let hits = FileContentSearch.Results(
      hits: [
        .init(path: "Sources/App/Pipeline.swift", line: 12, text: "let value12 = compute(12)  // step 12 of the pipeline"),
        .init(path: "Sources/App/Pipeline.swift", line: 40, text: "let value40 = compute(40)"),
        .init(path: "Sources/App/Main.swift", line: 3, text: "print(compute(1))"),
        .init(path: "a/very/deeply/nested/folder/with/a/long/name/Helpers.swift", line: 1204, text: "func compute(_ n: Int) -> Int { n * 2 }"),
        .init(path: "docs/plan.md", line: 7, text: "- compute the totals before the layout pass, then cache them for the next run"),
      ],
      truncated: true)
    r.shot("files-content-search", CGSize(width: 520, height: 520), settle: 0.6) {
      FilesPanel(
        cwd: "/tmp/walrus-demo", threadID: UUID(), previewFiles: files,
        previewSelected: "Sources/App/Pipeline.swift", previewContent: source, previewLine: 12,
        previewQuery: "compute", previewHits: hits)
    }
    r.shot("files-content-search-narrow", CGSize(width: 320, height: 300), settle: 0.3) {
      FilesPanel(
        cwd: "/tmp/walrus-demo", threadID: UUID(), previewFiles: files,
        previewQuery: "nothing here", previewHits: FileContentSearch.Results())
    }

    // Live: a real folder, a real search process, and a pending open that has to load the
    // file, switch the markdown to source and scroll to the line.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-files-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(
      at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let notes = (1...200).map { "Line \($0) of the notes" + ($0 % 50 == 0 ? " with a marker" : "") }
      .joined(separator: "\n")
    try? notes.write(to: dir.appendingPathComponent("docs/notes.md"), atomically: true, encoding: .utf8)
    try? "nothing to see\nexcept one marker\n".write(
      to: dir.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)

    r.model.openFileRequest = FileOpenRequest(cwd: dir.path, path: "docs/notes.md", line: 150)
    r.shot("files-live-jump-and-search", CGSize(width: 520, height: 560), settle: 2.0) {
      FilesPanel(cwd: dir.path, threadID: UUID(), previewQuery: "marker", searchMode: .contents)
    }
    r.model.openFileRequest = nil
    imagePreviews(in: dir, renderer: r)

    r.shot("settings-editor", CGSize(width: 520, height: 300), settle: 0.3) {
      Form {
        ExternalEditorSettingsSection()
      }
      .formStyle(.grouped)
    }
    let saved = r.model.config.externalEditor
    r.model.config.externalEditor = "/usr/bin/true --goto {path}:{line}"
    r.shot("settings-editor-command", CGSize(width: 520, height: 300), settle: 0.3) {
      Form {
        ExternalEditorSettingsSection()
      }
      .formStyle(.grouped)
    }
    r.model.config.externalEditor = "zed '{path}:{line}"
    r.shot("settings-editor-invalid", CGSize(width: 520, height: 300), settle: 0.3) {
      Form {
        ExternalEditorSettingsSection()
      }
      .formStyle(.grouped)
    }
    r.model.config.externalEditor = saved
  }

  private static func imagePreviews(in dir: URL, renderer: Snapshots.Renderer) {
    let checkout = dir.appendingPathComponent("docs")
    let project = Project(name: "Preview", path: checkout.path)
    let thread = ThreadInfo(projectID: project.id, agent: "codex", title: "Image previews", cwd: checkout.path)
    let model = Snapshots.scratchModel(in: dir)
    model.projects = [project]
    model.threads = [thread]
    model.selection = thread.id
    let shots = Snapshots.Renderer(dir: renderer.dir, model: model)
    let sample = NSImage(size: CGSize(width: 900, height: 450), flipped: false) { rect in
      NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: rect, angle: 25)
      return true
    }
    let inside = checkout.appendingPathComponent("Sample (1).PNG")
    let literal = checkout.appendingPathComponent("Sample%20(1).PNG")
    let outside = dir.appendingPathComponent("outside.jpeg")
    guard let tiff = sample.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]),
      let jpeg = rep.representation(using: .jpeg, properties: [:])
    else { preconditionFailure("Could not create sample images") }
    do {
      try png.write(to: inside)
      try png.write(to: literal)
      try jpeg.write(to: outside)
    } catch { preconditionFailure("Could not write sample images: \(error)") }

    let markdown = "📷 ![Sample](<Sample (1).PNG>), ![](../outside.jpeg), ../outside.jpeg, "
      + "[encoded](Sample%20(1).PNG), [percent](Sample%2520(1).PNG) and `Sample%20(1).PNG`"
    let map = FileReference.candidates(inMarkdown: markdown).reduce(into: [String: String]()) { map, raw in
      map[raw] = FileReference.existingPath(raw, cwd: checkout.path)?.absolutePath
    }
    let rewritten = FileLinkRewriter.apply(MarkdownParser.inline(markdown), map: map)
    let links = rewritten.runs.compactMap { $0.link.flatMap(FileLinkRewriter.absolutePath) }
    precondition(links == [inside.path, outside.path, outside.path, inside.path, literal.path, literal.path],
                 "Missing image links: \(links)")
    precondition(String(rewritten.characters).contains("outside.jpeg, ../outside.jpeg"))
    model.openFile(literal.path, in: thread.id)
    precondition(model.openFileRequest?.path == literal.lastPathComponent)

    for (name, link, expected) in [("files-image", links[0], inside.lastPathComponent),
                                   ("files-image-outside", links[1], outside.path)] {
      model.openFile(link, in: thread.id)
      precondition(model.openFileRequest?.path == expected && model.inspectorTab == .files && model.showDiff)
      shots.shot(name, CGSize(width: 520, height: 550), settle: 0.6) {
        FilesPanel(cwd: checkout.path, threadID: thread.id)
      }
      precondition(model.openFileRequest == nil)
    }
    print("PASS image references open in Files")
  }
}
