import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Drops files and folders from another app onto a mounted chat and a mounted new chat (part of
/// `WALRUS_SNAPSHOT_ONLY=Composer`), through whichever view AppKit would pick under the pointer
/// (`PaneDragChecks.destination`): anywhere on either page takes them, files land in the tray
/// and folders in the text. Prints `file drop: ok` or one `FAIL` line per problem. Runs in
/// hidden windows; the user's pointer and focus are never touched.
@MainActor
enum FileDropChecks {
  static func run(_ r: Snapshots.Renderer) {
    let failures = CheckFailures(), expect = failures.expect

    let tmp = Snapshots.tempDirectory("drop")
    let checkout = tmp.appendingPathComponent("checkout")
    let folder = checkout.appendingPathComponent("Sources")
    // Only text files: a dropped image would be copied into the user's attachments folder.
    let files = ["a.txt", "b.txt"].map { checkout.appendingPathComponent($0) }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for file in files { try? Data("hi".utf8).write(to: file) }

    let m = Snapshots.scratchModel(in: tmp)
    let project = Project(name: "Sample", path: checkout.path)
    let thread = ThreadInfo(projectID: project.id, agent: "claude", title: "Chat", cwd: checkout.path, branch: "main")
    m.stage([project], [thread], select: false)
    let session = m.session(for: thread)

    let size = CGSize(width: 800, height: 600)
    let pasteboard = NSPasteboard(name: .init("walrus-file-drop-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }

    /// Drops `urls` at `y` from the top of `window`, and says whether the drop was taken.
    func drop(_ urls: [URL], at y: CGFloat, in window: NSWindow, _ what: String) {
      pasteboard.clearContents()
      pasteboard.writeObjects(urls.map { $0 as NSURL })
      let point = NSPoint(x: size.width / 2, y: size.height - y)
      guard let target = PaneDragChecks.destination(at: point, in: window, types: pasteboard.types ?? []) else {
        return expect(false, "\(what): nothing under the pointer takes files")
      }
      let info = PaneDragChecks.FakeDrag(window: window, location: point, pasteboard: pasteboard, source: nil)
      let operation = info.offer(to: target)
      guard operation == .copy else {
        if !operation.isEmpty { target.draggingExited(info) }
        return expect(false, "\(what): \(type(of: target)) offered \(operation.rawValue), not a copy")
      }
      expect(info.drop(on: target), "\(what): drop not taken")
    }
    func mounted(_ content: some View, _ body: (NSWindow) -> Void) {
      Snapshots.mounted(content.frame(width: size.width, height: size.height), m, size: size, settle: 0.4, body)
    }

    mounted(ThreadView(session: session)) { window in
      @MainActor func tray() -> [String] { (m.draftAttachments[thread.id] ?? []).map(\.name) }
      drop(files + [folder], at: 120, in: window, "files and a folder onto the transcript")
      _ = Snapshots.wait(upTo: 3, step: 0.05) { tray().count == 2 && m.drafts[thread.id] != nil }
      expect(tray() == ["a.txt", "b.txt"], "the transcript drop attached \(tray())")
      expect(m.drafts[thread.id] == "@Sources/ ", "the transcript drop wrote \(m.drafts[thread.id] ?? "nothing")")

      m.setComposerAttachments(nil, for: thread.id)
      m.drafts[thread.id] = nil
      m.draftRestores[thread.id, default: 0] += 1
      Snapshots.spin(0.4)
      if let tv = window.contentView?.firstDescendant(of: ComposerNSTextView.self) {
        let y = size.height - tv.convert(NSPoint(x: tv.bounds.midX, y: tv.bounds.midY), to: nil).y
        drop([files[0], folder], at: y, in: window, "a file and a folder onto the text box")
        _ = Snapshots.wait(upTo: 3, step: 0.05) { tray().count == 1 && m.drafts[thread.id] != nil }
        expect(tray() == ["a.txt"], "the text box drop attached \(tray())")
        expect(m.drafts[thread.id] == "@Sources/ ", "the text box drop wrote \(m.drafts[thread.id] ?? "nothing")")
      } else {
        expect(false, "no text box in the chat")
      }
    }

    mounted(NewChatView(project: project, previewOffers: [], previewIsRepository: false)) { window in
      @MainActor func tray() -> [String] { (m.newChatAttachments[project.id] ?? []).map(\.name) }
      drop(files + [folder], at: 40, in: window, "files and a folder onto the top of a new chat")
      _ = Snapshots.wait(upTo: 3, step: 0.05) { tray().count == 2 && m.newChatDrafts[project.id] != nil }
      expect(tray() == ["a.txt", "b.txt"], "the new chat drop attached \(tray())")
      expect(m.newChatDrafts[project.id] == "@Sources/ ", "the new chat drop wrote \(m.newChatDrafts[project.id] ?? "nothing")")
    }

    // On a device the folder's path here is private, and could be another folder's there.
    let device = RemoteDevice(name: "Build box", destination: "dev@build.example.com")
    let copy = RemoteCopy(location: RemoteLocation(deviceID: device.id, path: "/home/dev/sample"))
    m.config.devices = [device]
    m.config.remoteDevicesEnabled = true
    m.editSidebar(in: project.id) { $0.setCopies([copy]) }
    let refusal = "Sources can't be sent to Build box. Only images and text files go with a message to another device."
    if let shared = m.projects.first, let anchor = try? RemoteAnchor.prepare(copy, in: tmp) {
      var away = ThreadInfo(projectID: project.id, agent: "claude", title: "Away", cwd: anchor, branch: "away")
      away.remotePath = "/home/dev/sample.worktrees/away"
      m.threads.append(away)
      let session = m.session(for: away, cachedItems: [])
      m.drafts[away.id] = "Look at "
      mounted(ThreadView(session: session)) { window in
        drop([files[0], folder], at: 120, in: window, "a file and a folder onto a device chat")
        _ = Snapshots.wait(upTo: 3, step: 0.05) { session.submissionNotice != nil }
        expect(m.draftAttachments[away.id]?.map(\.name) == ["a.txt"], "a device chat didn't attach the file")
        expect(m.drafts[away.id] == "Look at ", "a folder changed a device chat's draft: \(m.drafts[away.id] ?? "nothing")")
        expect(session.submissionNotice == refusal, "a device chat said \(session.submissionNotice ?? "nothing")")
      }
      m.newChatAttachments[project.id] = nil
      m.newChatDrafts[project.id] = "Look at "
      mounted(NewChatView(project: shared, previewOffers: [], previewIsRepository: true, previewCopy: copy.id)) { window in
        drop([files[0], folder], at: 40, in: window, "a file and a folder onto a new device chat")
        _ = Snapshots.wait(upTo: 3, step: 0.05) { m.newChatAttachments[project.id] != nil }
        Snapshots.spin(0.3)
        expect(m.newChatAttachments[project.id]?.map(\.name) == ["a.txt"], "a new device chat didn't attach the file")
        expect(m.newChatDrafts[project.id] == "Look at ", "a folder changed a new device chat's draft: \(m.newChatDrafts[project.id] ?? "nothing")")
        // The refusal is the view's own, so it is checked by eye.
        _ = try? window.contentView?.writePNG(to: r.dir.appendingPathComponent("device-folder-refused-new-chat.png"))
      }
      let shots = Snapshots.Renderer(dir: r.dir, model: m)
      shots.shot("device-folder-refused", CGSize(width: 700, height: 200)) { ComposerView(session: session) }
    } else {
      expect(false, "no copy on a device")
    }

    failures.report("file drop")
  }
}
