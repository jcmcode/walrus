import AppKit
import SwiftUI
import WalrusCore

@MainActor
enum ComposerSnapshots: SnapshotArea {
  private static func ch(_ id: String, _ name: String, _ d: String? = nil) -> SessionChoice {
    SessionChoice(id: id, name: name, detail: d)
  }

  private static func session(_ agent: String) -> ThreadSession {
    let thread = ThreadInfo(
      projectID: UUID(), agent: agent, title: "t", cwd: "/Users/dev/walrus", branch: "main")
    let spec = AgentSpec.defaults.first { $0.id == agent } ?? AgentSpec.defaults[0]
    let s = ThreadSession(thread: thread, spec: spec)
    s.contextUsed = 48_200
    s.contextSize = 200_000
    let onOff = [ch("off", "Off"), ch("on", "On")]
    switch agent {
    case "codex":
      s.models = [ch("gpt-5.5", "GPT-5.5")]
      s.currentModel = "gpt-5.5"
      s.modes = [
        ch("workspace-write", "Ask for approval"), ch("agent", "Approve for me"),
        ch("agent-full-access", "Full Access"), ch("read-only", "Read Only"),
      ]
      s.currentMode = "agent"
      s.settings = [
        SessionSetting(
          id: "reasoning_effort", name: "Reasoning Effort", current: "medium",
          choices: [ch("low", "Low"), ch("medium", "Medium"), ch("high", "High")],
          category: "thought_level"),
        SessionSetting(id: "fast-mode", name: "Fast", current: "off", choices: onOff, category: "speed"),
        SessionSetting(
          id: "collaboration_mode", name: "Collaboration Mode", current: "default",
          choices: [ch("default", "Default", "Normal coding"), ch("plan", "Plan", "Plan before editing")]),
      ]
    case "agy":
      s.models = [ch("gemini", "Gemini 3 Pro")]
      s.currentModel = "gemini"
      s.modes = [ch("default", "Default"), ch("plan", "Plan")]
      s.currentMode = "default"
      s.settings = [
        SessionSetting(
          id: "thought_level", name: "Thought Level", current: "high",
          choices: [ch("low", "Low"), ch("high", "High")], category: "thought_level")
      ]
    default:
      s.models = [ch("opus", "Opus 4.7")]
      s.currentModel = "opus"
      s.modes = [
        ch("default", "Manual", "Ask before each edit"), ch("acceptEdits", "Accept Edits"),
        ch("auto", "Auto"), ch("plan", "Plan"), ch("bypassPermissions", "Bypass"),
      ]
      s.currentMode = "acceptEdits"
      s.settings = [
        SessionSetting(
          id: "effort", name: "Effort", current: "default",
          choices: [ch("default", "Default", "Model default"), ch("low", "Low"), ch("max", "Max")],
          category: "thought_level", detail: "How much the model thinks"),
        SessionSetting(id: "fast", name: "Fast", current: "on", choices: onOff, category: "speed"),
        SessionSetting(
          id: "ultracode", name: "Ultracode", current: "off", choices: onOff, category: "model_config"),
        SessionSetting(
          id: "agent", name: "Agent", current: "default",
          choices: [ch("default", "Default"), ch("explorer", "Explorer")]),
      ]
    }
    return s
  }

  /// A generated gradient PNG standing in for a pasted screenshot (no personal data).
  private static func sampleImage(_ name: String, _ a: NSColor, _ b: NSColor) -> String {
    let path = NSTemporaryDirectory() + "walrus-snap-\(name).png"
    let img = NSImage(size: NSSize(width: 320, height: 200), flipped: false) { rect in
      NSGradient(starting: a, ending: b)?.draw(in: rect, angle: 35)
      return true
    }
    if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:])
    {
      try? png.write(to: URL(fileURLWithPath: path))
    }
    return path
  }

  /// A real file for the tray's file chip: a chip whose file is missing renders as unavailable.
  private static func sampleFile(_ name: String) -> String {
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("walrus-snap-files")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = (dir as NSString).appendingPathComponent(name)
    try? Data("// swift-tools-version: 6.2\n".utf8).write(to: URL(fileURLWithPath: path))
    return path
  }

  static func render(_ r: Snapshots.Renderer) {
    let s = session("claude")
    let atts = [
      PromptBuilder.attachment(path: sampleImage("a", .systemTeal, .systemIndigo)),
      PromptBuilder.attachment(path: sampleImage("b", .systemOrange, .systemPink)),
      Attachment(kind: .file, path: sampleFile("Package.swift")),
    ]
    r.model.draftAttachments[s.thread.id] = atts
    r.model.drafts[s.thread.id] = "The sidebar overlaps the header at narrow widths.\nScreenshots attached."
    /// The composer at the foot of its pane.
    func composer(_ s: ThreadSession) -> some View {
      VStack {
        Spacer(minLength: 0)
        ComposerView(session: s)
      }
      .background(Theme.bg)
    }
    r.shot("composer-attachments", CGSize(width: 800, height: 200), settle: 0.6) { composer(s) }
    // More files than fit: they scroll inside the box instead of spilling over the pane.
    r.model.draftAttachments[s.thread.id] = (1...12).map {
      Attachment(kind: .file, path: sampleFile("\($0)-a-rather-long-file-name.md"))
    }
    r.shot("composer-attachments-many", CGSize(width: 1100, height: 200), settle: 0.6) {
      composer(s).frame(width: 700).frame(maxWidth: .infinity).background(Theme.bg)
    }
    r.model.draftAttachments[s.thread.id] = atts
    r.model.drafts[s.thread.id] = nil
    r.shot("composer-drop-overlay", CGSize(width: 800, height: 320), settle: 0.3) {
      VStack {
        Spacer(minLength: 0)
        ComposerView(session: s, dropTargeted: .constant(true))
      }
      .attachmentDropZone(composerTargeted: true) { _ in }
      .background(Theme.bg)
    }
    r.shot("user-bubble-attachments", CGSize(width: 700, height: 380), settle: 0.6) {
      VStack {
        ChatItemView(item: ChatItem(kind: .user, text: "Why is this layout broken?", attachments: Array(atts.prefix(2))))
        ChatItemView(item: ChatItem(kind: .user, text: "", attachments: [atts[0]]))
      }
      .padding()
    }
    r.shot("user-bubble-actions", CGSize(width: 700, height: 110), settle: 0.3, hoverAt: CGPoint(x: 600, y: 40)) {
      ChatItemView(item: ChatItem(kind: .user, text: "Why is this layout broken?"), onReuse: { _, _ in })
        .padding()
    }
    r.model.draftAttachments[s.thread.id] = nil

    let refused = session("claude")
    r.model.restoreDraft(refused.thread.id, [ReturnedPrompt(text: "Run the tests again.")])
    refused.submissionNotice = ThreadSession.transcriptSaveRefusal
    r.shot("composer-transcript-refusal", CGSize(width: 380, height: 170)) {
      ComposerView(session: refused)
    }

    for agent in ["claude", "codex", "agy"] {
      let s = session(agent)
      for w in [800.0, 380.0, 340.0] {
        r.shot("composer-\(agent)-\(Int(w))", CGSize(width: w, height: 110)) { composer(s) }
      }
    }
    let slash = session("claude")
    slash.commands = (1...20).map { SessionChoice(id: "c\($0)", name: "command-\($0)", detail: "Does thing \($0)") }
    r.model.drafts[slash.thread.id] = "/"
    r.shot("composer-slash", CGSize(width: 700, height: 380)) {
      composer(slash).task { r.model.focusComposer(slash.thread.id) }
    }
    r.model.drafts[slash.thread.id] = nil
    ApprovalKeyChecks.run(r)
    checkNewFiles()
    ComposerKeyChecks.run(r, session: session("claude"))
    FileDropChecks.run(r)
  }

  /// A file an agent makes after the first `@` is offered by a later one.
  private static func checkNewFiles() {
    let dir = Snapshots.tempDirectory("new-files")
    let model = Snapshots.scratchModel(in: Snapshots.tempDirectory("new-files-state"))
    let project = Project(name: "Files", path: dir.path)
    let thread = ThreadInfo(projectID: project.id, agent: "check", title: "files", cwd: dir.path)
    model.stage([project], [thread])
    func write(_ name: String) { try? Data().write(to: dir.appendingPathComponent(name)) }
    write("First.swift")
    let s = model.session(for: thread, cachedItems: [])
    let (window, host) = Snapshots.mount(ComposerView(session: s), model, size: CGSize(width: 600, height: 300))
    defer { window.discard() }
    Snapshots.spin(0.2)
    guard let editor = host.firstDescendant(of: ComposerNSTextView.self) else {
      return Snapshots.check(false, "composer: an editor for the new files check")
    }
    func complete(_ text: String) -> String {
      editor.selectAll(nil)
      editor.insertText(text, replacementRange: editor.selectedRange())
      Snapshots.spin(0.8)
      if let tab = Snapshots.keyDown(code: 48, in: window) { editor.keyDown(with: tab) }
      Snapshots.spin(0.3)
      return editor.string
    }
    Snapshots.check(complete("@Fir") == "@First.swift ", "composer: @ finds a file")
    write("Second.swift")
    Snapshots.spin(5)  // a list just made is reused
    Snapshots.check(complete("@Sec") == "@Second.swift ", "composer: @ finds a file made since")
  }
}
