import SwiftUI
import WalrusCore

/// Only explicit user actions write this file. A bad or newer file must survive
/// an older window that can't read it.
@Observable @MainActor final class MCPSettings {
  let store: SharedMCPStore?
  var servers: [SharedMCPServer] = []
  var loadError: String?
  var completeProjectList = false

  init(directory: URL?) {
    store = directory.map(SharedMCPStore.init)
    reload()
  }

  func reload() {
    do {
      let list = try store?.read()
      servers = list?.servers ?? []
      loadError = list?.warning
    } catch { loadError = error.localizedDescription }
  }

  func replace(_ old: SharedMCPServer?, with server: SharedMCPServer?, projects: [Project]) throws {
    guard let store, loadError == nil else { throw MCPProblem("MCP settings are unavailable.") }
    servers = try store.replacing(old, with: server, in: servers, projects: projects)
  }

  func forget(_ projects: Set<UUID>) throws {
    if let loadError { throw MCPProblem(loadError) }
    guard let store else { return }
    do { servers = try store.forgetting(projects: projects, in: servers) }
    catch {
      loadError = error.localizedDescription
      throw error
    }
  }

  func disconnected(_ projects: [Project]) -> Set<UUID> {
    guard completeProjectList, loadError == nil else { return [] }
    return SharedMCPStore.disconnected(in: servers, projects: projects)
  }
}

extension AppModel {
  var needsMCPHostUpdate: Bool {
    // The host reference itself is observation-ignored. Refresh when the old host retires.
    _ = sessionHostUpdatePending
    return sessionHost?.supports(.sharedMCP) == false
  }
}

struct MCPServerSection: View {
  @Environment(AppModel.self) private var model
  let project: Project
  /// Snapshots can't capture a popover, so they draw its contents in place.
  var panelOnly = false
  @State private var open = false
  @State private var draft: SharedMCPServer?
  @State private var error: String?
  @State private var cleanup: Set<UUID> = []

  private var servers: [SharedMCPServer] { model.sharedMCP.servers.filter { $0.visible(in: project.id) } }

  var body: some View {
    let settings = model.sharedMCP
    let servers = servers
    Group {
      if panelOnly {
        panel
      } else {
        ProjectToolButton(title: "MCP Servers", symbol: "server.rack", count: servers.count,
                          warning: settings.loadError != nil || error != nil, open: $open)
          .popover(isPresented: $open, arrowEdge: .trailing) { panel.environment(model) }
      }
    }
    .sheet(item: $draft) { server in
      MCPServerSheet(project: project, server: server, editing: servers.contains(server))
    }
    .confirmationDialog("Remove servers from projects no longer in Walrus?",
      isPresented: Binding(get: { !cleanup.isEmpty }, set: { if !$0 { cleanup = [] } }),
      titleVisibility: .visible, presenting: cleanup
    ) { ids in
      Button("Remove Servers", role: .destructive) {
        guard ids.isSubset(of: settings.disconnected(model.projects)),
          ids.isSubset(of: SharedMCPStore.disconnected(in: settings.servers, projects: model.store.loadIfReadable()?.projects))
        else { error = "Can’t verify the project list. Reload before trying again."; return }
        do { try settings.forget(ids); error = nil }
        catch { self.error = error.localizedDescription }
      }
    } message: { ids in
      Text("This deletes these servers and their saved settings: " +
        settings.servers.filter { $0.project.map(ids.contains) == true }.map(\.name).joined(separator: ", "))
    }
  }

  /// Closes the popover before showing a dialog, which belongs to the button under it.
  private func present(_ action: @escaping @MainActor () -> Void) {
    open = false
    Task { @MainActor in action() }
  }

  private var panel: some View {
    let settings = model.sharedMCP
    let servers = servers
    return ProjectToolPanel(title: "MCP Servers") {
    } content: {
      ForEach(servers) { server in
        let transport = server.isHTTP ? "URL" : "Command"
        let scope = server.project == nil ? "All Projects" : project.name
        HStack(spacing: 5) {
          Button { present { draft = server } } label: {
            HStack(spacing: 5) {
              Image(systemName: server.isHTTP ? "link" : "terminal").font(.system(size: 10))
              Text(server.name).lineLimit(1).truncationMode(.middle)
              if server.project == nil {
                Image(systemName: "square.stack").font(.system(size: 10))
                  .accessibilityLabel("All Projects").help("All Projects")
              }
              Spacer(minLength: 0)
            }.contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Edit \(server.name), \(transport), \(scope)")
          .help("Edit \(server.name) · \(transport) · \(scope)")
          Toggle("Enable \(server.name) in \(project.name)", isOn: Binding(
            get: { !server.disabled.contains(project.id) },
            set: { enabled in
              var updated = server
              if enabled { updated.disabled.remove(project.id) } else { updated.disabled.insert(project.id) }
              do {
                try settings.replace(server, with: updated, projects: model.projects)
                error = nil
              } catch { self.error = error.localizedDescription }
            }))
            .toggleStyle(.switch).labelsHidden().controlSize(.mini)
        }.disabled(settings.loadError != nil).foregroundStyle(Theme.textDim).padding(.leading, 7).padding(.trailing, 6).frame(height: 24)
      }
      if let problem = settings.loadError ?? error {
        Text(problem).foregroundStyle(Theme.red).padding(.leading, 7)
        Button("Show File") {
          guard let file = settings.store?.file else { return }
          NSWorkspace.shared.activateFileViewerSelecting([file])
        }
        .buttonStyle(.link).padding(.leading, 7)
        .help("Show mcp-servers.json in Finder")
      }
      let missing = settings.disconnected(model.projects)
      if !missing.isEmpty {
        Button("Clean Up Missing Projects…") { present { cleanup = missing } }
          .buttonStyle(.link).padding(.leading, 7)
      }
      if model.needsMCPHostUpdate {
        Text(MCPLaunch.updating)
          .foregroundStyle(Theme.amber).padding(.leading, 7)
      }
      HStack {
        Button { present { draft = SharedMCPServer(project: project.id) } } label: {
          HStack(spacing: 5) {
            Image(systemName: "plus").font(.system(size: 10))
            Text("Add Server…")
          }.padding(.vertical, 4)
        }
        .buttonStyle(.plain).foregroundStyle(Theme.textMuted).padding(.leading, 7)
        .disabled(settings.loadError != nil)
        Spacer(minLength: 0)
        if settings.loadError != nil || error != nil || !servers.isEmpty {
          Button("Reload") { settings.reload(); error = nil }
            .buttonStyle(.plain).foregroundStyle(Theme.textMuted).padding(.trailing, 6)
        }
      }
      if !servers.isEmpty && settings.loadError == nil {
        Text("Open chats pick up changes in their next session.")
          .foregroundStyle(Theme.textMuted).padding(.leading, 7)
      }
    }
  }
}

struct MCPNotice: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  let terminal: Bool

  private var message: String? {
    let settings = model.sharedMCP
    let thread = session.thread
    guard !model.isRemote(thread) else { return nil }  // it never gets these servers
    let wanted = settings.servers.contains { $0.applies(to: thread) }
    if settings.loadError != nil { return "Check MCP Servers in the sidebar." }
    if model.needsMCPHostUpdate && wanted { return MCPLaunch.updating }
    if terminal {
      if wanted && !SubagentCoordinator.supportsTerminalMCP(session.spec) {
        return "Use Chat to access MCP servers with \(session.spec.name)."
      }
      return TerminalCache.shared.terminalMCP[OpenInTerminal.sessionName(thread)]?
        .notice(for: thread, servers: settings.servers)
    }
    guard session.isConnected, let launch = session.mcpLaunch else { return nil }
    return launch.notice(for: thread, servers: settings.servers)
  }

  var body: some View {
    if let message {
      Text(message).font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(2)
        .padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity).background(Theme.sidebar)
        .help(message)
    }
  }
}
