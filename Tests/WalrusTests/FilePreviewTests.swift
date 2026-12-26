import CoreGraphics
import Foundation
import ImageIO
import WalrusCore

func filePreviewTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-preview-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }

  // An oriented, wide image exercises both the display-size cap and EXIF transform.
  let bitmap = CGContext(data: nil, width: 8192, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  let input = bitmap.makeImage()!
  for type in ["public.jpeg", "public.png"] {
    let url = dir.appendingPathComponent(type)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, input, [kCGImagePropertyOrientation: 6] as CFDictionary)
    t.expect(CGImageDestinationFinalize(dest))
    if case .image(let image, let pixels) = FilePreview.read(url, displayPath: url.path).content {
      // Its own size, not the one it was scaled to, and turned the same way.
      t.eq(max(pixels.width, pixels.height), 8192)
      t.eq(pixels.width > pixels.height, image.width > image.height)
      t.eq(max(image.width, image.height), 4096)
      if type == "public.jpeg" { t.eq(image.height, 4096) }
    } else { t.fail("Could not preview \(type)") }
  }

  let path = dir.appendingPathComponent("screen.png")
  try Data("incomplete".utf8).write(to: path)
  if case .unavailable(let error) = FilePreview.read(path, displayPath: path.path).content {
    t.eq(error, "Could not decode image")
  } else { t.fail("Corrupt image opened") }
  if case .text(let text) = FilePreview.read(path, displayPath: "source.txt").content {
    t.eq(text, "incomplete")
  } else { t.fail("Text preview failed") }

  let pdf = dir.appendingPathComponent("report.PDF")
  let pdfBytes = Data("%PDF-1.4\n".utf8) + Data([0, 0xff, 0xfe])
  try pdfBytes.write(to: pdf)
  if case .pdf(let data) = FilePreview.read(pdf, displayPath: pdf.path).content {
    t.eq(data, pdfBytes)
  } else { t.fail("PDF read as text") }

  t.eq(FileViewer.of("a/Shot.PNG"), .image)
  t.eq(FileViewer.of("icon.icns"), .image)
  t.eq(FileViewer.of("a.b/report.pdf"), .pdf)
  for text in ["logo.svg", "main.swift", "png", "shot.png.txt", "Makefile"] { t.expect(FileViewer.of(text) == nil, text) }
  t.expect(FileViewer.isSVG("art/Logo.SVG") && !FileViewer.isSVG("svg"))

  // The inspector must preserve CSV source bytes and accept files above the text preview cap.
  let csv = dir.appendingPathComponent("large.csv")
  let csvBytes = Data(("\u{feff}name,value\r\n" + String(repeating: "a,b\r\n", count: 105_000)).utf8)
  try csvBytes.write(to: csv)
  if case .text(let text) = FilePreview.read(csv, displayPath: csv.path).content {
    t.expect(text.utf8.elementsEqual(csvBytes))
  } else { t.fail("CSV preview failed above the plain-text limit") }

  let fifo = dir.appendingPathComponent("pipe.png")
  t.eq(mkfifo(fifo.path, 0o600), 0)
  if case .unavailable(let message) = FilePreview.read(fifo, displayPath: fifo.path).content {
    t.eq(message, "Not a regular file")
  } else { t.fail("Preview accepted a FIFO") }

  // Non-CSV binary detection rejects NUL bytes even when valid UTF-8.
  let nulText = Data("hello\0world".utf8)
  t.expect(FilePreview.decodeText(nulText, csv: false) == nil, "non-CSV NUL bytes rejected")
  t.expect(FilePreview.decodeText(nulText, csv: true) == nil, "CSV NUL bytes rejected")
  t.eq(FilePreview.decodeText(Data("hello\nworld".utf8), csv: false), "hello\nworld")

  // Regular-file bounded read rejects FIFOs and oversized files.
  t.expect(FilePreview.readRegularData(fifo, limit: 1024) == nil, "readRegularData rejected FIFO")
  let small = dir.appendingPathComponent("small.svg")
  try Data("<svg/>".utf8).write(to: small)
  t.eq(FilePreview.readRegularData(small, limit: 1024), Data("<svg/>".utf8))
  t.expect(FilePreview.readRegularData(small, limit: 3) == nil, "readRegularData enforced limit")

  // Local Markdown image path resolution allows file:// URLs and colon-containing filenames.
  let fileURL = URL(fileURLWithPath: small.path).absoluteString
  t.eq(FilePreview.localImagePath(fileURL, cwd: dir.path), small.standardizedFileURL.path)
  t.eq(FilePreview.localImagePath("small.svg", cwd: dir.path), small.standardizedFileURL.path)
  t.eq(FilePreview.localImagePath("chart:1.png", cwd: dir.path), dir.appendingPathComponent("chart:1.png").standardizedFileURL.path)
  t.expect(FilePreview.localImagePath("https://example.com/a.png", cwd: dir.path) == nil)
  t.expect(FilePreview.localImagePath("data:image/png;base64,abc", cwd: dir.path) == nil)

  // Retina DPI metadata scales point size while keeping thumbnail decoding bounded.
  let retinaURL = dir.appendingPathComponent("retina.png")
  let retinaDest = CGImageDestinationCreateWithURL(retinaURL as CFURL, "public.png" as CFString, 1, nil)!
  let smallBitmap = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
  CGImageDestinationAddImage(retinaDest, smallBitmap, [
    kCGImagePropertyDPIWidth: 144.0,
    kCGImagePropertyDPIHeight: 144.0,
  ] as CFDictionary)
  t.expect(CGImageDestinationFinalize(retinaDest))
  if let retinaData = FilePreview.readRegularData(retinaURL, limit: 1024 * 1024),
    let (_, pointSize) = FilePreview.decodeImageThumbnail(from: retinaData)
  {
    t.eq(pointSize.width, 200)
    t.eq(pointSize.height, 100)
  } else { t.fail("Could not decode retina thumbnail") }
}
