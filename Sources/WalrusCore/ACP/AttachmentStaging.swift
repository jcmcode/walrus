import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns pasted / dropped content into `Attachment`s. Raw image data has no path, so it is written
/// to `Paths.attachmentsDir` first.
///
/// Does file I/O and image transcoding; call it off the main thread.
public enum AttachmentStaging {
  /// Skips directories (an agent can't take one as a prompt block) and missing files.
  ///
  /// Images are copied into `imageDir`: a drag from the screenshot thumbnail or a browser is a
  /// temporary file gone by the time you send, and the transcript should keep its thumbnail. Other
  /// files stay by path, since the agent may want to edit the real thing.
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
      // A format agents take as-is can still go by its original path; one that couldn't be
      // converted would reach the agent as a wrong type.
      return inlineImageExtensions.contains((path as NSString).pathExtension.lowercased())
        ? PromptBuilder.attachment(path: path) : nil
    }
  }

  private static func exists(_ url: URL, isDirectory wantDir: Bool) -> Bool {
    guard url.isFileURL else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.standardizedFileURL.path, isDirectory: &isDir)
      && isDir.boolValue == wantDir
  }

  public static func isAttachableFile(_ url: URL) -> Bool { exists(url, isDirectory: false) }

  /// It can't be a prompt block, so a drop puts its path in the message.
  public static func isFolder(_ url: URL) -> Bool { exists(url, isDirectory: true) }

  /// `@path/` for a folder inside `cwd` (relative, so it holds in any worktree of the project), the
  /// full path otherwise. A path with a space is quoted, since a mention ends at the first space.
  public static func folderMentions(_ folders: [URL], cwd: String) -> String {
    let base = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
    return folders.map { folder in
      let inside = FileReference.relativePath(of: folder.standardizedFileURL.resolvingSymlinksInPath(), inside: base)
      let path = (inside ?? folder.standardizedFileURL.path) + "/"
      if path.contains(where: \.isWhitespace) { return "`\(path)` " }
      return (inside == nil ? path : "@" + path) + " "
    }.joined()
  }

  /// Anything else (HEIC, TIFF, BMP) is converted to PNG.
  static let inlineImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

  /// Only clean up a folder this operation created, even if a generated name collides.
  private static func copyDirectory(in dir: URL) throws -> URL {
    let fm = FileManager.default
    let sub = dir.appendingPathComponent(String(UUID().uuidString.prefix(8)).lowercased())
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: sub, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return sub
  }

  /// `dir/<random>/<original name>`: keeps the name without colliding.
  private static func copyImage(_ path: String, into dir: URL) -> String? {
    guard let sub = try? copyDirectory(in: dir) else { return nil }
    let name = (path as NSString).lastPathComponent
    let ext = (name as NSString).pathExtension.lowercased()
    do {
      if inlineImageExtensions.contains(ext) {
        let dest = sub.appendingPathComponent(name)
        try PrivateFile.copy(from: path, to: dest)
        return dest.path
      }
      let dest = sub.appendingPathComponent((name as NSString).deletingPathExtension + ".png")
      guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let png = pngData(src)
      else { throw CocoaError(.fileReadCorruptFile) }
      try PrivateFile.write(png, to: dest, replacing: false)
      return dest.path
    } catch {
      try? FileManager.default.removeItem(at: sub)
      return nil
    }
  }

  /// Formats agents take inline pass through; anything else is re-encoded as PNG. nil if the bytes
  /// aren't a readable image.
  public static func normalized(_ data: Data, typeIdentifier: String) -> (data: Data, ext: String)? {
    let type = UTType(typeIdentifier)
    for (t, ext) in [(UTType.png, "png"), (.jpeg, "jpeg"), (.gif, "gif"), (.webP, "webp")]
    where type?.conforms(to: t) == true {
      return (data, ext)
    }
    guard let src = CGImageSourceCreateWithData(data as CFData, nil), let png = pngData(src) else { return nil }
    return (png, "png")
  }

  /// PNG with the EXIF orientation applied: a portrait iPhone HEIC stores its pixels sideways.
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

  /// `ext` matches the data ("png", "jpeg", …).
  public static func stage(
    imageData data: Data, ext: String = "png", in dir: URL = Paths.attachmentsDir,
    now: Date = Date()
  ) throws -> Attachment {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let stamp = f.string(from: now)
    let short = UUID().uuidString.prefix(6).lowercased()
    let url = dir.appendingPathComponent("Image \(stamp) \(short).\(ext)")
    try PrivateFile.write(data, to: url, replacing: false)
    return Attachment(
      kind: .image, path: url.path, name: "Image \(stamp).\(ext)",
      mimeType: PromptBuilder.mime(for: url.path))
  }

  /// Deletes an unsent attachment's file only if staging created it under `dir`, with its per-copy
  /// folder. The user's own files are never touched.
  public static func discard(_ a: Attachment, dir: URL = Paths.attachmentsDir) {
    guard let (root, path) = stagedPath(a, dir: dir) else { return }
    let fm = FileManager.default
    try? fm.removeItem(atPath: path)
    let parent = (path as NSString).deletingLastPathComponent
    if parent + "/" != root, (try? fm.contentsOfDirectory(atPath: parent))?.isEmpty == true {
      try? fm.removeItem(atPath: parent)
    }
  }

  /// Nil for a file staging didn't make.
  private static func stagedPath(_ a: Attachment, dir: URL) -> (root: String, path: String)? {
    let root = dir.standardizedFileURL.path + "/"
    let path = URL(fileURLWithPath: a.path).standardizedFileURL.path
    return path.hasPrefix(root) ? (root, path) : nil
  }

  /// A sent message's attachment for the tray again. A staged file is copied, because taking it out
  /// of the tray deletes it and the message still shows it. Nil when it can't be copied.
  public static func reused(_ a: Attachment, dir: URL = Paths.attachmentsDir) -> Attachment? {
    guard let (_, path) = stagedPath(a, dir: dir) else {
      return Attachment(kind: a.kind, path: a.path, name: a.name, mimeType: a.mimeType)
    }
    guard let sub = try? copyDirectory(in: dir) else { return nil }
    let copy = sub.appendingPathComponent((path as NSString).lastPathComponent)
    do {
      try PrivateFile.copy(from: path, to: copy)
    } catch {
      try? FileManager.default.removeItem(at: sub)
      return nil
    }
    return Attachment(kind: a.kind, path: copy.path, name: a.name, mimeType: a.mimeType)
  }

  /// `existing` plus any of `new` whose path isn't attached yet. Copied images get fresh paths, so
  /// the same picture dropped twice shows twice.
  public static func merge(_ existing: [Attachment], _ new: [Attachment]) -> [Attachment] {
    var out = existing
    var seen = Set(existing.map(\.path))
    for a in new where seen.insert(a.path).inserted { out.append(a) }
    return out
  }
}
