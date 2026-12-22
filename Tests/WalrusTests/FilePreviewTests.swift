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
    if case .image(let image) = FilePreview.read(url, displayPath: url.path).content {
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
}
