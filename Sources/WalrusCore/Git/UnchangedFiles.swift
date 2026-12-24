import Foundation

/// Deletes a folder that was found to hold nothing of the user's, without trusting that this
/// still holds. Take it first, then look at the contents, then `remove`: each file only goes
/// if it is the very one that was there before anyone looked. Anything new, replaced or
/// written to since stays where it is.
struct UnchangedFiles {
  private struct Stamp: Equatable {
    let device: dev_t, inode: ino_t, mode: mode_t, size: off_t
    let modified, changed: [Int]
    init(_ s: stat) {
      (device, inode, mode, size) = (s.st_dev, s.st_ino, s.st_mode, s.st_size)
      // The change time also moves when a file is renamed over, or its times are set back.
      modified = [s.st_mtimespec.tv_sec, s.st_mtimespec.tv_nsec]
      changed = [s.st_ctimespec.tv_sec, s.st_ctimespec.tv_nsec]
    }
  }
  private let root: String
  private var files = [String: Stamp]()

  init?(_ root: String) {
    self.root = root
    var found = [String: Stamp]()
    guard Self.walk(root, { _, _, path, info in
      if info.st_mode & S_IFMT != S_IFDIR { found[path] = Stamp(info) }
      return true
    }) else { return nil }
    files = found
  }

  /// True when nothing is left.
  func remove() -> Bool {
    _ = Self.walk(root) { fd, name, path, info in
      // A folder only goes when it is empty, which `unlinkat` decides for itself.
      if info.st_mode & S_IFMT == S_IFDIR { _ = unlinkat(fd, name, AT_REMOVEDIR) }
      else if let known = files[path] {
        // Look again at the last moment, not at what the listing said.
        var now = stat()
        if fstatat(fd, name, &now, AT_SYMLINK_NOFOLLOW) == 0, Stamp(now) == known { _ = unlinkat(fd, name, 0) }
      }
      return true
    }
    return rmdir(root) == 0
  }

  /// Children before their folder. Never follows a link or enters another disk. False when
  /// anything couldn't be read.
  private static func walk(_ root: String, _ visit: (Int32, String, String, stat) -> Bool) -> Bool {
    func inside(_ fd: Int32, _ prefix: String, _ device: dev_t) -> Bool {
      guard let dir = fdopendir(fd) else { close(fd); return false }
      defer { closedir(dir) }
      var names = [String]()
      while true {
        errno = 0
        guard let entry = readdir(dir) else {
          if errno != 0 { return false }
          break
        }
        guard let name = withUnsafeBytes(of: &entry.pointee.d_name, {
          String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }) else { return false }
        if name != "." && name != ".." { names.append(name) }
      }
      var complete = true
      for name in names {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == device else { complete = false; continue }
        if info.st_mode & S_IFMT == S_IFDIR {
          let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
          guard child >= 0 else { complete = false; continue }
          complete = inside(child, prefix + name + "/", device) && complete
        }
        complete = visit(fd, name, prefix + name, info) && complete
      }
      return complete
    }
    let fd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    var info = stat()
    guard fd >= 0 else { return false }
    guard fstat(fd, &info) == 0 else { close(fd); return false }
    return inside(fd, "", info.st_dev)
  }
}
