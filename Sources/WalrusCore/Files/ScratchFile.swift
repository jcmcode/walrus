import Darwin
import Foundation

public enum ScratchFile {
  /// An atomic write can replace the destination's inode. Check both identities afterwards
  /// so saving a note through another name for the same file keeps the saved document.
  public static func saveAs(_ text: String, to destination: URL, movingNoteFrom source: URL?) throws {
    try text.write(to: destination, atomically: true, encoding: .utf8)
    guard let source else { return }
    var original = stat()
    var saved = stat()
    guard stat(source.path, &original) == 0, stat(destination.path, &saved) == 0,
      original.st_dev != saved.st_dev || original.st_ino != saved.st_ino
    else { return }
    _ = unlink(source.path)
  }
}
