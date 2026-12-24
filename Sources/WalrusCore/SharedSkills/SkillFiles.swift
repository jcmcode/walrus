import CryptoKit
import Darwin
import Foundation

package struct SkillProblem: LocalizedError {
  package let errorDescription: String?
  package init(_ message: String) { errorDescription = message }
}

func skillIO(_ path: String) -> SkillProblem {
  SkillProblem("\(path) — \(String(cString: strerror(errno)))")
}

/// Pin each directory. Never traverse a checkout link, even if an ancestor was
/// exchanged after validation. Directory reads must fail closed on invalid names.
final class SkillFolder {
  let fd: Int32
  deinit { close(fd) }

  /// Foundation shortens these macOS system paths. Normalize just the system
  /// prefix, without resolving any link controlled by an import or checkout.
  static func absolute(_ path: String) -> String {
    for root in ["/tmp", "/var", "/etc"] where path == root || path.hasPrefix(root + "/") {
      return "/private" + path
    }
    return path
  }

  init(_ path: String, in parent: Int32 = AT_FDCWD, create: Bool = false) throws {
    let path = Self.absolute(path)
    if create && mkdirat(parent, path, 0o700) != 0 && errno != EEXIST { throw skillIO(path) }
    fd = openat(parent, path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw skillIO(path) }
  }

  func info(_ name: String) throws -> stat? {
    var s = stat()
    if fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 { return s }
    if errno == ENOENT { return nil }
    throw skillIO(name)
  }

  func names(limit: Int = Int.max) throws -> [String] {
    let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard copy >= 0, let dir = fdopendir(copy) else {
      if copy >= 0 { close(copy) }
      throw skillIO("Folder")
    }
    defer { closedir(dir) }
    var result = [String]()
    while true {
      errno = 0
      guard let entry = readdir(dir) else {
        guard errno == 0 else { throw skillIO("Folder") }
        return result.sorted()
      }
      guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
        String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
      }) else { throw SkillProblem("Invalid file name.") }
      if name == "." || name == ".." { continue }
      guard result.count < limit else { throw SkillProblem("Too many skill files.") }
      result.append(name)
    }
  }

  func read(_ name: String, limit: Int = SkillFiles.maxSize) throws -> Data {
    guard let before = try info(name), before.st_mode & S_IFMT == S_IFREG, before.st_size <= limit
    else { throw SkillProblem("Expected a regular file within the size limit at \(name).") }
    let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard file >= 0 else { throw skillIO(name) }
    defer { close(file) }
    var after = stat()
    guard fstat(file, &after) == 0, before.st_ino == after.st_ino, before.st_dev == after.st_dev,
      after.st_mode & S_IFMT == S_IFREG else { throw SkillProblem("\(name) changed. Try again.") }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
    let data = try handle.read(upToCount: Int(before.st_size) + 1) ?? Data()
    guard data.count == before.st_size else { throw SkillProblem("\(name) changed. Try again.") }
    return data
  }

  /// mkdirat and unlinkat follow intermediate links. Pass those calls a
  /// single component, relative to a freshly opened, no-follow descriptor.
  func parent(of path: String) throws -> (SkillFolder, String) {
    guard let slash = path.lastIndex(of: "/") else { return (self, path) }
    return (try SkillFolder(String(path[..<slash]), in: fd), String(path[path.index(after: slash)...]))
  }

  func write(_ name: String, _ data: Data, mode: mode_t) throws {
    let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw skillIO(name) }
    defer { close(file) }
    try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
    guard fchmod(file, mode) == 0 else { throw skillIO(name) }
  }
}

struct SkillFiles {
  static let maxCount = 2048, maxSize = 32 * 1024 * 1024
  struct Entry {
    let data: Data?
    let mode: Int
  }
  var entries = [String: Entry]()
  var links = [String: String]()
  private var size = 0
  private var explicit = Set<String>()
  private var spellings = [String: String]()

  static func skip(_ name: String) -> Bool {
    [".git", ".ds_store", "__macosx"].contains(name.lowercased())
  }

  /// Reject ambiguous trees before writing, including aliases on default APFS.
  mutating func add(_ name: String, data: Data?, mode: Int, importing: Bool = true) throws {
    let parts = name.components(separatedBy: "/")
    guard parts.count <= 32, name.utf8.count <= 900, !name.contains("\\"), !name.contains(":"),
      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 })
    else { throw SkillProblem("Unsafe or oversized skill path.") }
    if importing && parts.contains(where: Self.skip) { return }
    size += data?.count ?? 0
    guard size <= Self.maxSize else { throw SkillProblem("A skill can be at most 32 MiB.") }
    var path = ""
    for (i, part) in parts.enumerated() {
      path += (path.isEmpty ? "" : "/") + part
      let key = path.lowercased()
      let leaf = i == parts.count - 1
      guard spellings[key].map({ $0.utf8.elementsEqual(path.utf8) }) ?? true,
        entries[path]?.data == nil, !leaf || (explicit.insert(path).inserted && (data == nil || entries[path] == nil))
      else { throw SkillProblem("Duplicate or conflicting path at \(path).") }
      spellings[key] = path
      entries[path] = Entry(data: leaf ? data : nil, mode: leaf && data != nil ? mode : 0)
      guard entries.count <= Self.maxCount else { throw SkillProblem("Too many skill files.") }
    }
  }

  /// Resolve links only against the bounded, in-memory tree. Archive entries
  /// never become filesystem links, and a wrapper cannot refer to its siblings.
  func expanded() throws -> Self {
    guard !links.isEmpty else { return self }
    let unsafe = SkillProblem("A shortcut points outside this skill, is broken or leads back to itself.")
    var result = Self()
    let children = Dictionary(grouping: entries.keys) { ($0 as NSString).deletingLastPathComponent }
    func emit(_ source: String, at path: String, depth: Int) throws {
      guard depth < 64, let entry = entries[source] else { throw unsafe }
      if let target = links[source] {
        var parts = source.split(separator: "/").dropLast().map(String.init)
        guard !target.hasPrefix("/"), !target.isEmpty else { throw unsafe }
        for part in target.split(separator: "/") where part != "." {
          if part == ".." {
            guard parts.popLast() != nil else { throw unsafe }
          } else { parts.append(String(part)) }
        }
        try emit(parts.joined(separator: "/"), at: path, depth: depth + 1)
      } else {
        try result.add(path, data: entry.data, mode: entry.mode)
        for child in children[source] ?? [] {
          try emit(child, at: path + "/" + (child as NSString).lastPathComponent, depth: depth + 1)
        }
      }
    }
    for name in children[""] ?? [] { try emit(name, at: name, depth: 0) }
    return result
  }

  mutating func addLink(_ path: String, data: Data) throws {
    guard data.count <= 4096, let target = String(data: data, encoding: .utf8), !target.contains("\0")
    else { throw SkillProblem("Invalid shortcut at \(path).") }
    try add(path, data: data, mode: 0)
    if entries[path] != nil { links[path] = target }
  }

  static func scan(_ folder: SkillFolder, importing: Bool = false, expand: Bool = true, excluding: (String) -> Bool = { _ in false }) throws -> SkillFiles {
    var files = SkillFiles()
    func walk(_ current: SkillFolder, _ prefix: String) throws {
      for name in try current.names(limit: maxCount) {
        if (importing && skip(name)) || excluding(prefix + name) { continue }
        guard let s = try current.info(name) else { throw SkillProblem("Files changed during review.") }
        let path = prefix + name
        switch s.st_mode & S_IFMT {
        case S_IFDIR:
          try files.add(path, data: nil, mode: 0, importing: importing)
          try walk(SkillFolder(name, in: current.fd), path + "/")
        case S_IFREG:
          let bytes = try current.read(name, limit: maxSize - files.size)
          try files.add(path, data: bytes, mode: Int(s.st_mode & 0o111), importing: importing)
        case S_IFLNK where importing:
          var bytes = [UInt8](repeating: 0, count: 4097)
          let count = readlinkat(current.fd, name, &bytes, bytes.count)
          guard count > 0 else { throw skillIO(name) }
          var data = Data(bytes.prefix(count))
          if data.first == 47 {
            // An absolute folder shortcut can be rebased only if it points
            // back inside the pinned import root. ZIP targets stay relative.
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(folder.fd, F_GETPATH, &buffer) == 0,
              let target = String(data: data, encoding: .utf8) else { throw skillIO(path) }
            let root = String(cString: buffer) + "/"
            let absolute = SkillFolder.absolute(target)
            guard absolute.hasPrefix(root) else { throw SkillProblem("A shortcut points outside this skill.") }
            let up = String(repeating: "../", count: prefix.filter { $0 == "/" }.count)
            data = Data((up + absolute.dropFirst(root.count)).utf8)
          }
          try files.addLink(path, data: data)
        default: throw SkillProblem("Links and special files are unsupported at \(path).")
        }
      }
    }
    try walk(folder, "")
    return try expand ? files.expanded() : files
  }

  var hash: String {
    var h = SHA256()
    for name in entries.keys.sorted() {
      guard let entry = entries[name] else { continue }
      h.update(data: Data("\(name)\0\(entry.mode)\0\(entry.data?.count ?? -1)\0".utf8))
      if let data = entry.data { h.update(data: data) }
    }
    return Data(h.finalize()).base64EncodedString()
  }

  func stage(in parent: SkillFolder, as name: String) throws {
    guard mkdirat(parent.fd, name, 0o700) == 0 else { throw skillIO(name) }
    let folder = try SkillFolder(name, in: parent.fd)
    for path in entries.keys.sorted() {
      guard let entry = entries[path] else { continue }
      let (container, leaf) = try folder.parent(of: path)
      if let data = entry.data {
        try container.write(leaf, data, mode: 0o600 | mode_t(entry.mode))
      } else if mkdirat(container.fd, leaf, 0o700) != 0 { throw skillIO(path) }
    }
  }
}
