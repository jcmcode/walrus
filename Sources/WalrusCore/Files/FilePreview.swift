import Foundation
import ImageIO

/// The Files panel reads through one descriptor so a FIFO can't block a worker and a
/// growing file can't exceed the preview budget between the size check and the read.
package enum FilePreview {
  case text(String)
  case image(CGImage)
  case unavailable(String)

  package static func read(_ url: URL, displayPath: String) -> (content: FilePreview, bytes: Int) {
    guard !Task.isCancelled else { return (.unavailable("Preview cancelled"), 0) }
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return (.unavailable("Could not read file"), 0) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0 else { return (.unavailable("Could not read file"), 0) }
    let size = Int(info.st_size)
    guard info.st_mode & S_IFMT == S_IFREG else { return (.unavailable("Not a regular file"), size) }
    let asImage = PromptBuilder.isImage(path: displayPath)
    let asCSV = CSVTable.isCSV(displayPath)
    let limit = asImage ? 64 * 1024 * 1024 : (asCSV ? ScratchFile.maxDocumentBytes : 512_000)
    let tooLarge = FilePreview.unavailable("File is too large to preview inline")
    guard size <= limit else { return (tooLarge, size) }
    let data: Data
    do { data = try handle.read(upToCount: limit + 1) ?? Data() }
    catch { return (.unavailable("Unable to read file contents"), size) }
    guard data.count <= limit else { return (tooLarge, data.count) }

    if asImage {
      guard !Task.isCancelled else { return (.unavailable("Preview cancelled"), size) }
      // A compressed photo can expand to hundreds of MB. Decode just the first frame
      // at a bounded size and apply its orientation before handing it to the UI.
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: 4096,
      ]
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      else { return (.unavailable("Could not decode image"), size) }
      return (.image(image), size)
    }
    guard !data.prefix(4096).contains(0) else { return (.unavailable("Binary file"), size) }
    let source = asCSV ? CSVTable.source(from: data) : String(data: data, encoding: .utf8)
    guard let text = source else { return (.unavailable("Non-UTF-8 text file"), size) }
    return (.text(text), size)
  }
}
