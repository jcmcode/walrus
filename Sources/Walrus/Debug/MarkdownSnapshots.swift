import AppKit
import SwiftUI
import WalrusCore

/// Code view with documents: beside one chat of a quartet, beside a
/// single session, a new document in Code and Split views, the changed-on-disk banner,
/// and the top bar button. Also checks the open → live reload → edit → save path and
/// exits non-zero if it breaks.
@MainActor
enum MarkdownSnapshots: SnapshotArea {
  static let plan = """
    # Plan: tidy the split layout

    The workspace keeps **one pane per thread**. This plan moves geometry into
    `WorkspaceGeometry` and leaves `WorkspaceView` drawing only.

    ## Steps

    1. Measure minimum sizes bottom-up
    2. Lay out frames top-down
       - clamp each divider to its children's minimums
       - round to whole points
    3. Render panes as siblings keyed by thread id

    - [x] Geometry tests
    - [ ] Snapshot every layout

    > Panes never remount when a divider moves, so composers keep their drafts.

    | Layout | Panes | Notes |
    | --- | --- | --- |
    | Pair | 2 | left / right |
    | Quartet | 4 | two columns |

    ```swift
    let layout = WorkspaceGeometry(root: root, viewport: size) { _ in .zero }
    ```
    """

  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-md-snap-\(UUID().uuidString)")
    let projectDir = tmp.appendingPathComponent("walrus")
    try? FileManager.default.createDirectory(at: projectDir.appendingPathComponent("docs"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let planURL = projectDir.appendingPathComponent("docs/plan.md")
    try? plan.write(to: planURL, atomically: true, encoding: .utf8)

    let project = Project(name: "walrus", path: projectDir.path)
    let specs: [(String, String)] = [
      ("claude", "Plan the split layout refactor"), ("codex", "Fix ACP reconnect race on wake"),
      ("agy", "Write release notes"), ("claude", "Audit file watchers"),
    ]
    let threads = specs.enumerated().map { i, spec in
      var t = ThreadInfo(projectID: project.id, agent: spec.0, title: spec.1, cwd: project.path, branch: "main")
      t.updated = Date().addingTimeInterval(TimeInterval(-60 * i))
      return t
    }

    func model(_ n: Int, build: (AppModel) -> Void) -> AppModel {
      let m = Snapshots.scratchModel(in: tmp, prefix: "\(n)-")
      m.projects = [project]
      m.threads = threads
      m.selection = threads[0].id
      for t in threads {
        let s = m.session(for: t)
        s.models = [SessionChoice(id: "default", name: "Default model")]
        s.currentModel = "default"
      }
      m.existingSession(threads[0].id)?.items = [
        ChatItem(id: "u1", kind: .user, text: "Write up a plan for the split layout refactor."),
        ChatItem(id: "a1", kind: .assistant, text: "I wrote the plan to `docs/plan.md`. It covers the geometry pass and the tests."),
      ]
      build(m)
      return m
    }

    func shot(_ name: String, _ m: AppModel, size: CGSize = CGSize(width: 1440, height: 860)) {
      Snapshots.Renderer(dir: r.dir, model: m).shot(name, size, settle: 0.5) {
        VStack(spacing: 0) {
          Theme.sidebar.frame(height: 40)  // toolbar stand-in
          Hairline()
          if let root = m.workspace.root {
            MarkdownDockHost(root: root) { WorkspaceView(root: root) }
          }
        }
      }
    }

    let a = threads[0].id, b = threads[1].id, c = threads[2].id, d = threads[3].id
    func quartet(_ m: AppModel) {
      m.placeThread(b, beside: a, edge: .trailing)
      m.placeThread(c, beside: a, edge: .bottom)
      m.placeThread(d, beside: b, edge: .bottom)
      m.selection = a
    }

    // An agent's plan, clicked in the top-left session of a quartet: on that session's left.
    shot("markdown-quartet", model(1) { m in
      quartet(m)
      m.openInCode("docs/plan.md", in: a)
    })
    // One session: the panel sits beside it.
    shot("markdown-single", model(2) { m in m.openInCode("docs/plan.md", in: a) })
    // A blank document from the top bar, in Code view with some text typed.
    shot("markdown-new-code", model(3) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.newMarkdown()
      m.markdownDock?.selected?.text = "# Release notes\n\n- **Faster** split layout\n- Fixed `reconnect` on wake\n\n> Draft\n"
    })
    // Split view with two tabs, the plan edited and changed on disk.
    shot("markdown-split", model(4) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.newMarkdown()
      m.openInCode("docs/plan.md", in: a)
      if let doc = m.markdownDock?.selected {
        doc.mode = .split
        doc.text += "\n## Follow-ups\n\n- Watch the divider drag\n"
      }
    })
    shot("markdown-expanded", model(5) { m in
      quartet(m)
      m.openInCode("docs/plan.md", in: a)
      m.markdownDock?.expanded = true
    })

    // Opening a `file.md:line` link switches to Code view, scrolls to the line and marks it.
    let longURL = projectDir.appendingPathComponent("docs/notes.md")
    let longText = (1...140).map { i in
      i % 20 == 1 ? "## Section \(i / 20 + 1)" : "Line \(i): implementation detail for the split layout."
    }.joined(separator: "\n") + "\n"
    try? longText.write(to: longURL, atomically: true, encoding: .utf8)
    shot("markdown-line", model(8) { m in
      m.openInCode("docs/notes.md:120", in: a)
    })

    // The Markdown mark at two sizes.
    Snapshots.Renderer(dir: r.dir, model: model(6) { _ in }).shot("markdown-button", CGSize(width: 160, height: 44)) {
      HStack(spacing: 6) {
        MarkdownGlyph().frame(width: 17, height: 10.5).foregroundStyle(Theme.textDim)
        MarkdownGlyph().frame(width: 40, height: 25).foregroundStyle(Theme.accent)
      }
      .padding(8)
    }

    do { try checkFlow(model(7) { _ in }, plan: planURL, threadID: a, projectDir: projectDir) } catch {
      Snapshots.fail("markdown flow: \(error)")
    }
    print("markdown flow ok")
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// Open from a chat link, follow an agent's rewrite, keep unsaved edits over a rewrite,
  /// save, and save a new document into the project.
  private static func checkFlow(_ m: AppModel, plan: URL, threadID: UUID, projectDir: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
    func spin(_ seconds: TimeInterval = 0.6, until done: () -> Bool = { false }) {
      Snapshots.wait(upTo: seconds, step: 0.03, until: done)
    }

    m.openInCode("docs/plan.md", in: threadID)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Failure(description: "no panel after click") }
    try expect(dock.isShown && dock.docs.count == 1, "panel shown with one tab")
    try expect(doc.text == Self.plan && !doc.isDirty && doc.mode == .preview, "plan loaded clean in preview")
    m.openInCode(plan.path, in: threadID)
    try expect(dock.docs.count == 1, "same file reuses its tab")

    // Clicking a `file.md:line` link opens at that line, switching out of Preview to Code;
    // re-clicking the same link mints a new jump id so it scrolls again; Split stays Split.
    m.openInCode("docs/plan.md:12", in: threadID)
    guard let firstJump = doc.lineJump else { throw Failure(description: "line jump set") }
    try expect(dock.docs.count == 1 && doc.mode == .edit && firstJump.line == 12, "preview switched to code at line 12")
    m.openInCode("docs/plan.md:12", in: threadID)
    try expect(doc.lineJump?.line == 12 && doc.lineJump?.id != firstJump.id, "re-clicking same link mints a fresh jump")
    doc.mode = .split
    m.openInCode("docs/plan.md:5", in: threadID)
    try expect(doc.mode == .split && doc.lineJump?.line == 5, "split stays split at line 5")
    m.openInCode("docs/plan.md", in: threadID)
    try expect(doc.lineJump == nil, "opening without a line clears the line jump")
    // An edit moves lines: the jump is dropped, so a recreated editor can't re-apply it.
    m.openInCode("docs/plan.md:12", in: threadID)
    let original = doc.text
    doc.text = "\n\n" + original
    try expect(doc.lineJump == nil, "an edit drops the line jump")
    doc.text = original
    // So does a later replacement of a clean document from disk.
    m.openInCode("docs/plan.md:3", in: threadID)
    doc.mode = .preview

    // An agent rewrites the file: a clean document follows it.
    spin(0.3)  // the watcher attaches on its own queue
    try "# Plan v2\n".write(to: plan, atomically: true, encoding: .utf8)
    spin(3) { doc.text == "# Plan v2\n" }
    try expect(doc.text == "# Plan v2\n" && !doc.isDirty, "clean document follows a rewrite")
    try expect(doc.lineJump == nil, "a replacement from disk drops the line jump")

    // Unsaved edits survive another rewrite; the banner offers the disk version.
    doc.text = "# Plan v2\n\nMine.\n"
    try "# Plan v3\n".write(to: plan, atomically: true, encoding: .utf8)
    spin(3) { doc.changedOnDisk }
    try expect(doc.changedOnDisk && doc.text == "# Plan v2\n\nMine.\n", "edits kept, change flagged")
    try expect(doc.write(), "save succeeds")
    try expect(try String(contentsOf: plan, encoding: .utf8) == "# Plan v2\n\nMine.\n", "save wrote the file")
    try expect(!doc.isDirty && !doc.changedOnDisk, "clean after save")
    spin(0.5)
    try expect(doc.text == "# Plan v2\n\nMine.\n" && !doc.changedOnDisk, "own save isn't a disk change")

    // A new document: dirty once typed in, saved into the project folder.
    m.newMarkdown()
    guard let fresh = dock.selected, fresh.isUntitled else { throw Failure(description: "new document") }
    try expect(fresh.defaultDirectory?.standardizedFileURL == projectDir.standardizedFileURL, "defaults to the project")
    try expect(!fresh.isDirty && fresh.mode == .edit, "blank and in Code view")
    fresh.text = "# Release notes\n"
    try expect(fresh.isDirty && fresh.suggestedFileName == "Release notes.md", "named after its heading")
    let dest = projectDir.appendingPathComponent(fresh.suggestedFileName)
    try expect(fresh.write(to: dest) && !fresh.isUntitled && fresh.title == "Release notes.md", "saved as a file")
    try expect(try String(contentsOf: dest, encoding: .utf8) == "# Release notes\n", "new file on disk")

    // Saving a clean document writes nothing, so it can't revert an agent's newer version.
    try "# Agent v4\n".write(to: plan, atomically: true, encoding: .utf8)
    var saved = false
    MarkdownPanelActions.save(doc, in: nil) { saved = $0 }
    try expect(saved && (try String(contentsOf: plan, encoding: .utf8)) == "# Agent v4\n", "clean save is a no-op")
    spin(3) { doc.text == "# Agent v4\n" }
    // Edits over a version written since: a conflict until the user keeps theirs.
    doc.text = "# Mine again\n"
    try "# Agent v5\n".write(to: plan, atomically: true, encoding: .utf8)
    try expect(doc.diskConflict(), "newer disk version is a conflict")
    doc.keepMine()
    var asyncConflict: Bool?
    Task { @MainActor in asyncConflict = await doc.diskConflictAsync() }
    spin(3) { asyncConflict != nil }
    try expect(asyncConflict == false, "kept edits save without asking")
    try expect(!doc.diskConflict(), "kept edits save without asking (blocking check)")
    try expect(doc.write(), "save after keeping mine")

    // A link clicked before the agent wrote the file: it shows up once written.
    let later = projectDir.appendingPathComponent("docs/later.md")
    m.openPanelDocument(later.path, line: 2)
    guard let pending = dock.selected, pending.url == later.standardizedFileURL else { throw Failure(description: "missing file tab") }
    try expect(pending.missing && pending.loadError != nil && !pending.canSave, "missing file can't be saved over")
    try expect(!pending.write(), "write refused before load")
    try "# Later\n\nSecond.\n".write(to: later, atomically: true, encoding: .utf8)
    pending.recheckMissing()
    spin(3) { pending.text == "# Later\n\nSecond.\n" }
    try expect(pending.text == "# Later\n\nSecond.\n" && pending.loadError == nil && !pending.missing, "missing file loads once written")
    try expect(pending.lineJump?.line == 2, "a jump waiting for the file survives its load")
    spin(0.3)
    try "# Later v2\n".write(to: later, atomically: true, encoding: .utf8)
    spin(3) { pending.text == "# Later v2\n" }
    try expect(pending.text == "# Later v2\n", "watching resumes after a missing file appears")
    try expect(pending.lineJump == nil, "the next replacement drops it")

    // One file through a symlinked path shares its tab.
    let link = projectDir.appendingPathComponent("plan-link.md")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: plan)
    let tabs = dock.docs.count
    m.openPanelDocument(link.path)
    try expect(dock.docs.count == tabs && dock.selected === doc, "symlink reuses the tab")
    m.closeMarkdown(pending, in: dock)

    // Closing tabs: clean ones close at once, and the last one leaves Code view as it was.
    m.closeMarkdown(fresh, in: dock)
    m.closeMarkdown(doc, in: dock)
    try expect(dock.docs.isEmpty && dock.selected == nil && m.showingCode, "still in Code with its last tab closed")

    // With nothing open Code view lists the files to pick from; the toggle goes back again.
    m.toggleMarkdownPanel()
    try expect(!m.showingCode, "the toggle goes back to the agents")
    m.toggleMarkdownPanel()
    try expect(dock.isShown && dock.docs.isEmpty && m.filesShown, "code view offers the files")
    m.newMarkdown()
    try expect(dock.isShown && dock.selected?.isUntitled == true, "a new document")
    m.toggleMarkdownPanel()
    try expect(!dock.isShown && dock.docs.count == 1, "toggle hides, keeping the document")
  }
}
