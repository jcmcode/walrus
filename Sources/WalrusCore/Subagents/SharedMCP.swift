import Darwin
import Foundation

/// Only the private support file encodes these. In particular, never put a server
/// in ThreadInfo, WalrusConfig, an agent command line or a session delivery.
package struct SharedMCPServer: Codable, Equatable, Identifiable, Sendable {
  package var id = UUID()
  package var name = ""
  package var command = ""
  package var arguments: [String] = []
  package var url = ""
  package var fields: [Field] = []
  package var project: UUID?
  package var disabled: Set<UUID> = []
  package var agents: Set<String>?

  package struct Field: Codable, Equatable, Identifiable, Sendable {
    package private(set) var id = UUID()
    package var key: String
    package var value: String

    package init(_ key: String = "", _ value: String = "") {
      self.key = key
      self.value = value
    }
  }

  package init(project: UUID) { self.project = project }

  package var isHTTP: Bool { !url.isEmpty }
  package func visible(in id: UUID) -> Bool { project == nil || project == id }
  package func applies(to thread: ThreadInfo) -> Bool {
    !thread.isHidden && !thread.isRemote && visible(in: thread.projectID) && !disabled.contains(thread.projectID)
      && (agents?.contains(thread.agent) ?? true)
  }

  package func validate() throws {
    guard name.lowercased() != "walrus" else { throw MCPProblem("“walrus” is reserved for Walrus tools.") }
    guard name.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil else {
      throw MCPProblem("Use 1–64 letters (A–Z), digits, hyphens or underscores for the name.")
    }
    guard agents?.isEmpty != true else { throw MCPProblem("Choose at least one agent.") }
    if isHTTP {
      guard command.isEmpty, arguments.isEmpty,
        let address = URL(string: url, encodingInvalidCharacters: false),
        ["https", "http"].contains(address.scheme?.lowercased()), address.host?.isEmpty == false,
        address.user == nil, address.password == nil, address.fragment == nil
      else { throw MCPProblem("Enter an HTTP or HTTPS URL. Put credentials in headers.") }
    } else {
      guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !command.contains("\0"), !arguments.contains(where: { $0.contains("\0") }),
        !command.contains("/") || Paths.expand(command).hasPrefix("/")
      else { throw MCPProblem("Enter a command name or an absolute path.") }
    }
    var keys = Set<String>()
    for field in fields {
      let key = field.key
      let valid = isHTTP ? key.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil
        : key.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil
      guard valid, keys.insert(isHTTP ? key.lowercased() : key).inserted, !field.value.contains("\0"),
        !isHTTP || !field.value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { throw MCPProblem(isHTTP ? "Check header names, duplicates and line breaks." : "Use unique environment variable names.") }
    }
  }

  /// A pasted value can contain credentials even if parsing fails. Never echo it
  /// or show the decoder's diagnostics. The user reviews each entry before saving.
  package static func imported(_ text: String, project: UUID) throws -> [Self] {
    let invalid = MCPProblem("Paste mcpServers JSON with a command or HTTP URL for each server.")
    guard let root = try? JSON.parse(text), let entries = (root["mcpServers"] ?? root["servers"] ?? root).object,
      !entries.isEmpty else { throw invalid }
    let servers = try entries.sorted(by: { $0.key < $1.key }).map { name, item -> Self in
      var server = Self(project: project)
      server.name = name
      let type = item["type"]?.string?.lowercased()
      let endpoint = item["url"] ?? item["httpUrl"] ?? item["serverUrl"]
      let fields: JSON?
      if let endpoint {
        guard let address = endpoint.string, !address.isEmpty, item["command"] == nil,
          item["args"] == nil, item["env"] == nil else { throw invalid }
        guard type == nil || ["http", "streamable-http", "streamablehttp"].contains(type) else {
          throw MCPProblem(type == "sse" ? "Legacy SSE servers aren’t supported. Use a Streamable HTTP URL."
            : "Unknown URL server type. Use “http” for Streamable HTTP.")
        }
        server.url = address
        fields = item["headers"]
      } else {
        guard let command = item["command"]?.string, type == nil || type == "stdio", item["headers"] == nil
        else { throw invalid }
        server.command = command
        if let args = item["args"] {
          guard let array = args.array else { throw invalid }
          server.arguments = try array.map { guard let s = $0.string else { throw invalid }; return s }
        }
        fields = item["env"]
      }
      if let fields {
        if let pairs = fields.object {
          server.fields = try pairs.sorted(by: { $0.key < $1.key }).map { key, value in
            guard let s = value.string else { throw invalid }
            return Field(key, s)
          }
        } else if let list = fields.array {
          server.fields = try list.map {
            guard let key = $0["name"]?.string, let value = $0["value"]?.string else { throw invalid }
            return Field(key, value)
          }
        } else { throw invalid }
      }
      if item["disabled"]?.bool == true || item["enabled"]?.bool == false { server.disabled.insert(project) }
      return server
    }
    try validate(servers)
    return servers
  }

  private func conflicts(with other: Self) -> Bool {
    name.lowercased() == other.name.lowercased() && (project == nil || other.project == nil || project == other.project)
  }

  fileprivate func check(against others: [Self], projects: [Project] = []) throws {
    try validate()
    if let other = others.first(where: { conflicts(with: $0) }) {
      let scope = other.project.map { id in projects.first { $0.id == id }?.name ?? "project \(id)" } ?? "All Projects"
      throw MCPProblem("“\(other.name)” already exists in \(scope). Choose another name.")
    }
    if others.contains(where: { $0.id == id }) { throw MCPProblem("Duplicate server ID.") }
  }

  package static func validate(_ servers: [Self]) throws {
    var checked: [Self] = []
    for server in servers {
      try server.check(against: checked)
      checked.append(server)
    }
  }
}

package struct MCPProblem: LocalizedError {
  package let message: String
  package init(_ message: String) { self.message = message }
  package var errorDescription: String? { message }
}

/// The host reads a fresh snapshot at connect. Rename a file that was private
/// from creation, so it can see only a complete old or complete new list.
package struct SharedMCPStore: Sendable {
  package let file: URL
  package init(directory: URL) { file = directory.appendingPathComponent("mcp-servers.json") }

  /// Keep working entries usable, but never write a partial list over a damaged file.
  package func read() throws -> (servers: [SharedMCPServer], warning: String?) {
    let problem = MCPProblem("Can’t read mcp-servers.json. Check the file and its permissions (0600).")
    let data: Data
    do {
      guard let bytes = try PrivateMCPFile.read(file) else { return ([], nil) }
      data = bytes
    } catch { throw problem }
    guard let entries = (try? JSON.parse(data))?.array else { throw problem }
    var valid: [SharedMCPServer] = []
    var invalid: [String] = []
    for (index, entry) in entries.enumerated() {
      do {
        let server = try JSONDecoder().decode(SharedMCPServer.self, from: entry.data())
        try server.check(against: valid)
        valid.append(server)
      } catch {
        let name = entry["name"]?.string ?? ""
        invalid.append(name.isEmpty ? "#\(index + 1)" : "“\(name.prefix(64))”")
      }
    }
    return (valid, invalid.isEmpty ? nil : "Check \(invalid.joined(separator: ", ")) in mcp-servers.json, then reload.")
  }

  package func load() throws -> [SharedMCPServer] {
    let list = try read()
    if let warning = list.warning { throw MCPProblem(warning) }
    return list.servers
  }

  /// Changing the command or its secrets invalidates outstanding helper IDs.
  /// A project switch, on the other hand, shouldn't affect other projects.
  package func replacing(_ old: SharedMCPServer?, with server: SharedMCPServer?,
    in current: [SharedMCPServer], projects: [Project] = []) throws -> [SharedMCPServer] {
    try server?.check(against: current.filter { $0 != old }, projects: projects)
    var updated = current
    if let old {
      guard let index = current.firstIndex(of: old) else { throw MCPProblem("This server has changed.") }
      if var server {
        var toggled = old
        toggled.disabled = server.disabled
        if server != toggled { server.id = UUID() }
        updated[index] = server
      } else { updated.remove(at: index) }
    } else if let server { updated.append(server) }
    try save(updated, replacing: current)
    return updated
  }

  package func forgetting(_ project: UUID, in current: [SharedMCPServer]) throws -> [SharedMCPServer] {
    try forgetting(projects: [project], in: current)
  }

  /// An older app can forget a project without knowing about this file. Only
  /// offer cleanup with a complete project list, and never infer it from a path.
  package static func disconnected(in servers: [SharedMCPServer], projects: [Project]?) -> Set<UUID> {
    guard let projects else { return [] }
    return Set(servers.compactMap(\.project)).subtracting(projects.map(\.id))
  }

  package func forgetting(projects: Set<UUID>, in current: [SharedMCPServer]) throws -> [SharedMCPServer] {
    // Even an apparently empty list can be stale or the readable part of a broken file.
    try checkCurrent(current)
    var updated = current.filter { server in server.project.map { !projects.contains($0) } ?? true }
    for index in updated.indices { updated[index].disabled.subtract(projects) }
    if current != updated { try save(updated) }
    return updated
  }

  private func save(_ updated: [SharedMCPServer], replacing current: [SharedMCPServer]) throws {
    try checkCurrent(current)
    try save(updated)
  }

  private func checkCurrent(_ current: [SharedMCPServer]) throws {
    guard try load() == current else {
      throw MCPProblem("Servers changed in another window. Reload MCP Servers before saving.")
    }
  }

  package func save(_ servers: [SharedMCPServer]) throws {
    try SharedMCPServer.validate(servers)
    do {
      let dir = file.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try PrivateMCPFile.write(JSONEncoder().encode(servers), to: file)
    } catch { throw MCPProblem("Can’t save mcp-servers.json in Walrus’s support folder.") }
  }
}

package enum PrivateMCPFile {
  package static func read(_ file: URL) throws -> Data? {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd == -1 && errno == ENOENT { return nil }
    let problem = MCPProblem("Can’t read private file.")
    guard fd >= 0 else { throw problem }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o777 == 0o600, let data = try? handle.readToEnd() else { throw problem }
    return data
  }

  static func write(_ data: Data, to file: URL) throws {
    let dir = file.deletingLastPathComponent()
    let tmp = dir.appendingPathComponent(".mcp-\(UUID())")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { unlink(tmp.path) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
    try handle.write(contentsOf: data)
    try handle.close()
    guard rename(tmp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }

  static func prepare(_ dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(dir.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard fchmod(fd, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}

/// A mirror only needs the attempted revisions and whether the launch failed.
public struct MCPLaunch: Codable, Equatable, Sendable {
  package var ids: [UUID]
  // Older mirrors require this field. New hosts relay HTTP over stdio when needed.
  package var unsupported: [String] = []
  package var unavailable: Bool

  package init(ids: [UUID], unavailable: Bool = false) {
    self.ids = ids
    self.unavailable = unavailable
  }

  package func notice(for thread: ThreadInfo, servers: [SharedMCPServer]) -> String? {
    if unavailable { return "Couldn’t load shared MCP servers. Check MCP Servers in the sidebar." }
    if ids != servers.filter({ $0.applies(to: thread) }).map(\.id) { return Self.pending }
    return nil
  }

  package static let updating = "MCP servers will be available after Walrus finishes updating background chats."
  package static let pending = "MCP Servers · Applies the next time this chat starts"
}

extension SharedMCPServer {
  /// Production adapters receive only an opaque ID. Tests explicitly select a scratch store.
  /// Replacing an entry gives it a fresh ID so a stale launch cannot run new code.
  package func helperArgs(store: SharedMCPStore? = nil) -> [String] {
    var args = ["--shared-mcp", id.uuidString]
    #if DEBUG
    if let dir = store?.file.deletingLastPathComponent(), dir.standardizedFileURL.path != Paths.supportDir.standardizedFileURL.path {
      args += ["--test-support-dir", dir.path]
    }
    #endif
    return args
  }

  /// Agents can merge command, URL, working directory and environment from an
  /// existing entry. Give each private revision its own short, recognizable key.
  package var agentKey: String {
    "wr_\(name.prefix(32))_\(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
  }

  func entry(helper: String, acp: Bool, http: Bool = false, store: SharedMCPStore?) -> JSON {
    if acp && http && isHTTP && fields.isEmpty {
      return ["type": "http", "name": .string(agentKey), "url": .string(url), "headers": []]
    }
    var config: [String: JSON] = ["command": .string(helper), "args": .array(helperArgs(store: store).map(JSON.string))]
    if acp { config["name"] = .string(agentKey); config["env"] = [] }
    return .object(config)
  }
}

/// Keep both transport drafts until the user saves. Never move environment
/// values into HTTP headers or send the inactive transport to the helper.
package struct MCPForm {
  package var server: SharedMCPServer
  package var arguments: String
  private var otherFields: [SharedMCPServer.Field] = []
  package var http: Bool {
    didSet {
      if oldValue != http { swap(&server.fields, &otherFields) }
    }
  }

  package init(_ server: SharedMCPServer) {
    self.server = server
    arguments = CommandLine.join(server.arguments)
    http = server.isHTTP
  }

  /// Leave validation errors such as reserved names to the inline explanation.
  /// A blank required field, though, means there's nothing to test or save yet.
  package var hasRequiredFields: Bool {
    [server.name, http ? server.url : server.command].allSatisfy {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    } && server.agents?.isEmpty != true && server.fields.allSatisfy {
      !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  package var draft: SharedMCPServer {
    var copy = server
    copy.name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.arguments = http ? [] : CommandLine.split(arguments)
    if http { copy.command = "" } else { copy.url = "" }
    return copy
  }
}
