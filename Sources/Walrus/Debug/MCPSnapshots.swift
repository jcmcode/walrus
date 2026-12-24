import SwiftUI
import WalrusCore

@MainActor enum MCPSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-mcp-snapshot-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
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
    shots.shot("mcp-row", CGSize(width: Theme.sidebarDefaultWidth, height: 380)) {
      SidebarView(allProjectsOverride: false)
    }
    model.sharedMCP.previewOpen = true
    shots.shot("mcp-empty", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 402)) {
      SidebarView(allProjectsOverride: false)
    }
    var local = SharedMCPServer(project: project.id)
    do {
      _ = try SharedMCPServer.imported("invalid", project: project.id)
      Snapshots.record("FAIL MCP malformed import")
    } catch {
      shots.shot("mcp-json-error", CGSize(width: 464, height: 428)) {
        MCPServerSheet(project: project, server: local, editing: false, error: error.localizedDescription).fixedSize()
      }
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
    shots.shot("mcp-list", CGSize(width: Theme.sidebarDefaultWidth, height: 480)) {
      SidebarView(allProjectsOverride: false)
    }
    shots.shot("mcp-command", CGSize(width: 464, height: 442)) {
      MCPServerSheet(project: project, server: local, editing: false).fixedSize()
    }
    shots.shot("mcp-url", CGSize(width: 464, height: 508)) {
      MCPServerSheet(project: project, server: docs, editing: true).fixedSize()
    }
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
      shots.shot("mcp-reload", CGSize(width: Theme.sidebarDefaultWidth, height: 480)) {
        SidebarView(allProjectsOverride: false)
      }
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
      shots.shot("mcp-disconnected", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 480)) {
        SidebarView(allProjectsOverride: false)
      }
      print("PASS MCP partial load and repair")
    } catch { Snapshots.record("FAIL MCP partial load and repair") }
    local.name = "walrus"
    do {
      try local.validate()
      Snapshots.record("FAIL MCP reserved name")
    } catch {
      shots.shot("mcp-error", CGSize(width: 464, height: 468)) {
        MCPServerSheet(project: project, server: local, editing: false, error: error.localizedDescription).fixedSize()
      }
    }
    if model.sharedMCP.store == nil && model.subagentCoordinator.sharedMCP == nil {
      print("PASS MCP snapshot isolation")
    } else { Snapshots.record("FAIL MCP accessed a user server store") }
    model.store.flush()
  }
}
