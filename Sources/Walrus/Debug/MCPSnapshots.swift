import SwiftUI
import WalrusCore

@MainActor enum MCPSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let dir = Snapshots.tempDirectory("mcp-snapshot")
    let model = Snapshots.scratchModel(in: dir)
    model.config.agents = AgentSpec.defaults
    model.showsThreadList = false
    let project = Project(name: "atlas", path: "/tmp/atlas")
    let thread = ThreadInfo(projectID: project.id, agent: "claude", title: "Library search", cwd: project.path)
    var archived = ThreadInfo(projectID: project.id, agent: "codex", title: "Export filters", cwd: project.path)
    archived.archived = true
    model.projects = [project]
    model.threads = [thread, archived]
    model.selection = thread.id
    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    func sidebar(_ name: String, height: CGFloat, width: CGFloat = Theme.sidebarDefaultWidth) {
      shots.shot(name, CGSize(width: width, height: height)) { SidebarView(allProjectsOverride: false) }
    }
    func panel(_ name: String, height: CGFloat) {
      shots.shot(name, CGSize(width: 300, height: height)) { MCPServerSection(project: project, panelOnly: true) }
    }
    func sheet(_ name: String, height: CGFloat, _ server: SharedMCPServer, editing: Bool = false, error: String? = nil) {
      shots.shot(name, CGSize(width: 464, height: height)) {
        MCPServerSheet(project: project, server: server, editing: editing, error: error).fixedSize()
      }
    }
    sidebar("mcp-row", height: 380)
    panel("mcp-empty", height: 80)
    var local = SharedMCPServer(project: project.id)
    do {
      _ = try SharedMCPServer.imported("invalid", project: project.id)
      Snapshots.record("FAIL MCP malformed import")
    } catch {
      sheet("mcp-json-error", height: 428, local, error: error.localizedDescription)
    }
    local.name = "library"
    local.command = "npx"
    local.arguments = ["-y", "example-library-server"]
    local.fields = [.init("LIBRARY_KEY", "should-be-masked")]
    var docs = SharedMCPServer(project: project.id)
    docs.name = "reference-docs"
    docs.project = nil
    docs.url = "https://example.org/mcp"
    docs.fields = [.init("Authorization", "should-be-masked")]
    docs.agents = ["claude", "codex"]
    docs.disabled.insert(project.id)
    model.sharedMCP.servers = [local, docs]
    panel("mcp-list", height: 160)
    sheet("mcp-command", height: 442, local)
    sheet("mcp-url", height: 508, docs, editing: true)
    do {
      let testDirectory = dir.appendingPathComponent("isolated-mcp")
      let store = SharedMCPStore(directory: testDirectory)
      try store.save([local])
      let entries: JSON = [try JSON.parse(JSONEncoder().encode(local)), ["name": "broken"]]
      try entries.data().write(to: store.file)
      let settings = MCPSettings(directory: testDirectory)
      guard settings.servers == [local], settings.loadError?.contains("broken") == true else {
        throw MCPProblem("missing entry warning")
      }
      model.sharedMCP.servers = settings.servers
      model.sharedMCP.loadError = settings.loadError
      panel("mcp-reload", height: 200)
      model.removeProject(project)
      guard model.projects.first?.id == project.id, model.threads.count == 2,
        model.projectPrompts.removalError?.contains("broken") == true,
        try JSON.parse(Data(contentsOf: store.file)) == entries
      else { throw MCPProblem("project removed despite damaged MCP settings") }
      print("PASS MCP damaged settings keep project and chats")
      model.projectPrompts.removalError = nil
      try store.save([local, docs])
      settings.reload()
      guard settings.servers == [local, docs], settings.loadError == nil else { throw MCPProblem("reload failed") }
      try settings.forget([project.id])
      guard try store.load().count == 1, settings.servers.first?.disabled.isEmpty == true else {
        throw MCPProblem("cleanup failed")
      }
      model.sharedMCP.loadError = nil
      model.sharedMCP.completeProjectList = true
      var disconnected = local
      disconnected.project = UUID()
      model.sharedMCP.servers = [disconnected, docs]
      panel("mcp-disconnected", height: 200)
      print("PASS MCP partial load and repair")
    } catch { Snapshots.record("FAIL MCP partial load and repair") }
    local.name = "walrus"
    do {
      try local.validate()
      Snapshots.record("FAIL MCP reserved name")
    } catch {
      sheet("mcp-error", height: 468, local, error: error.localizedDescription)
    }
    Snapshots.pass(model.sharedMCP.store == nil && model.subagentCoordinator.sharedMCP == nil, "MCP snapshot isolation",
      else: "MCP accessed a user server store")
    model.store.flush()
  }
}
