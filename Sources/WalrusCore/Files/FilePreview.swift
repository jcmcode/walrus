import Foundation
import ImageIO

/// Reads through one descriptor, so a FIFO can't block a worker and a growing file can't exceed the
/// budget between the size check and the read.
package enum FilePreview {
  case text(String)
  /// `pixels` is the picture's own size, upright: the image may be scaled down.
  case image(CGImage, pixels: CGSize)
  /// Not mapped: a PDF rewritten while shown would pull a mapping away.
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
      // A compressed photo can expand to hundreds of MB: decode only the first frame, at a bounded
      // size, with its orientation applied.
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
    if !asCSV, data.prefix(4096).contains(0) { return (.unavailable("Binary file"), size) }
    guard let text = decodeText(data, csv: asCSV) else { return (.unavailable("Non-UTF-8 text file"), size) }
    return (.text(text), size)
  }

  /// Decodes UTF-8 text from file bytes, rejecting non-CSV binary files (NUL in the first 4 KB).
  package static func decodeText(_ data: Data, csv: Bool) -> String? {
    if !csv, data.prefix(4096).contains(0) { return nil }
    return csv ? CSVTable.source(from: data) : String(data: data, encoding: .utf8)
  }

  /// Reads up to `limit` bytes from a regular file without blocking on FIFOs or special files.
  package static func readRegularData(_ url: URL, limit: Int) -> Data? {
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) <= limit else { return nil }
    guard let data = try? handle.read(upToCount: limit + 1) ?? Data(), data.count <= limit else { return nil }
    return data
  }

  /// Resolves a Markdown image `src` to a local file path, allowing `file://` URLs.
  package static func localImagePath(_ src: String, cwd: String) -> String? {
    if let range = src.range(of: "://") {
      let scheme = src[..<range.lowerBound].lowercased()
      guard scheme == "file", let url = URL(string: src) else { return nil }
      let path = url.path
      return path.isEmpty ? nil : URL(fileURLWithPath: path).standardizedFileURL.path
    }
    if src.lowercased().hasPrefix("data:") { return nil }
    return FileReference.resolve(FileReference.markdownPath(src), cwd: cwd)?.absolutePath
  }

  /// Point size of encoded image data using its DPI metadata when present (Retina screenshots are 144 dpi).
  package static func imagePointSize(of data: Data, pixelSize: CGSize) -> CGSize {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return pixelSize }
    let dpiX = (info[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 0
    let dpiY = (info[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 0
    guard dpiX > 0, dpiY > 0 else { return pixelSize }
    return CGSize(width: pixelSize.width * 72.0 / dpiX, height: pixelSize.height * 72.0 / dpiY)
  }

  /// Decodes a bounded raster image thumbnail (up to 4096 px) with EXIF orientation and DPI point size.
  package static func decodeImageThumbnail(from data: Data) -> (image: CGImage, pointSize: CGSize)? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: 4096,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { return nil }
    let rawPixels = pixels(of: source, shownAs: image)
    return (image, imagePointSize(of: data, pixelSize: rawPixels))
  }

  /// Turned the way `image` came out: whether an orientation is applied depends on the format.
  private static func pixels(of source: CGImageSource, shownAs image: CGImage) -> CGSize {
    guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? CGFloat, let height = info[kCGImagePropertyPixelHeight] as? CGFloat
    else { return CGSize(width: image.width, height: image.height) }
    let turned = (width > height) != (image.width > image.height) && width != height
    return turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
  }
}
