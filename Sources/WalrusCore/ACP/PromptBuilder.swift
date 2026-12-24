import Foundation

/// Builds the `session/prompt` content blocks for a message + attachments, honoring
/// what the agent advertised in `agentCapabilities.promptCapabilities`.
public struct PromptCapabilities: Sendable, Equatable {
  public var image: Bool
  public var embeddedContext: Bool
  public init(image: Bool = false, embeddedContext: Bool = false) {
    self.image = image
    self.embeddedContext = embeddedContext
  }
  public init(agentCapabilities caps: JSON?) {
    let p = caps?["promptCapabilities"] ?? caps?["prompt_capabilities"]
    image = p?["image"]?.bool == true
    embeddedContext = p?["embeddedContext"]?.bool == true || p?["embedded_context"]?.bool == true
  }
}

public enum PromptBuilder {
  /// Embedded text cap per file.
  public static let maxEmbeddedBytes = 200_000

  /// `elsewhere`: the agent is on another device. It gets a file's name, not where it is on
  /// this Mac, which is private and which it could mistake for a path of its own.
  public static func blocks(
    text: String, attachments: [Attachment], caps: PromptCapabilities, elsewhere: Bool = false
  ) -> [JSON] {
    var out: [JSON] = []
    var notes: [String] = []
    for a in attachments {
      let url = URL(fileURLWithPath: a.path)
      switch a.kind {
      case .image:
        // Regular files only, like `readText`: an `@foo.png` naming a FIFO must not block.
        if caps.image,
          let h = try? ClientFS.openRegularFile(a.path, followLinks: true),
          let data = try? h.readToEnd()
        {
          try? h.close()
          out.append(
            ["type": "image", "mimeType": .string(a.mimeType ?? mime(for: a.path)),
              "data": .string(data.base64EncodedString())])
        } else {
          out.append(link(a))
          if !caps.image { notes.append("\(a.name) (image; this agent can't take inline images, attached as a link)") }
        }
      case .file:
        if caps.embeddedContext, let text = readText(url) {
          out.append(
            ["type": "resource",
              "resource": [
                "uri": .string((elsewhere ? URL(fileURLWithPath: "/" + url.lastPathComponent) : url).absoluteString), "mimeType": .string(a.mimeType ?? "text/plain"),
                "text": .string(text),
              ]])
        } else {
          out.append(link(a))
        }
      }
    }
    // Text goes first so the agent reads the question before the context.
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var first: [JSON] = []
    if !body.isEmpty { first.append(["type": "text", "text": .string(body)]) }
    if !notes.isEmpty {
      first.append(["type": "text", "text": .string("Note: " + notes.joined(separator: "; "))])
    }
    return first + out
  }

  /// The attachments that `blocks` could only send as a link to the file. An agent on
  /// another device can't follow one.
  static func linkedNames(_ blocks: [JSON]) -> [String] {
    blocks.filter { $0["type"]?.string == "resource_link" }.compactMap { $0["name"]?.string }
  }

  static func link(_ a: Attachment) -> JSON {
    ["type": "resource_link", "uri": .string(URL(fileURLWithPath: a.path).absoluteString),
      "name": .string(a.name)]
  }

  /// UTF-8 text of a file, truncated to `maxEmbeddedBytes`. nil for binary/unreadable files.
  package static func readText(_ url: URL) -> String? {
    // Regular files only: a FIFO attached as a file would block in open(2) forever.
    guard let h = try? ClientFS.openRegularFile(url.path, followLinks: true) else { return nil }
    defer { try? h.close() }
    guard let data = try? h.read(upToCount: maxEmbeddedBytes + 1) else { return nil }
    let truncated = data.count > maxEmbeddedBytes
    var d = truncated ? data.prefix(maxEmbeddedBytes) : data
    if d.contains(0) { return nil }
    // A cut may land mid-codepoint; back off up to 3 bytes.
    var s = String(data: d, encoding: .utf8)
    var k = 0
    while s == nil, k < 3, !d.isEmpty { d = d.dropLast(); s = String(data: d, encoding: .utf8); k += 1 }
    guard var s else { return nil }
    if truncated { s += "\n… [truncated at \(maxEmbeddedBytes / 1000) KB]" }
    return s
  }

  public static func mime(for path: String) -> String {
    switch (path as NSString).pathExtension.lowercased() {
    case "png": "image/png"
    case "jpg", "jpeg": "image/jpeg"
    case "gif": "image/gif"
    case "webp": "image/webp"
    case "heic": "image/heic"
    case "svg": "image/svg+xml"
    case "pdf": "application/pdf"
    case "json": "application/json"
    case "md": "text/markdown"
    default: "text/plain"
    }
  }

  public static let imageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff",
  ]

  public static func isImage(path: String) -> Bool {
    imageExtensions.contains((path as NSString).pathExtension.lowercased())
  }

  /// Attachment for a path on disk (image or file).
  public static func attachment(path: String, name: String? = nil) -> Attachment {
    isImage(path: path)
      ? Attachment(kind: .image, path: path, name: name, mimeType: mime(for: path))
      : Attachment(kind: .file, path: path, name: name)
  }
}

/// `@path` mentions in composer text.
public enum Mentions {
  /// The mention being typed at `cursor` (UTF-16 offset): `@` at a word start with no
  /// whitespace between it and the cursor. `range` covers `@query`.
  public static func active(in text: String, cursor: Int) -> (range: NSRange, query: String)? {
    let ns = text as NSString
    guard cursor >= 0, cursor <= ns.length else { return nil }
    var i = cursor
    while i > 0 {
      let c = ns.character(at: i - 1)
      if c == 0x40 {  // @
        if i - 1 == 0 || isSpace(ns.character(at: i - 2)) {
          let r = NSRange(location: i - 1, length: cursor - (i - 1))
          return (r, ns.substring(with: NSRange(location: i, length: cursor - i)))
        }
        return nil
      }
      if isSpace(c) { return nil }
      i -= 1
    }
    return nil
  }

  /// Keep the rest of a mid-message draft intact. Reuse an existing space
  /// after the token so typing can continue immediately after the completion.
  package static func replacing(in text: String, cursor: Int, with path: String?) -> (text: String, cursor: Int)? {
    guard let token = active(in: text, cursor: cursor), let range = Range(token.range, in: text) else { return nil }
    let hasSpace = text[range.upperBound...].first == " "
    let replacement = path.map { "@" + $0 + (hasSpace ? "" : " ") } ?? ""
    let caret = token.range.location + replacement.utf16.count + (hasSpace && path != nil ? 1 : 0)
    return (text.replacingCharacters(in: range, with: replacement), caret)
  }

  /// All `@token`s in the text (without the @), in order, de-duplicated.
  public static func extract(_ text: String) -> [String] {
    var out: [String] = []
    for raw in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
      guard raw.hasPrefix("@"), raw.count > 1 else { continue }
      var t = String(raw.dropFirst())
      while let l = t.last, ",;:!?)]}\"'".contains(l) { t.removeLast() }
      if !t.isEmpty, !out.contains(t) { out.append(t) }
    }
    return out
  }

  /// Mentions that resolve to existing regular files under `cwd`.
  public static func resolve(_ text: String, cwd: String) -> [Attachment] {
    extract(text).compactMap { rel in
      let path = rel.hasPrefix("/") ? rel : (cwd as NSString).appendingPathComponent(rel)
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue
      else { return nil }
      return PromptBuilder.attachment(path: path, name: rel)
    }
  }

  private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x0A || c == 0x09 }
}
