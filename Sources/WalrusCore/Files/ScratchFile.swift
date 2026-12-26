import Darwin
import Foundation

public enum ScratchFile {
  /// Shared by the CSV inspector and its document editor.
  package static let maxDocumentBytes = 4_000_000

  /// Resolves the final write target and returns a refusal message when saving must not proceed.
  package static func writeRefusal(to destination: URL, expectedTarget: URL? = nil) -> String? {
    let target = resolvedTarget(for: destination)
    if let expectedTarget, target != expectedTarget {
      return "The file now points to a different location. Reopen it or use Save As."
    }
    var entry = stat()
    if lstat(target.path, &entry) == 0, entry.st_mode & S_IFMT != S_IFREG {
      return "The destination must be a regular file or a link to one."
    }
    return nil
  }

  private static func resolvedTarget(for destination: URL) -> URL {
    let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
    return parent.appendingPathComponent(destination.lastPathComponent).resolvingSymlinksInPath()
  }

  /// Atomic replacement must happen at a link's target. Compare it with the one the editor read, so
  /// a retargeted link cannot redirect an in-place save.
  @discardableResult
  package static func write(_ text: String, to destination: URL, expectedTarget: URL? = nil) throws -> URL {
    let target = resolvedTarget(for: destination)
    if let refusal = writeRefusal(to: destination, expectedTarget: expectedTarget) {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: refusal])
    }
    try text.write(to: target, atomically: true, encoding: .utf8)
    return target
  }

  /// An atomic write can replace the destination's inode. Check both identities afterwards, so
  /// saving a note through another name for the same file keeps the saved document.
  public static func saveAs(_ text: String, to destination: URL, movingNoteFrom source: URL?) throws {
    try write(text, to: destination)
    guard let source else { return }
    var original = stat()
    var saved = stat()
    guard stat(source.path, &original) == 0, stat(destination.path, &saved) == 0,
      original.st_dev != saved.st_dev || original.st_ino != saved.st_ino
    else { return }
    _ = unlink(source.path)
  }
}
