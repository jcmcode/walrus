import SwiftUI
import WalrusCore

@MainActor
enum IslandSnapshots: SnapshotArea {
  /// Where `island` sits on a 1440 by 900 screen, with or without a camera notch.
  static func previewLayout(_ island: ActivityIslandController, notch: Bool) -> IslandLayout {
    IslandLayout(screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
      visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 868), safeTop: notch ? 32 : 0,
      left: notch ? CGRect(x: 0, y: 868, width: 640, height: 32) : nil,
      right: notch ? CGRect(x: 800, y: 868, width: 640, height: 32) : nil,
      activity: island.activity, expanded: island.expanded, composing: island.replyTo != nil)
  }

  static func render(_ r: Snapshots.Renderer) {
    let dir = Snapshots.tempDirectory("island")
    let model = Snapshots.scratchModel(in: dir)
    // Seed the demo agents without reapplying appearance or accent to the snapshot process.
    model.config.agents = AgentSpec.defaults
    model.config.island = IslandConfig(enabled: true)
    let studio = Project(name: "Studio", path: "/tmp/studio")
    let toolkit = Project(name: "Toolkit", path: "/tmp/toolkit")
    let working = ThreadInfo(projectID: studio.id, agent: "cursor", title: "Build the command palette", cwd: studio.path)
    let waiting = ThreadInfo(projectID: toolkit.id, agent: "claude", title: "Update the fixtures", cwd: toolkit.path)
    let finished = ThreadInfo(projectID: studio.id, agent: "codex", title: "Fix tab switching", cwd: studio.path)
    model.projects = [studio, toolkit]
    model.threads = [working, waiting, finished]

    let workingSession = model.session(for: working, cachedItems: [
      ChatItem(kind: .tool, tool: ToolInfo(
        id: "t1",
        title: "Editing CommandPalette.swift",
        kind: "edit",
        status: "in_progress"
      ))
    ])
    workingSession.status = .working

    let paused = model.session(for: waiting, cachedItems: [])
    paused.status = .needsInput
    paused.permission = PermissionPrompt(
      id: "perm-1",
      tool: ToolInfo(
        id: "t2", title: "Run the fixture tests", kind: "execute", status: "pending",
        rawInput: #"{"command":"swift test --filter fixtures 2>&1 | tee /tmp/studio/fixtures.log && rm -rf .build/fixtures"}"#),
      options: [
        PermissionOption(id: "allow", name: "Allow once", kind: "allow_once"),
        PermissionOption(id: "always", name: "Allow always", kind: "allow_always"),
        PermissionOption(id: "deny", name: "Deny", kind: "reject_once"),
      ]
    )

    let finishedSession = model.session(for: finished, cachedItems: [
      ChatItem(kind: .assistant, text: "Updated tab restoration so pinned workspaces keep their order.")
    ])
    finishedSession.status = .idle

    let island = ActivityIslandController(model: model, screen: { nil })
    island.turnEnded(finished.id, reason: "end_turn")
    island.refresh()
    let renderer = Snapshots.Renderer(dir: r.dir, model: model)
    func shot(_ name: String, notch: Bool) {
      let layout = previewLayout(island, notch: notch)
      renderer.shot("island-" + name, CGSize(width: layout.frame.width + 56, height: layout.frame.height + 28)) {
        ZStack(alignment: .top) {
          LinearGradient(colors: [Color(hex: 0x3A4651), Color(hex: 0x20272E)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
          if notch {
            Rectangle().fill(.white.opacity(0.09)).frame(height: layout.headerHeight)
          }
          IslandView(island: island, previewLayout: layout)
            .frame(width: layout.frame.width, height: layout.frame.height)
            .padding(.top, notch ? 0 : 10)
          if notch {
            UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8)
              .fill(.black).frame(width: layout.cutout, height: layout.headerHeight)
              .overlay { Circle().fill(Color(hex: 0x151A24)).frame(width: 5, height: 5) }
              .allowsHitTesting(false)
          }
        }
      }
    }

    shot("attention-peek-notch", notch: true)
    island.dismissPeek()
    shot("attention-notch", notch: true)
    island.toggle()
    shot("sessions-notch", notch: true)
    shot("sessions", notch: false)
    island.compose(working.id)
    island.drafts[working.id] = "Include keyboard navigation"
    shot("message", notch: false)
    island.back()
    island.collapse()
    // A command too long to show whole offers no Allow.
    let long = "swift test --filter fixtures && " + String(repeating: "echo another step && ", count: 8) + "rm -rf .build"
    Snapshots.check(
      IslandView.fitsDetail("swift test --filter fixtures") && !IslandView.fitsDetail(long),
      "island: only a command that fits two lines counts as shown")
    paused.permission = PermissionPrompt(
      id: "perm-2",
      tool: ToolInfo(id: "t3", title: "Run the fixture tests", kind: "execute", status: "pending",
        rawInput: #"{"command":"\#(long)"}"#),
      options: paused.permission?.options ?? [])
    island.refresh()
    shot("attention-peek-long", notch: true)
    island.toggle()
    shot("sessions-long", notch: false)
    island.collapse()
    paused.permission = nil
    paused.status = .idle
    island.refresh()
    shot("completion", notch: false)
    shot("completion-notch", notch: true)
    model.config.island.showCompletions = false
    island.refresh()
    shot("working", notch: false)
    shot("working-notch", notch: true)
    island.stop()

    model.config.island.showCompletions = true
    workingSession.status = .idle
    let live = ActivityIslandController(model: model, screen: { nil })
    defer { live.stop() }
    for thread in model.threads { live.turnEnded(thread.id, reason: "end_turn") }
    let batched = live.activity.rows.isEmpty
    let settled = Snapshots.wait(upTo: 2, step: 0.01) { live.activity.rows.count == 3 }
    Snapshots.check(batched && settled, "island: simultaneous finishes appear together")
    guard let id = live.activity.peek?.id, let session = model.existingSession(id) else {
      return Snapshots.record("island: no completion banner")
    }
    live.setHovered(true)
    session.status = .needsInput
    live.refresh()
    Snapshots.check(live.activity.activePeek == nil, "island: a hovered finish can't turn into an empty request")
    session.permission = PermissionPrompt(id: "next", tool: nil, options: [])
    live.refresh()
    Snapshots.check(live.activity.activePeek == nil, "island: a permission can't replace a hovered finish")
    live.setHovered(false)
    Snapshots.check(live.activity.permissionPeek?.id == id, "island: the request appears after the pointer leaves")
    session.permission = nil
    live.refresh()
    Snapshots.check(live.activity.activePeek == nil, "island: a pending host answer can't open a blank request")
    session.permission = PermissionPrompt(id: "last", tool: nil, options: [])
    Snapshots.check(Snapshots.wait(upTo: 2, step: 0.01) { live.activity.permissionPeek?.id == id },
      "island: an answer followed by another request is observed")
    live.setHovered(true)
    // A pre-uniquePromptIDs host can repeat an id after reconnect.
    session.permission = PermissionPrompt(id: "last", tool: nil,
      options: [PermissionOption(id: "yes", name: "Allow once", kind: "allow_once")])
    live.refresh()
    Snapshots.check(live.activity.activePeek == nil, "island: a replacement prompt stays away from a resting pointer")
  }
}
