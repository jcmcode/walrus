import Foundation

/// A machine Walrus reaches with the system `ssh`. Only what is needed to connect is kept:
/// keys, passphrases and jump hosts stay in the user's own SSH setup (`~/.ssh/config`, the
/// SSH agent), and no secret is ever stored here.
public struct RemoteDevice: Codable, Hashable, Identifiable, Sendable {
  public var id: UUID
  public var name: String
  /// `user@host`, a bare host, or an alias from `~/.ssh/config`.
  public var destination: String
  public var port: Int?
  /// A private key file on this Mac; `~` is allowed. Nil leaves the choice to SSH.
  public var identityFile: String?
  /// Agent ids whose CLI the last successful check found there. Nil before the first check.
  public var agents: [String]?
  public var lastChecked: Date?

  public init(
    id: UUID = UUID(), name: String = "", destination: String, port: Int? = nil, identityFile: String? = nil
  ) {
    self.id = id
    self.name = name
    self.destination = destination
    self.port = port
    self.identityFile = identityFile
  }

  /// Everything that decides where `ssh` connects must be readable, or a damaged port would
  /// quietly become the default one. The rest is dropped alone when mistyped.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    destination = try c.decode(String.self, forKey: .destination)
    name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
    port = try c.decodeIfPresent(Int.self, forKey: .port)
    identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile)
    agents = (try? c.decodeIfPresent([String].self, forKey: .agents)) ?? nil
    lastChecked = (try? c.decodeIfPresent(Date.self, forKey: .lastChecked)) ?? nil
  }

  /// The same place to SSH, though it was added twice.
  public func isSameMachine(as other: RemoteDevice) -> Bool {
    id == other.id
      || (destination.lowercased() == other.destination.lowercased() && (port ?? 22) == (other.port ?? 22))
  }

  public var displayName: String {
    let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return n.isEmpty ? destination : n
  }

  /// Why this can't be connected to as written, or nil. The destination is handed to `ssh`
  /// as an argument, so one that reads as an option (`-oProxyCommand=…`) is refused.
  public var problem: String? {
    if destination.isEmpty { return "Enter a host, like user@host or an alias from ~/.ssh/config." }
    let bad = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
    if destination.hasPrefix("-") || destination.contains("@-") || destination.rangeOfCharacter(from: bad) != nil {
      return "“\(destination)” isn’t a valid SSH host."
    }
    if let port, !(1...65535).contains(port) { return "The port must be between 1 and 65535." }
    if let identityFile, !identityFile.isEmpty {
      if identityFile.hasSuffix(".pub") { return "Choose the private key file (without .pub), not the public key." }
      // A pasted `ssh -i key.pem …` means a file in whatever folder that was typed in.
      if !identityFile.hasPrefix("/"), !identityFile.hasPrefix("~/") {
        return "Choose where “\(identityFile)” is on this Mac."
      }
    }
    return nil
  }

  /// Reads what people paste: `user@host`, an alias, or a whole `ssh -p 2222 -i key user@host`
  /// command as cloud consoles show it. Nil when there is no host, or when it has an option
  /// Walrus wouldn't carry over: dropping one silently would connect differently.
  public static func parse(_ text: String) -> RemoteDevice? {
    var words = CommandLine.split(text.trimmingCharacters(in: .whitespacesAndNewlines))
    if words.first == "$" { words.removeFirst() }  // copied with its prompt
    if words.first == "ssh" { words.removeFirst() }
    var device = RemoteDevice(destination: "")
    var user: String?
    var i = 0
    while i < words.count {
      let word = words[i]
      if word.hasPrefix("-") {
        guard word.count >= 2 else { return nil }
        let flag = String(word.prefix(2))
        guard ["-p", "-i", "-l"].contains(flag) else { return nil }
        var value = String(word.dropFirst(2))
        if value.isEmpty {
          i += 1
          guard i < words.count else { return nil }
          value = words[i]
        }
        switch flag {
        case "-p":
          guard let port = Int(value) else { return nil }
          device.port = port
        case "-i":
          guard !value.hasPrefix("-") else { return nil }
          device.identityFile = value
        default: user = value
        }
      } else {
        guard device.destination.isEmpty else { return nil }  // a remote command
        device.destination = word
      }
      i += 1
    }
    if device.destination.hasPrefix("ssh://") {
      guard let url = URLComponents(string: device.destination), var host = url.host, !host.isEmpty,
        url.path.isEmpty || url.path == "/", url.query == nil, url.fragment == nil, url.password == nil
      else { return nil }
      if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
      device.destination = (url.user.map { $0 + "@" } ?? "") + host
      if device.port == nil { device.port = url.port }
    }
    if let user, !device.destination.contains("@") { device.destination = user + "@" + device.destination }
    var address = device
    address.identityFile = nil  // one that can't be found from here is for the user to choose
    return address.problem == nil ? device : nil
  }
}

/// Where a remote project really is. `Project.path` is then its `RemoteAnchor`, not this.
public struct RemoteLocation: Codable, Hashable, Sendable {
  public var deviceID: UUID
  /// Absolute folder on the device.
  public var path: String

  public init(deviceID: UUID, path: String) {
    self.deviceID = deviceID
    self.path = path
  }
}

/// A local project's repository on a device. Threads of the project that run there have this
/// copy's `RemoteAnchor` as their folder; Git carries commits between the two (`RemoteGit`).
public struct RemoteCopy: Codable, Hashable, Identifiable, Sendable {
  public var id: UUID
  public var location: RemoteLocation

  public init(id: UUID = UUID(), location: RemoteLocation) {
    self.id = id
    self.location = location
  }
}

/// The empty folder on this Mac that stands in for a remote project's folder.
///
/// Much of Walrus takes `Project.path` or `ThreadInfo.cwd` as a folder here: Git, file search,
/// editors, terminals, worktree cleanup. A remote path in those fields could name an unrelated
/// checkout on this Mac, to be read, changed or sent to the server. An anchor always exists and
/// holds nothing, so code that doesn't know about devices finds an empty folder. An anchor
/// is also recognised by its path alone, so a thread whose device is unknown refuses to start
/// instead of running here.
public enum RemoteAnchor {
  static let directoryName = "walrus-remote-projects"

  public static func path(for project: UUID, in supportDir: URL = Paths.supportDir) -> String {
    supportDir.appendingPathComponent(directoryName).appendingPathComponent(project.uuidString).path
  }

  public static func isAnchor(_ path: String) -> Bool {
    // Text only: views ask this of every local project and thread as they draw, and a file URL
    // made from a path looks at the disk, which may be a stalled network volume.
    let parts = path.split(separator: "/").suffix(2)
    return parts.count == 2 && parts.first! == directoryName && UUID(uuidString: String(parts.last!)) != nil
  }

  /// The project or copy an anchor stands for.
  static func id(of path: String) -> UUID? {
    isAnchor(path) ? UUID(uuidString: (path as NSString).lastPathComponent) : nil
  }

  /// A copy's anchor, created if needed.
  public static func prepare(_ copy: RemoteCopy, in supportDir: URL = Paths.supportDir) throws -> String {
    let path = path(for: copy.id, in: supportDir)
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  /// The anchor made for this very project, which Walrus may write beside and remove. A
  /// project the user added could happen to have a path that looks like one.
  private static func owns(_ project: Project) -> Bool {
    isAnchor(project.path) && (project.path as NSString).lastPathComponent == project.id.uuidString
  }

  /// Creates the anchor, and beside it a note of what it stands for. A build from before
  /// devices drops `Project.remote` when it saves the index; `recover` reads it back.
  public static func prepare(_ project: Project) throws {
    guard let remote = project.remote, owns(project) else { return }
    try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
    let note = URL(fileURLWithPath: project.path + ".json")
    if (try? JSONDecoder().decode(RemoteLocation.self, from: Data(contentsOf: note))) == remote { return }
    try JSONEncoder().encode(remote).write(to: note, options: .atomic)
  }

  /// `project` with the location an older build dropped, if its note is still there.
  public static func recover(_ project: Project) -> Project {
    guard project.remote == nil, owns(project),
      let data = try? Data(contentsOf: URL(fileURLWithPath: project.path + ".json")),
      let remote = try? JSONDecoder().decode(RemoteLocation.self, from: data)
    else { return project }
    var project = project
    project.remote = remote
    return project
  }

  /// Forget a removed project's anchor. `rmdir`, so a folder something was saved in stays.
  public static func remove(_ project: Project) {
    guard owns(project) else { return }
    rmdir(project.path)
    try? FileManager.default.removeItem(atPath: project.path + ".json")
  }
}

extension Project {
  /// Whether the project's files are on another machine. True as well for one whose
  /// location was lost: its folder here is still only an anchor.
  public var isRemote: Bool { remote != nil || RemoteAnchor.isAnchor(path) }

  /// A project for `folder` (absolute) on `device`.
  public static func remote(on device: RemoteDevice, folder: String, in supportDir: URL = Paths.supportDir) -> Project {
    let id = UUID()
    let name = (folder as NSString).lastPathComponent
    var p = Project(id: id, name: name.isEmpty || name == "/" ? device.displayName : name,
      path: RemoteAnchor.path(for: id, in: supportDir))
    p.remote = RemoteLocation(deviceID: device.id, path: folder)
    return p
  }
}

extension ThreadInfo {
  /// The agent runs on another machine; `cwd` is only an anchor.
  public var isRemote: Bool { RemoteAnchor.isAnchor(cwd) }
}

extension Project {
  /// An empty list is saved as none.
  public mutating func setCopies(_ list: [RemoteCopy]) { copies = list.isEmpty ? nil : list }

  /// Where the thread working in `anchor` really is: the project itself, or a copy of it.
  public func location(ofAnchor anchor: String) -> RemoteLocation? {
    if anchor == path { return remote }
    guard let id = RemoteAnchor.id(of: anchor) else { return nil }
    return copies?.first { $0.id == id }?.location
  }
}

/// Where a session's agent runs.
public enum SessionRoute: Hashable, Sendable {
  case local
  case remote(RemoteDevice, path: String)
  /// A remote thread that can't be placed: it must not start anywhere, least of all here.
  case unavailable(String)

  /// Whether an agent connected for this route is still the right one: a device renamed or
  /// checked again is the same place.
  package func sameEndpoint(as other: SessionRoute) -> Bool {
    guard case .remote(let a, let from) = self, case .remote(let b, let to) = other else { return self == other }
    return from == to && a.destination == b.destination && a.port == b.port
      && (a.identityFile ?? "") == (b.identityFile ?? "")
  }

  /// Only a remote project's hidden helpers, which run in Walrus's own folder, are local. Any
  /// other thread of one belongs in its anchor, and is refused when it isn't there.
  public static func resolve(_ thread: ThreadInfo, project: Project?, config: WalrusConfig) -> SessionRoute {
    guard RemoteAnchor.isAnchor(thread.cwd) else {
      return project?.isRemote == true && !thread.isHidden
        ? .unavailable("This thread’s folder isn’t on its project’s device. Start a new thread in the project.") : .local
    }
    guard config.remoteDevicesEnabled else {
      return .unavailable("This chat runs on another device. Turn on Remote Devices in Settings › Devices to continue it.")
    }
    guard let place = project?.location(ofAnchor: thread.cwd) else {
      return .unavailable("Walrus no longer knows which device this chat is on. Add the project’s copy again in its project menu.")
    }
    guard let device = config.devices.first(where: { $0.id == place.deviceID }) else {
      let again = project?.isRemote == true ? "add the project again" : "link a copy of the project"
      return .unavailable("This chat’s device was removed, so it can only be read. To start new chats there, add the device in Settings › Devices and \(again).")
    }
    if let problem = device.problem { return .unavailable("Check \(device.displayName) in Settings › Devices. \(problem)") }
    // Its folder was lost with an older build's save. The copy itself is someone else's checkout.
    if thread.branch != nil, thread.remotePath == nil {
      return .unavailable("Walrus no longer knows this chat’s folder on \(device.displayName). Its branch “\(thread.branch!)” is still there.")
    }
    // A worktree there is the thread's own folder; the copy is only where it was made.
    return .remote(device, path: thread.remotePath ?? place.path)
  }
}
