import Darwin
import Foundation

/// A port on this Mac that a program is listening on, offered in the browser's address field.
public struct LocalServer: Identifiable, Equatable, Sendable {
  public var port: Int
  /// The program's name, e.g. `node`.
  public var process: String
  /// The folder it was started in, if it could be read.
  public var directory: String?
  /// It runs inside the chat's checkout, so it is most likely the app being worked on.
  public var inCheckout: Bool

  public var id: Int { port }
  public var address: String { "localhost:\(port)" }

  public init(port: Int, process: String, directory: String? = nil, inCheckout: Bool = false) {
    self.port = port
    self.process = process
    self.directory = directory
    self.inCheckout = inCheckout
  }
}

/// Finds local servers by reading the system's process table (`libproc`): no subprocess and no
/// connection to anything, so no server sees a request. Only the user's own processes are
/// readable, which are the ones that matter. It takes some milliseconds: call it off the main thread.
public enum LocalServers {
  /// One listening socket, as read from the system.
  package struct Listener: Equatable {
    package var port: Int
    /// Bound to loopback or to every address, so `localhost` reaches it.
    package var local: Bool
    package var executable: String
    package var directory: String?

    package init(port: Int, local: Bool, executable: String, directory: String?) {
      self.port = port
      self.local = local
      self.executable = executable
      self.directory = directory
    }
  }

  package static let limit = 8
  /// Programs that listen but don't serve pages.
  private static let databases: Set<String> = ["postgres", "mysqld", "mariadbd", "mongod", "redis-server", "memcached"]
  private static let systemFolders = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"]

  /// The servers worth offering to a chat working in `folder`, its own first, then by port.
  public static func find(for folder: String) -> [LocalServer] {
    offered(listeners(), checkout: checkout(of: folder))
  }

  package static func offered(_ listeners: [Listener], checkout: String?) -> [LocalServer] {
    let root = checkout.map(resolved)
    var byPort: [Int: LocalServer] = [:]
    for l in listeners where l.local && l.port > 0 {
      let name = (l.executable as NSString).lastPathComponent
      guard !name.isEmpty, !databases.contains(name), !systemFolders.contains(where: l.executable.hasPrefix) else { continue }
      let directory = l.directory.map(resolved)
      let mine = root.map { root in directory == root || directory?.hasPrefix(root + "/") == true } ?? false
      // Workers share their parent's port: one row, the chat's own process if there is one.
      if let known = byPort[l.port], known.inCheckout || !mine { continue }
      byPort[l.port] = LocalServer(port: l.port, process: name, directory: directory, inCheckout: mine)
    }
    return Array(byPort.values.sorted { ($0.inCheckout ? 0 : 1, $0.port) < ($1.inCheckout ? 0 : 1, $1.port) }.prefix(limit))
  }

  /// The checkout `folder` is in: the nearest folder up with a `.git`, else `folder` itself.
  /// Nil for the home folder and above, which would claim every server on the Mac.
  package static func checkout(of folder: String) -> String? {
    let home = resolved(NSHomeDirectory())
    guard !folder.isEmpty else { return nil }  // an empty path means Walrus's own folder
    var url = URL(fileURLWithPath: resolved(folder))
    let start = url.path
    while url.path != "/", url.path != home {
      if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.path }
      url.deleteLastPathComponent()
    }
    return start == "/" || start == home || home.hasPrefix(start + "/") ? nil : start
  }

  private static func resolved(_ path: String) -> String {
    // `realpath`, so /tmp and /private/tmp compare equal.
    guard let real = realpath(path, nil) else { return (path as NSString).standardizingPath }
    defer { free(real) }
    return String(cString: real)
  }

  // MARK: - Reading the process table

  package static func listeners() -> [Listener] {
    var pids = [pid_t](repeating: 0, count: 8_192)
    let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    guard bytes > 0 else { return [] }
    var out: [Listener] = []
    for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride) where pid > 0 && pid != getpid() {
      if Task.isCancelled { return [] }
      let sockets = listeningSockets(of: pid)
      guard !sockets.isEmpty else { continue }
      var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
      let executable = proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : ""
      let directory = workingDirectory(of: pid)
      out += sockets.map { Listener(port: $0.port, local: $0.local, executable: executable, directory: directory) }
    }
    return out
  }

  private static func listeningSockets(of pid: pid_t) -> [(port: Int, local: Bool)] {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return [] }
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
    let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
    guard used > 0 else { return [] }
    var out: [(port: Int, local: Bool)] = []
    for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
      var info = socket_fdinfo()
      let want = Int32(MemoryLayout<socket_fdinfo>.size)
      guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, want) == want,
        info.psi.soi_kind == Int32(SOCKINFO_TCP), info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN)
      else { continue }
      let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
      let port = Int(UInt16(truncatingIfNeeded: socket.insi_lport).byteSwapped)
      let local: Bool
      // An IPv6 socket bound to a mapped address (::ffff:127.0.0.1) is reported as IPv4 too.
      if socket.insi_vflag & UInt8(INI_IPV4) != 0 {
        let address = UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr)
        local = address == 0 || address >> 24 == 127
      } else {
        // `::` or `::1`: all zero but perhaps the last byte.
        let bytes = withUnsafeBytes(of: socket.insi_laddr.ina_6) { Array($0) }
        local = bytes.dropLast().allSatisfy { $0 == 0 } && (bytes.last ?? 0) <= 1
      }
      out.append((port, local))
    }
    return out
  }

  private static func workingDirectory(of pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
    return path.isEmpty ? nil : path
  }
}
