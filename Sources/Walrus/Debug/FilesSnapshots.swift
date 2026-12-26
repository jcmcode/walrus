import IOSurface
import PDFKit
import SwiftUI
import WalrusCore

/// Snapshots of the Files panel's Contents search and pictures, plus the external editor setting.
/// Rendered with the Viewer area (`WALRUS_SNAPSHOT_ONLY=Viewer`).
@MainActor
enum FilesSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let files = ["Sources/App/Pipeline.swift", "Sources/App/Main.swift", "docs/plan.md", "README.md"]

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
        previewQuery: "compute", previewHits: hits)
    }
    r.shot("files-content-search-narrow", CGSize(width: 320, height: 300), settle: 0.3) {
      FilesPanel(
        cwd: "/tmp/walrus-demo", threadID: UUID(), previewFiles: files,
        previewQuery: "nothing here", previewHits: FileContentSearch.Results())
    }

    // Live: a real folder and a real search process.
    let tmp = Snapshots.tempDirectory("files")
    let dir = tmp.appendingPathComponent("Notes")
    try? FileManager.default.createDirectory(
      at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
    let notes = (1...200).map { "Line \($0) of the notes" + ($0 % 50 == 0 ? " with a marker" : "") }
      .joined(separator: "\n")
    try? notes.write(to: dir.appendingPathComponent("docs/notes.md"), atomically: true, encoding: .utf8)
    try? "nothing to see\nexcept one marker\n".write(
      to: dir.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)
    r.shot("files-live-search", CGSize(width: 520, height: 360), settle: 2.0) {
      FilesPanel(cwd: dir.path, threadID: UUID(), previewQuery: "marker", searchMode: .contents)
    }
    checkoutMemory(in: dir, renderer: r)
    viewers(in: dir, renderer: r)

    func editorSettings(_ name: String) {
      r.shot(name, CGSize(width: 520, height: 300), settle: 0.3) {
        SettingsPage { EditorSetting() }
      }
    }
    editorSettings("settings-editor")
    let saved = r.model.config.externalEditor
    r.model.config.externalEditor = "/usr/bin/true --goto {path}:{line}"
    editorSettings("settings-editor-command")
    r.model.config.externalEditor = "zed '{path}:{line}"
    editorSettings("settings-editor-invalid")
    r.model.config.externalEditor = saved
  }

  private static func checkoutMemory(in dir: URL, renderer: Snapshots.Renderer) {
    let model = Snapshots.scratchModel(in: dir.deletingLastPathComponent())
    let project = Project(name: "Notes", path: dir.path)
    let main = ThreadInfo(projectID: project.id, agent: "codex", title: "Review notes", cwd: dir.path, branch: "main")
    let work = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Update docs", cwd: dir.appendingPathComponent("docs").path,
      branch: "docs/reorganize-notes", isWorktree: true)
    model.stage([project], [main, work])
    model.session(for: main, cachedItems: []).status = .needsInput
    model.showFiles()
    // Listed before drawing: on a busy machine git takes longer than the shot waits.
    Task { await model.freshenFileIndex(for: main.cwd) }
    precondition(Snapshots.wait(upTo: 15, step: 0.05) { model.fileIndex[main.cwd] != nil })
    let shots = Snapshots.Renderer(dir: renderer.dir, model: model)
    let size = CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 480)
    shots.shot("files-column", size, settle: 0.6) { SidebarView() }
    let state = model.filePanelState(for: main.cwd)
    precondition(state.expandedDirs.contains("docs"))
    state.expandedDirs.removeAll()
    state.query = "marker"
    state.searchMode = .contents
    model.toggleFiles()
    model.selection = work.id
    model.showFiles()
    shots.shot("files-worktree", size, settle: 0.6) { SidebarView() }
    let other = model.filePanelState(for: work.cwd)
    precondition(model.workPlace?.cwd == work.cwd && other.query.isEmpty && other.searchMode == .names)
    model.selection = main.id
    shots.shot("files-restored", size, settle: 1.0) { SidebarView() }
    let restored = model.filePanelState(for: main.cwd)
    precondition(restored.query == "marker" && restored.searchMode == .contents && restored.expandedDirs.isEmpty)
    print("PASS Files remembers search and collapsed folders per checkout")
    model.store.flush()
  }

  /// PDFKit paints pages into surfaces that no snapshot or layer copy includes, so a page looks
  /// blank in the PNG: look for ink in the surfaces themselves.
  private static func drawsText(_ view: PageView) -> Bool {
    let container = NSView()
    let window = Snapshots.hiddenWindow(container, size: CGSize(width: 480, height: 600))
    defer { window.close() }
    view.removeFromSuperview()
    view.frame = container.bounds
    container.addSubview(view)
    func hasInk(_ layer: CALayer) -> Bool {
      if let surface = layer.contents as? IOSurface, surface.bytesPerElement == 4 {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        var dark = 0
        for y in 0..<surface.height {
          for x in 0..<surface.width where bytes[y * surface.bytesPerRow + x * 4 + 1] < 60 { dark += 1 }
        }
        if dark > 100 { return true }
      }
      return layer.sublayers?.contains(where: hasInk) ?? false
    }
    return Snapshots.wait(upTo: 5, step: 0.1) { view.layer.map(hasInk) ?? false }
  }

  /// Pictures, PDFs and SVGs open as tabs of the editor, from a chat's links and the tree alike.
  private static func viewers(in dir: URL, renderer: Snapshots.Renderer) {
    let checkout = dir.appendingPathComponent("docs")
    let project = Project(name: "Preview", path: checkout.path)
    let thread = ThreadInfo(projectID: project.id, agent: "codex", title: "Image previews", cwd: checkout.path)
    let model = Snapshots.scratchModel(in: dir)
    model.stage([project], [thread])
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
    for (name, link) in [("files-literal", literal), ("files-image", inside), ("files-image-outside", outside)] {
      model.openInCode(link.path, in: thread.id)
      precondition(model.showingCode && model.markdownDock?.selected?.url?.path == link.standardizedFileURL.path, name)
    }
    guard let dock = model.markdownDock else { preconditionFailure("No editor") }
    let size = CGSize(width: 1200, height: 720)
    func open(_ url: URL) -> MarkdownDocument {
      model.openInCode(url.path, in: thread.id)
      guard let doc = dock.selected else { preconditionFailure("\(url.lastPathComponent) didn't open") }
      precondition(Snapshots.wait(upTo: 5, step: 0.03) { doc.shownViewer != nil || doc.loadError != nil })
      return doc
    }
    let picture = open(inside)
    precondition(dock.docs.count == 3, "opened again, it has one tab")
    precondition(picture.isMedia && !picture.canSave && !picture.isDirty && picture.shownViewer != nil && picture.loadError == nil)
    precondition(!dock.isProse, "it gets the room code does")
    model.sideTool = .files
    model.showColumn()
    shots.shot("files-image", size, settle: 0.6) { RootView(git: ChromeGitMonitor()) }
    guard let viewer = picture.shownViewer, let scroll = viewer.view as? PictureScrollView else { preconditionFailure("No viewer") }
    precondition(viewer.fits && scroll.magnification < 1, "a large picture is shown whole: \(scroll.magnification)")
    viewer.zoom(.actual)
    precondition(!viewer.fits && viewer.scale == 1)
    shots.shot("files-image-zoomed", size, settle: 0.4) { RootView(git: ChromeGitMonitor()) }
    precondition(scroll.magnification == 1, "a zoom outlives a layout and a remount: \(scroll.magnification)")

    // Rewritten by an agent, half written, gone and back.
    func becomes(_ what: String, _ done: () -> Bool) { precondition(Snapshots.wait(upTo: 8, step: 0.05, until: done), what) }
    try? Data("half".utf8).write(to: inside)
    becomes("an unreadable picture says so") { picture.loadError != nil && !picture.missing }
    try? jpeg.write(to: inside, options: .atomic)
    becomes("it recovers") { picture.loadError == nil && picture.shownViewer != nil }
    precondition(!viewer.fits, "in the same place")

    let report = checkout.appendingPathComponent("Report.pdf")
    func writeReport(pages: Int) {
      var box = CGRect(x: 0, y: 0, width: 612, height: 792)
      let context = CGContext(report as CFURL, mediaBox: &box, nil)!
      for page in 1...pages {
        context.beginPDFPage(nil)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        ("Report, page \(page)" as NSString).draw(at: CGPoint(x: 72, y: 690), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
        NSGraphicsContext.current = nil
        context.endPDFPage()
      }
      context.closePDF()
    }
    writeReport(pages: 5)
    let doc = open(report)
    shots.shot("files-pdf", size, settle: 0.8) { RootView(git: ChromeGitMonitor()) }
    guard let pages = doc.shownViewer, let view = pages.view as? PageView else { preconditionFailure("No PDF viewer") }
    precondition(pages.pages == 5 && doc.loadError == nil)
    precondition(drawsText(view), "the page is painted")
    if let third = view.document?.page(at: 2) { view.go(to: third) }
    becomes("the toolbar follows the page: \(pages.page)") { pages.page == 3 }
    writeReport(pages: 6)
    becomes("a rebuilt PDF is shown on the page being read: \(pages.page) of \(pages.pages)") { pages.pages == 6 && pages.page == 3 }

    let logo = checkout.appendingPathComponent("logo.svg")
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"240\" height=\"160\"><circle cx=\"120\" cy=\"80\" r=\"70\" fill=\"teal\"/></svg>\n"
    try? svg.write(to: logo, atomically: true, encoding: .utf8)
    let drawing = open(logo)
    precondition(drawing.mode == .preview && drawing.isCode && !drawing.showsCodeEditor)
    shots.shot("files-svg", size, settle: 0.6) { RootView(git: ChromeGitMonitor()) }
    drawing.mode = drawing.nextMode
    precondition(drawing.mode == .edit && drawing.showsCodeEditor)
    shots.shot("files-svg-code", size, settle: 0.6) { RootView(git: ChromeGitMonitor()) }
    drawing.text = "<svg"
    drawing.mode = .preview
    shots.shot("files-svg-broken", size, settle: 0.6) { RootView(git: ChromeGitMonitor()) }
    precondition(drawing.shownViewer == nil, "an SVG that can't be drawn has no viewer to zoom or type into")
    drawing.text = svg
    shots.shot("files-svg-mended", size, settle: 0.6) { RootView(git: ChromeGitMonitor()) }
    precondition(drawing.shownViewer != nil, "mended, it does")
    for doc in dock.docs { doc.close() }
    print("PASS pictures, PDFs and SVGs open in the editor")
  }
}

extension FilesSnapshots {
  /// Offscreen bitmaps don't include a separate popover window. Mount its real contents
  /// over the Files button, using the same checkout and live Git reads.
  static func checkoutLayouts(_ r: Snapshots.Renderer, _ m: AppModel, project: Project, chats: [ThreadInfo]) {
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    let git = ChromeGitMonitor()
    func preview(_ cwd: String) {
      git.preview(cwd: cwd, summary: Git.statusRaw(cwd).map { GitSyncSummary(Git.parseStatus($0)) }, pr: nil)
    }
    let repo = project.path
    preview(repo)
    m.hideMarkdownPanel()
    m.showFiles()
    let state = m.filePanelState(for: repo)
    precondition(m.showingCode && m.filesShown)
    for width in [1440, 1000] {
      shots.shot("layout-code-files-\(width)", CGSize(width: width, height: width == 1440 ? 860 : 640), settle: 0.8) {
        RootView(git: git)
      }
    }
    m.windowWidth = 0  // not the narrow window just drawn
    m.peek = nil
    m.hideMarkdownPanel()
    precondition(!m.filesShown && m.filePanelState(for: repo) === state)
    m.showFiles()
    precondition(m.filesShown && m.filePanelState(for: repo) === state)
    print("PASS Files keeps its state between the views")
    m.hideMarkdownPanel()  // picking a checkout from Agents opens Code with the open file as it is
    let other = repo + ".worktrees/layout"
    func run(_ args: [String]) { precondition(Shell.run(["git", "-C", repo] + args).ok) }
    run(["worktree", "add", "-qb", "feature/layout", other])
    run(["branch", "fix/sidebar-sizing"])
    run(["branch", "docs/setup"])
    run(["update-ref", "refs/remotes/origin/release", "HEAD"])
    try? "Only here".write(toFile: other + "/Other.swift", atomically: true, encoding: .utf8)
    m.chooseCheckout(other)
    guard let dock = m.markdownDock, let original = dock.selected else { preconditionFailure() }
    precondition(m.showingCode && m.workPlace?.cwd == other && m.workPlace?.thread == nil)
    m.chooseCheckout(repo)
    precondition(dock.checkout == nil)
    original.caret.lines = 3...3
    original.text += "// unsaved\n"
    let count = dock.docs.count
    m.chooseCheckout(other)
    precondition(dock.docs.count == count + 1 && original.isDirty && dock.selected?.lineJump?.line == 3)
    precondition(m.checkoutDocuments(repo).contains(where: \.isDirty) && !m.checkoutDocuments(other).contains(where: \.isDirty))
    m.openChanges()
    precondition(m.changesShown && m.changesThread(in: dock)?.cwd == other && m.changesThread(in: dock)?.thread == nil)
    precondition(git.summary(in: m.workPlace?.cwd) == nil)
    preview(other)
    precondition(git.summary(in: m.workPlace?.cwd)?.branch == "feature/layout")
    m.toggleChanges()
    m.existingSession(chats[1].id)?.status = .working
    shots.shot("layout-code-switcher", CGSize(width: 1440, height: 860), settle: 1.4) {
      RootView(git: git).overlay(alignment: .topTrailing) {
        CheckoutSwitcher(cwd: other)
          .clipShape(RoundedRectangle(cornerRadius: 12))
          .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.borderStrong))
          .shadow(radius: 14).offset(x: -(Theme.railWidth + 12), y: 90)
      }
    }
    let files = m.paletteFiles("Other")
    precondition(files?.cwd == other && files?.paths.contains("Other.swift") == true)
    print("PASS Code pin agrees across Files, Changes, palette and status with no chat, preserves tabs and line")
    var child = ThreadInfo(projectID: project.id, agent: "codex", title: "Audit subagent", cwd: other + "/Sources")
    child.parentThreadID = chats[0].id
    m.threads.append(child)
    let session = m.session(for: child, cachedItems: [])
    session.status = .working
    func reason() -> String? { m.branchBlocker(other, users: m.checkoutUsers(other)) }
    precondition(reason()?.contains(child.title) == true)
    session.status = .idle
    precondition(reason() == nil)
    session.stageForSnapshot(queued: ["follow up"])
    precondition(reason()?.contains(child.title) == true)
    m.switchingCheckout = other
    precondition(m.isSwitchingCheckout(child.cwd) && !m.isSwitchingCheckout(repo))
    shots.shot("layout-changing-checkout", CGSize(width: 1000, height: 640), settle: 0.5) {
      RootView(git: git)
    }
    let delayed = m.startThread(in: project, agent: "codex", cwd: child.cwd, firstMessage: "keep me", select: false)
    precondition(m.drafts[delayed.id] == "keep me" && m.existingSession(delayed.id) == nil)
    let delayedSession = m.session(for: delayed, cachedItems: [])
    delayedSession.send("also keep")
    precondition(delayedSession.items.isEmpty && m.drafts[delayed.id] == "also keep\n\nkeep me")
    m.switchingCheckout = nil
    precondition(session.queued == ["follow up"])
    session.cancel()
    precondition(reason() == nil)
    print("PASS checkout switch protects queued prompts, new threads and direct sends in subfolders")
    var second = Project(name: "Subfolder", path: child.cwd)
    let fork = ThreadInfo(projectID: second.id, agent: "codex", cwd: child.cwd, branch: "fork-topic")
    m.projects.append(second)
    m.threads.append(fork)
    precondition(!m.shouldWithholdSetup(from: other, currentBranch: "feature/layout"))
    second.worktreeSetup = WorktreeSetup(withheld: [fork.id])
    m.projects[m.projects.count - 1] = second
    precondition(m.shouldWithholdSetup(from: other, currentBranch: "feature/layout"))
    precondition(!m.shouldWithholdSetup(from: repo, currentBranch: "main"))
    precondition(m.shouldWithholdSetup(from: repo, currentBranch: "fork-topic"))
    precondition(m.shouldWithholdSetup(from: repo, currentBranch: "main", targetBranch: "fork-topic"))
    print("PASS setup withholding follows checkout across projects and current and target branches after confirmation")
    m.worktreeWork.insert(child.id)
    precondition(reason() != nil)
    m.worktreeWork.remove(child.id)
    let owner = ThreadInfo(projectID: project.id, agent: "codex", title: "Layout", cwd: other,
                           branch: "feature/layout", isWorktree: true)
    m.threads.append(owner)
    precondition(reason()?.contains(owner.title) == true, "Unprotected worktree: \(String(describing: reason()))")
    precondition(m.workPlace?.thread == owner.id, "Wrong chat in \(String(describing: m.workPlace))")
    m.selection = chats[1].id
    precondition(dock.checkout == nil && m.workPlace?.cwd == repo)
    print("PASS checkout guards for subagents, removal, branch ownership and unsaved documents, chat selection resumes following")
  }
}
