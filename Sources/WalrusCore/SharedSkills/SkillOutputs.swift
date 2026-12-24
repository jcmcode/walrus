import CryptoKit
import Foundation

extension SkillFiles.Entry {
  var digest: String {
    guard let data else { return "-" }
    return "\(mode):" + Data(SHA256.hash(data: data)).base64EncodedString()
  }
}

extension SkillFiles {
  var manifest: [String: String] { entries.mapValues(\.digest) }

  /// Only read files we placed. A script can create arbitrary amounts of output
  /// beside them, so neither a review limit nor its output should freeze a copy.
  static func placed(in folder: SkillFolder, stamp: SkillStamp) throws -> Self {
    guard let manifest = stamp.files else { return try scan(folder) }
    var files = Self()
    func visit(_ dir: SkillFolder, _ prefix: String) throws {
      for name in try dir.names() {
        let path = prefix + name
        guard manifest[path] != nil, let info = try dir.info(name) else { continue }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
          try files.add(path, data: nil, mode: 0, importing: false)
          try visit(SkillFolder(name, in: dir.fd), path + "/")
        case S_IFREG:
          try files.add(path, data: dir.read(name), mode: Int(info.st_mode & 0o111), importing: false)
        default: throw SkillProblem("Check the changed file at \(path).")
        }
      }
    }
    try visit(folder, "")
    return files
  }

  /// Hard links on the same disk let a running script finish writing to an
  /// already-open output file. Never follow a link or overwrite new skill files.
  static func carry(from source: SkillFolder, to target: SkillFolder, placed: [String: String],
    prefix: String = "") throws
  {
    for name in try source.names() {
      let path = prefix + name
      guard let info = try source.info(name) else { continue }
      if info.st_mode & S_IFMT == S_IFDIR {
        if let existing = try target.info(name), existing.st_mode & S_IFMT != S_IFDIR { continue }
        if placed[path] != nil, try target.info(name) == nil {
          // Skip an obsolete directory if it has no generated content.
          let child = try SkillFolder(name, in: source.fd)
          if try !hasExtras(child, placed: placed, prefix: path + "/") { continue }
        }
        let destination = try SkillFolder(name, in: target.fd, create: true)
        try carry(from: SkillFolder(name, in: source.fd), to: destination, placed: placed, prefix: path + "/")
      } else if placed[path] == nil {
        guard linkat(source.fd, name, target.fd, name, 0) == 0 else {
          // A new library file wins at this path. Its predecessor remains
          // available in the retired copy, outside agent discovery.
          if errno == EEXIST { continue }
          // Saved files can be on another disk than the checkout they return to.
          if errno == EXDEV { try source.copy(name, to: target); continue }
          throw skillIO(path)
        }
      }
    }
  }

  private static func hasExtras(_ folder: SkillFolder, placed: [String: String], prefix: String) throws -> Bool {
    for name in try folder.names() {
      let path = prefix + name
      guard let digest = placed[path] else { return true }
      if digest == "-", try hasExtras(SkillFolder(name, in: folder.fd), placed: placed, prefix: path + "/") { return true }
    }
    return false
  }
}

struct RetiredSkill: Codable, Equatable {
  var parent: String
  var id: UUID
  var stamp: SkillStamp
  var date: Date? = Date()
  /// Bytes on disk that no newer copy shares. Measured once, when it was replaced.
  var size: Int?
  var name: String { "walrus-skill-" + id.uuidString }
  var path: String { parent + "/" + name }

  /// How many of the newest copies to leave for scripts that still run in them. Quick saves
  /// replace a copy every few seconds, so two weren't enough. The limits are what two of the
  /// largest skills take, for the disk as well as for the manifests in the settings file.
  static func keeping(_ retired: inout [RetiredSkill]) -> Int {
    var count = 0, bytes = 0, files = 0
    for i in retired.indices.reversed() {
      let size = retired[i].size ?? retired[i].measured()
      retired[i].size = size
      bytes += size
      files += retired[i].stamp.files?.count ?? SkillFiles.maxCount
      if count >= 2, count >= 20 || bytes > 2 * SkillFiles.maxSize || files > 2 * SkillFiles.maxCount { break }
      count += 1
    }
    return count
  }

  private func measured() -> Int {
    func walk(_ folder: SkillFolder, _ depth: Int) throws -> Int {
      guard depth <= 32 else { return SkillFiles.maxSize }
      return try folder.names().reduce(0) { total, name in
        guard let info = try folder.info(name) else { return total }
        if info.st_mode & S_IFMT == S_IFDIR { return try total + walk(SkillFolder(name, in: folder.fd), depth + 1) }
        return total + (info.st_nlink == 1 ? Int(info.st_size) : 0)
      }
    }
    return (try? walk(SkillFolder(path), 0)) ?? SkillFiles.maxSize
  }

  /// A second pass after interruption sees just a subset. Only unlink a
  /// matching placed file or a redundant hard link to a carried output.
  func clean(live: SkillFolder?) throws -> Bool {
    if access(parent, F_OK) != 0 && errno == ENOENT { return true }
    let base = try SkillFolder(parent)
    guard let info = try base.info(name) else { return true }
    switch stamp.match(info) {
    case .same: break
    case .unsure: throw SkillUnsure()
    case .other: return false
    }
    let folder = try SkillFolder(name, in: base.fd)
    var manifest = stamp.files
    if manifest == nil {
      let old = try SkillFiles.scan(folder)
      guard old.hash == stamp.hash || old.entries.isEmpty else { return false }
      manifest = old.manifest
    }
    func visit(_ dir: SkillFolder, _ current: SkillFolder?, _ prefix: String) throws {
      let entries = try dir.names()
      for leaf in entries {
        let path = prefix + leaf
        guard let info = try dir.info(leaf) else { continue }
        let digest = manifest?[path]
        if info.st_mode & S_IFMT == S_IFDIR {
          let child = try SkillFolder(leaf, in: dir.fd)
          let active = current.flatMap { try? SkillFolder(leaf, in: $0.fd) }
          try visit(child, active, path + "/")
          if digest == "-" || active != nil { _ = unlinkat(dir.fd, leaf, AT_REMOVEDIR) }
        } else {
          if let digest {
            guard info.st_mode & S_IFMT == S_IFREG,
              try SkillFiles.Entry(data: dir.read(leaf), mode: Int(info.st_mode & 0o111)).digest == digest else { continue }
          } else {
            guard let active = try current?.info(leaf), active.st_dev == info.st_dev,
              active.st_ino == info.st_ino, info.st_nlink > 1 else { continue }
          }
          guard try dir.info(leaf)?.st_ino == info.st_ino else { continue }
          if unlinkat(dir.fd, leaf, 0) != 0 { throw skillIO(path) }
        }
      }
    }
    try visit(folder, live, "")
    if unlinkat(base.fd, name, AT_REMOVEDIR) == 0 { return true }
    if errno == ENOTEMPTY { return false }
    throw skillIO(name)
  }
}


struct SavedSkill: Codable, Equatable {
  let name: String
  let project: UUID
  let checkout: String
  let location: String
  let edited: Bool
  var stamp: SkillStamp
  /// Set while the worktree it came from is removed. Only recreating that one clears it, so
  /// another chat at the same path never gets these files.
  var removal: UUID?
  /// The worktree isn't coming back. The files stay in the Skills row.
  var left: Bool?

  func folder() throws -> SkillFolder {
    let folder = try SkillFolder(location)
    var info = stat()
    guard fstat(folder.fd, &info) == 0, stamp.owns(info) else { throw SkillProblem("The saved folder changed.") }
    return folder
  }

  /// What the Skills row says about it. Nil only when the files are gone: a folder that can't be
  /// confirmed isn't returned to a copy, so it must not drop out of sight either.
  func status() -> (message: String, folder: SkillFolder?)? {
    if let folder = try? folder() { return (edited ? "Saved edited copy" : "Saved files from this skill", folder) }
    if access(location, F_OK) == 0 {
      return ("Saved files from this skill that Walrus can’t confirm, so it won’t put them back by itself", nil)
    }
    let parts = location.split(separator: "/")
    if parts.first == "Volumes", parts.count > 1, access("/Volumes/" + parts[1], F_OK) != 0 {
      return ("Saved files from this skill, on a disk that isn’t connected", nil)
    }
    return nil
  }

  /// A carried file now has the very same inode in the live copy.
  /// Remove only those duplicate links. Collisions stay in Saved Files.
  func restored(to live: SkillFolder?) throws -> Bool {
    let id = String((location as NSString).lastPathComponent.dropFirst("walrus-skill-".count))
    guard !edited, let uuid = UUID(uuidString: id) else { return false }
    return try RetiredSkill(parent: (location as NSString).deletingLastPathComponent,
      id: uuid, stamp: stamp).clean(live: live)
  }
}

extension SkillFiles {
  /// Keep additions such as references and helper scripts, but don't turn
  /// generated output into instructions for every selected project.
  static func edited(_ folder: SkillFolder, placed: [String: String]?) throws -> Self {
    try scan(folder, importing: true, excluding: { path in
      placed?[path] == nil && ["__pycache__", "output", ".DS_Store"].contains((path as NSString).lastPathComponent)
    })
  }

  static func meaningful(_ folder: SkillFolder, prefix: String = "", depth: Int = 0) throws -> Bool {
    guard depth <= 32 else { return true }
    for name in try folder.names() where !disposable(prefix + name) {
      if let child = try? SkillFolder(name, in: folder.fd) {
        if try meaningful(child, prefix: prefix + name + "/", depth: depth + 1) { return true }
      } else { return true }
    }
    return false
  }
}
