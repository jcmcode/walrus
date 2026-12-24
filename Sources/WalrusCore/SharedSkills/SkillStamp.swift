import Foundation

/// Which folder or link a record is about: the disk, file number and creation time. The first
/// is the volume's own ID, because macOS hands out device numbers as disks are mounted.
struct SkillStamp: Codable, Equatable {
  let device: Int32
  let inode: UInt64
  let seconds: Int
  let nanos: Int
  let hash: String
  let files: [String: String]?
  /// Empty when the volume has no ID, as on some network disks. Missing in records of builds
  /// that kept only the device number, until `SkillState.identifyDisks` fills it in.
  let volume: String?

  init(_ info: stat, hash: String, files: [String: String]? = nil) {
    device = info.st_dev
    inode = info.st_ino
    seconds = info.st_birthtimespec.tv_sec
    nanos = info.st_birthtimespec.tv_nsec
    volume = Self.volume(info.st_dev) ?? ""
    self.hash = hash
    self.files = files
  }

  enum Match {
    case same, other
    /// The same file number and creation time, on a disk that can't be told to be the same one.
    /// Nothing may be removed then, and nothing Walrus hid from Git may show up.
    case unsure
  }

  func match(_ info: stat) -> Match {
    guard inode == info.st_ino, seconds == info.st_birthtimespec.tv_sec, nanos == info.st_birthtimespec.tv_nsec else { return .other }
    let live = Self.volume(info.st_dev) ?? ""
    if let volume, !volume.isEmpty || !live.isEmpty { return volume == live ? .same : .unsure }
    return device == info.st_dev ? .same : .unsure
  }

  func owns(_ info: stat) -> Bool { match(info) == .same }

  /// Read each time: a number that was one disk's can be another's a moment later.
  static func volume(_ device: Int32) -> String? {
    var disks: [Darwin.statfs] = Array(repeating: .init(), count: max(0, Int(getfsstat(nil, 0, MNT_NOWAIT))) + 4)
    let count = getfsstat(&disks, Int32(disks.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
    guard let i = disks.prefix(max(0, Int(count))).firstIndex(where: { $0.f_fsid.val.0 == device }) else { return nil }
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
    // A four-byte length, then the ID.
    var reply = [UInt8](repeating: 0, count: 64)
    let failed = withUnsafePointer(to: &disks[i].f_mntonname) {
      $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { getattrlist($0, &request, &reply, reply.count, 0) }
    }
    let id = reply[4..<20]
    guard failed == 0, reply.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) >= 20, id.contains(where: { $0 != 0 }) else { return nil }
    return id.map { String(format: "%02X", $0) }.joined()
  }

  /// Only for a record that has just a device number, and only at the place it is about.
  fileprivate func identified(at path: String) -> SkillStamp {
    var info = stat()
    guard volume == nil, lstat(path, &info) == 0, inode == info.st_ino, seconds == info.st_birthtimespec.tv_sec,
      nanos == info.st_birthtimespec.tv_nsec, Self.volume(info.st_dev) != nil else { return self }
    return SkillStamp(info, hash: hash, files: files)
  }
}

/// A copy may be Walrus's, but the disk can't be confirmed.
struct SkillUnsure: LocalizedError {
  var errorDescription: String? {
    "Walrus can’t confirm that this is the disk it put this skill on, so it left everything as it is. Delete the skill’s folder to place it again."
  }
}

extension SkillState {
  var lacksDisks: Bool {
    func lacks(_ stamp: SkillStamp?) -> Bool { stamp.map { $0.volume == nil } == true }
    return copies.contains { copy in
      lacks(copy.copy) || lacks(copy.pending) || lacks(copy.root) || lacks(copy.link) || copy.retired?.contains { lacks($0.stamp) } == true
    } || layouts.values.contains { $0.folders.values.contains(where: lacks) || $0.links.values.contains(where: lacks) }
      || saved.contains { lacks($0.stamp) }
  }

  /// Records from before the volume's ID was kept get it while the folder they name is still
  /// there with the same file number and creation time.
  mutating func identifyDisks() {
    for i in copies.indices {
      let copy = copies[i], live = copy.path + "/.agents/skills/" + copy.name
      let staged = copy.staging.flatMap { id in (copy.stageParent ?? copy.common).map { $0 + "/walrus-skill-" + id.uuidString } }
      func find(_ stamp: SkillStamp?) -> SkillStamp? {
        guard let stamp, stamp.volume == nil else { return stamp }
        let found = stamp.identified(at: live)
        return found.volume == nil ? staged.map(found.identified) ?? found : found
      }
      copies[i].copy = find(copy.copy)
      copies[i].pending = find(copy.pending)
      copies[i].root = copy.root?.identified(at: copy.path)
      copies[i].link = copy.link?.identified(at: copy.path + "/.claude/skills/" + copy.name)
      copies[i].retired = copy.retired?.map { old in
        var old = old
        old.stamp = old.stamp.identified(at: old.path)
        return old
      }
    }
    for (path, layout) in layouts {
      for (name, stamp) in layout.folders { layouts[path]?.folders[name] = stamp.identified(at: path + "/" + name) }
      for (name, stamp) in layout.links { layouts[path]?.links[name] = stamp.identified(at: path + "/.claude/skills/" + name) }
    }
    saved = saved.map {
      SavedSkill(name: $0.name, project: $0.project, checkout: $0.checkout, location: $0.location,
        edited: $0.edited, stamp: $0.stamp.identified(at: $0.location))
    }
  }
}
