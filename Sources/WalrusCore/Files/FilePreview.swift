import Foundation
import ImageIO

/// The editor's viewers read through one descriptor so a FIFO can't block a worker and a
/// growing file can't exceed the preview budget between the size check and the read.
package enum FilePreview {
  case text(String)
  /// `pixels` is the picture's own size, upright: the image may have been scaled down.
  case image(CGImage, pixels: CGSize)
  /// The file's bytes, not mapped: a PDF rewritten while it is shown would pull a mapping away.
  case pdf(Data)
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
    let viewer = FileViewer.of(displayPath), asImage = viewer == .image
    let asCSV = CSVTable.isCSV(displayPath)
    let limit = asImage ? 64 * 1024 * 1024 : viewer == .pdf ? 256 * 1024 * 1024 : (asCSV ? ScratchFile.maxDocumentBytes : 512_000)
    let tooLarge = FilePreview.unavailable("File is too large to show here")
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
      return (.image(image, pixels: pixels(of: source, shownAs: image)), size)
    }
    if viewer == .pdf { return (.pdf(data), size) }
    guard !data.prefix(4096).contains(0) else { return (.unavailable("Binary file"), size) }
    let source = asCSV ? CSVTable.source(from: data) : String(data: data, encoding: .utf8)
    guard let text = source else { return (.unavailable("Non-UTF-8 text file"), size) }
    return (.text(text), size)
  }

  /// The size in the file, turned the way `image` came out: whether an orientation is applied
  /// depends on the format, so the picture itself says.
  private static func pixels(of source: CGImageSource, shownAs image: CGImage) -> CGSize {
    guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? CGFloat, let height = info[kCGImagePropertyPixelHeight] as? CGFloat
    else { return CGSize(width: image.width, height: image.height) }
    let turned = (width > height) != (image.width > image.height) && width != height
    return turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
  }
}
