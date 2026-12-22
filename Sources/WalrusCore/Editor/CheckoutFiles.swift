import Darwin
import Foundation

/// New File and Rename in the Files panel. Both look at the disk again as they act and
/// refuse rather than replace anything: an agent may have made the file a moment ago.
package enum CheckoutFiles {
  package struct Failure: Error, Equatable {
    package let message: String
  }

  /// `name` (which may hold folders, `a/b.ts`) under `folder`, as a path inside `root`.
  package static func destination(_ name: String, in folder: String, root: String) -> Result<URL, Failure> {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = name.split(separator: "/", omittingEmptySubsequences: false)
    guard !name.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
      return .failure(Failure(message: "Enter a file name, such as notes.md or src/app.ts."))
    }
    guard !parts.contains(where: { $0.lowercased() == ".git" }) else {
      return .failure(Failure(message: "Walrus doesn't write inside .git."))
    }
    let base = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath()
    let start = folder.isEmpty ? base : base.appendingPathComponent(folder)
    let url = start.appendingPathComponent(name).standardizedFileURL
    // Judged where it really lands: a linked folder can lead out of the checkout. The parts
    // that don't exist yet can't be links, so the nearest folder that does decides.
    var existing = url.deletingLastPathComponent()
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
      existing.deleteLastPathComponent()
    }
    let real = existing.resolvingSymlinksInPath()
    guard real == base || FileReference.relativePath(of: real, inside: base) != nil else {
      return .failure(Failure(message: "That is outside this checkout."))
    }
    return .success(url)
  }

  /// Makes an empty file, and the folders on the way to it.
  package static func create(_ url: URL) throws(Failure) {
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch { throw Failure(message: "Couldn't make the folder: \(error.localizedDescription)") }
    // O_EXCL: the check and the creation are one step, and a dangling link counts as taken.
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
    guard fd >= 0 else {
      throw Failure(message: errno == EEXIST
        ? "\(url.lastPathComponent) already exists." : "Couldn't make the file: \(String(cString: strerror(errno)))")
    }
    close(fd)
  }

  /// Moves a file without replacing one. `renamex_np` with RENAME_EXCL refuses in the same
  /// step as it renames; a change of case alone is the same file, so it is allowed.
  package static func rename(_ from: URL, to dest: URL) throws(Failure) {
    // Compared where they really are: one can come through a linked folder and the other not.
    func real(_ url: URL) -> String {
      url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }
    guard real(from) != real(dest) else { return }
    var a = stat(), b = stat()
    let same = lstat(from.path, &a) == 0 && lstat(dest.path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
      && real(from).lowercased() == real(dest).lowercased()
    do {
      try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch { throw Failure(message: "Couldn't make the folder: \(error.localizedDescription)") }
    guard renamex_np(from.path, dest.path, same ? 0 : UInt32(RENAME_EXCL)) == 0 else {
      throw Failure(message: errno == EEXIST
        ? "\(dest.lastPathComponent) already exists." : "Couldn't rename: \(String(cString: strerror(errno)))")
    }
  }
}
