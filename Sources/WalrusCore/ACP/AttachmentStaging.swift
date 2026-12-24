import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns pasted / dropped content into `Attachment`s for the composer tray.
///
/// Files that already exist on disk are attached by path. Raw image data (a
/// screenshot on the clipboard, an image dragged out of a browser) has no path, so
/// it is written to `Paths.attachmentsDir` first: the agent reads it from there at
/// send time and the transcript keeps showing the thumbnail after a relaunch.
///
/// Everything here does file I/O and image transcoding; call it off the main thread.
public enum AttachmentStaging {
  /// Attachments for dropped / pasted file URLs. Directories and missing files are
  /// skipped (an agent can't take a folder as a prompt block).
  ///
  /// Images are copied into `imageDir`: a drag from the screenshot thumbnail or a
  /// browser hands over a temporary file that is gone by the time you hit send, and the
  /// transcript should keep its thumbnail even if the original is moved later. Other
  /// files stay by path, since the agent may well want to read or edit the real thing.
  public static func attachments(for urls: [URL], imageDir: URL? = Paths.attachmentsDir) -> [Attachment] {
    urls.compactMap { url in
      guard isAttachableFile(url) else { return nil }
      let path = url.standardizedFileURL.path
      guard PromptBuilder.isImage(path: path), let imageDir else {
        return PromptBuilder.attachment(path: path)
      }
      if let copy = copyImage(path, into: imageDir) {
        return Attachment(
          kind: .image, path: copy, name: (copy as NSString).lastPathComponent,
          mimeType: PromptBuilder.mime(for: copy))
      }
      // A format agents take as-is can still go by its original path; anything that
      // needed converting and couldn't be would only reach the agent as a wrong type.
      return inlineImageExtensions.contains((path as NSString).pathExtension.lowercased())
        ? PromptBuilder.attachment(path: path) : nil
    }
  }

  /// An existing regular file (not a folder, not a web URL).
  public static func isAttachableFile(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.standardizedFileURL.path, isDirectory: &isDir)
      && !isDir.boolValue
  }

  /// An existing folder. It can't be a prompt block, so a drop puts its path in the message.
  public static func isFolder(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.standardizedFileURL.path, isDirectory: &isDir) && isDir.boolValue
  }

  /// What dropped folders add to the message: `@path/` for one inside `cwd` (relative, so it
  /// still holds in a worktree of the same project), the full path for any other. A path with
  /// a space in it is quoted, since a mention ends at the first space.
  public static func folderMentions(_ folders: [URL], cwd: String) -> String {
    let base = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
    return folders.map { folder in
      let inside = FileReference.relativePath(of: folder.standardizedFileURL.resolvingSymlinksInPath(), inside: base)
      let path = (inside ?? folder.standardizedFileURL.path) + "/"
      if path.contains(where: \.isWhitespace) { return "`\(path)` " }
      return (inside == nil ? path : "@" + path) + " "
    }.joined()
  }

  /// Formats agents take inline; anything else (HEIC, TIFF, BMP) is converted to PNG.
  static let inlineImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

  /// `dir/<random>/<original name>`, so the copy keeps its name without colliding.
  private static func copyImage(_ path: String, into dir: URL) -> String? {
    let fm = FileManager.default
    let sub = dir.appendingPathComponent(String(UUID().uuidString.prefix(8)).lowercased())
    let name = (path as NSString).lastPathComponent
    let ext = (name as NSString).pathExtension.lowercased()
    do {
      try fm.createDirectory(at: sub, withIntermediateDirectories: true)
      if inlineImageExtensions.contains(ext) {
        let dest = sub.appendingPathComponent(name)
        try fm.copyItem(atPath: path, toPath: dest.path)
        return dest.path
      }
      let dest = sub.appendingPathComponent((name as NSString).deletingPathExtension + ".png")
      guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let png = pngData(src)
      else { throw CocoaError(.fileReadCorruptFile) }
      try png.write(to: dest, options: .atomic)
      return dest.path
    } catch {
      try? fm.removeItem(at: sub)
      return nil
    }
  }

  /// Image bytes in a format agents take inline, plus its file extension.
  /// PNG / JPEG / GIF / WebP pass through; anything else (TIFF on the clipboard, HEIC)
  /// is re-encoded as PNG. nil if the bytes aren't a readable image.
  public static func normalized(_ data: Data, typeIdentifier: String) -> (data: Data, ext: String)? {
    let type = UTType(typeIdentifier)
    for (t, ext) in [(UTType.png, "png"), (.jpeg, "jpeg"), (.gif, "gif"), (.webP, "webp")]
    where type?.conforms(to: t) == true {
      return (data, ext)
    }
    guard let src = CGImageSourceCreateWithData(data as CFData, nil), let png = pngData(src) else { return nil }
    return (png, "png")
  }

  /// PNG of the first image in `src`, with its EXIF orientation applied: a portrait
  /// iPhone HEIC stores its pixels sideways, and a plain re-encode would send it that way.
  static func pngData(_ src: CGImageSource) -> Data? {
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
    let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1),
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }

  /// Writes image bytes into `dir` and returns an image attachment for the file.
  /// `ext` is the file extension matching the data ("png", "jpeg", …).
  public static func stage(
    imageData data: Data, ext: String = "png", in dir: URL = Paths.attachmentsDir,
    now: Date = Date()
  ) throws -> Attachment {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let stamp = f.string(from: now)
    let short = UUID().uuidString.prefix(6).lowercased()
    let url = dir.appendingPathComponent("Image \(stamp) \(short).\(ext)")
    try data.write(to: url, options: .atomic)
    return Attachment(
      kind: .image, path: url.path, name: "Image \(stamp).\(ext)",
      mimeType: PromptBuilder.mime(for: url.path))
  }

  /// Deletes an unsent attachment's file if (and only if) staging created it under `dir`,
  /// along with the per-copy folder it sat in. The user's own files are never touched.
  public static func discard(_ a: Attachment, dir: URL = Paths.attachmentsDir) {
    let root = dir.standardizedFileURL.path + "/"
    let path = URL(fileURLWithPath: a.path).standardizedFileURL.path
    guard path.hasPrefix(root) else { return }
    let fm = FileManager.default
    try? fm.removeItem(atPath: path)
    let parent = (path as NSString).deletingLastPathComponent
    if parent + "/" != root, (try? fm.contentsOfDirectory(atPath: parent))?.isEmpty == true {
      try? fm.removeItem(atPath: parent)
    }
  }

  /// `existing` plus any of `new` whose path isn't attached yet, in order.
  /// (Copied images get fresh paths, so the same picture dropped twice shows twice;
  /// that's visible in the tray and one click to remove.)
  public static func merge(_ existing: [Attachment], _ new: [Attachment]) -> [Attachment] {
    var out = existing
    var seen = Set(existing.map(\.path))
    for a in new where seen.insert(a.path).inserted { out.append(a) }
    return out
  }
}
