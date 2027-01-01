import Darwin
import Foundation

/// Read credentials strictly. Ordinary saved state keeps its existing, tolerant readers so
/// files from older releases can still be opened and become private on their next save.
package enum PrivateFile {
  package static func read(_ file: URL) throws -> Data? {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd == -1 && errno == ENOENT { return nil }
    let problem = CocoaError(.fileReadUnknown)
    guard fd >= 0 else { throw problem }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o777 == 0o600, let data = try? handle.readToEnd() else { throw problem }
    return data
  }

  /// Create the replacement with owner-only permissions before writing any bytes. A failed
  /// write or close must leave the previous draft, transcript or recovery record intact.
  static func write(_ data: Data, to file: URL, replacing: Bool = true) throws {
    try publish(to: file, replacing: replacing) { try $0.write(contentsOf: data) }
  }

  /// Preserve the original bytes and extended attributes of attachments and recovery
  /// copies without inheriting the source permissions or overwriting another copy.
  static func copy(from path: String, to file: URL) throws {
    let source = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    guard source >= 0 else { throw CocoaError(.fileReadUnknown) }
    defer { close(source) }
    var info = stat()
    guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
    try publish(to: file, replacing: false) { output in
      guard fcopyfile(source, output.fileDescriptor, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR)) == 0
      else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private static func publish(to file: URL, replacing: Bool, write: (FileHandle) throws -> Void) throws {
    func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let dir = file.deletingLastPathComponent()
    let tmp = dir.appendingPathComponent(".walrus-\(UUID())")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw failure() }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      guard fchmod(fd, 0o600) == 0 else { throw failure() }
      try write(handle)
      try handle.close()
      let flags = replacing ? 0 : UInt32(RENAME_EXCL)
      guard renamex_np(tmp.path, file.path, flags) == 0 else { throw failure() }
    } catch {
      unlink(tmp.path)
      throw error
    }
  }

  static func prepare(_ dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(dir.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard fchmod(fd, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}
