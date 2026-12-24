import AppKit
import Foundation
import ImageIO
import WalrusCore

func chatAttachmentTests(_ t: T) throws {
  let dir = NSTemporaryDirectory() + "walrus-chat-\(UUID().uuidString)"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let txt = dir + "/a.swift"
  try "let x = 1\n".write(toPath: txt)
  let png = dir + "/p.png"
  try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: png))

  let file = PromptBuilder.attachment(path: txt, name: "a.swift")
  let img = PromptBuilder.attachment(path: png)
  t.eq(file.kind, .file)
  t.eq(img.kind, .image)
  t.eq(img.mimeType, "image/png")

  // capabilities parsing
  let caps = PromptCapabilities(
    agentCapabilities: ["promptCapabilities": ["image": true, "embeddedContext": true]])
  t.eq(caps, PromptCapabilities(image: true, embeddedContext: true))
  t.eq(PromptCapabilities(agentCapabilities: nil), PromptCapabilities())

  // full capabilities: text first, image inline, file embedded
  let b = PromptBuilder.blocks(text: "look", attachments: [img, file], caps: caps)
  t.eq(b.count, 3)
  t.eq(b[0]["type"]?.string, "text")
  t.eq(b[1]["type"]?.string, "image")
  t.eq(b[1]["mimeType"]?.string, "image/png")
  t.eq(b[1]["data"]?.string, Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())
  t.eq(b[2]["type"]?.string, "resource")
  t.eq(b[2]["resource"]?["text"]?.string, "let x = 1\n")
  t.eq(b[2]["resource"]?["uri"]?.string, URL(fileURLWithPath: txt).absoluteString)
  t.eq(b[2]["resource"]?["mimeType"]?.string, "text/plain")

  // no image support: link + note; no embeddedContext: link
  let b2 = PromptBuilder.blocks(
    text: "look", attachments: [img, file], caps: PromptCapabilities(image: false, embeddedContext: false))
  t.eq(b2.map { $0["type"]?.string ?? "" }, ["text", "text", "resource_link", "resource_link"])
  t.expect(b2[1]["text"]?.string?.contains("p.png") == true)
  t.eq(b2[3]["name"]?.string, "a.swift")

  // text cap
  let big = dir + "/big.txt"
  try String(repeating: "x", count: PromptBuilder.maxEmbeddedBytes + 500).write(toPath: big)
  let b3 = PromptBuilder.blocks(
    text: "", attachments: [PromptBuilder.attachment(path: big)], caps: caps)
  t.eq(b3.count, 1)
  let embedded = b3[0]["resource"]?["text"]?.string ?? ""
  t.expect(embedded.count < PromptBuilder.maxEmbeddedBytes + 100 && embedded.contains("truncated"))

  // binary file falls back to link
  let bin = dir + "/b.bin"
  try Data([1, 0, 2]).write(to: URL(fileURLWithPath: bin))
  let b4 = PromptBuilder.blocks(text: "x", attachments: [PromptBuilder.attachment(path: bin)], caps: caps)
  t.eq(b4[1]["type"]?.string, "resource_link")

  // ChatItem persistence is additive
  let item = ChatItem(kind: .user, text: "hi", attachments: [file])
  let data = try JSONEncoder().encode(item)
  t.eq(try JSONDecoder().decode(ChatItem.self, from: data).attachments, [file])
  let old = #"{"id":"1","kind":"user","text":"x","date":0}"#
  t.eq(try JSONDecoder().decode(ChatItem.self, from: Data(old.utf8)).attachments, nil)
}

func chatMentionTests(_ t: T) throws {
  let a = Mentions.active(in: "fix @src/ma", cursor: 11)
  t.eq(a?.query, "src/ma")
  t.eq(a?.range, NSRange(location: 4, length: 7))
  t.eq(Mentions.active(in: "@", cursor: 1)?.query, "")
  t.eq(Mentions.active(in: "mail me@example.com", cursor: 19)?.query, nil)  // not at word start
  t.expect(Mentions.active(in: "see @a b", cursor: 8) == nil)  // whitespace after the mention
  t.eq(Mentions.active(in: "a @b c", cursor: 4)?.query, "b")  // cursor mid-text
  let mid = Mentions.replacing(in: "🧪 @sr then @other", cursor: 6, with: "src/main")
  t.eq(mid?.text, "🧪 @src/main then @other")
  t.eq(mid?.cursor, "🧪 @src/main ".utf16.count)
  t.eq(Mentions.replacing(in: "@a\nkeep", cursor: 2, with: nil)?.text, "\nkeep")
  t.eq(Mentions.replacing(in: "hi @x", cursor: 5, with: "x")?.text, "hi @x ")
  t.expect(Mentions.replacing(in: "x@y", cursor: 3, with: "z") == nil)
  t.eq(Mentions.extract("look at @a/b.swift, and @c.md. @a/b.swift"), ["a/b.swift", "c.md."])
  t.eq(Mentions.extract("email me@example.com"), [])

  let dir = NSTemporaryDirectory() + "walrus-mention-\(UUID().uuidString)"
  try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try "x".write(toPath: dir + "/sub/f.txt")
  let r = Mentions.resolve("read @sub/f.txt and @nope.txt and @sub", cwd: dir)
  t.eq(r.count, 1)
  t.eq(r.first?.name, "sub/f.txt")
  t.eq(r.first?.path, dir + "/sub/f.txt")
}

func chatMarkdownTests(_ t: T) throws {
  let lines = ["| Name | Qty | Note |", "|:-----|----:|:----:|", "| a | 1 | `x|y` |", "| b | 2 |", "", "after"]
  let r = MarkdownTable.parse(lines, start: 0)
  t.eq(r?.consumed, 4)
  t.eq(r?.table.header, ["Name", "Qty", "Note"])
  t.eq(r?.table.aligns, [.left, .right, .center])
  t.eq(r?.table.rows[0], ["a", "1", "`x|y`"])
  t.eq(r?.table.rows[1], ["b", "2", ""])
  // Only `\|` is unescaped at the cell stage; other escapes stay for the inline parser.
  t.eq(MarkdownTable.cells("| \\*x\\* | a\\|b | c\\\\ |"), ["\\*x\\*", "a|b", "c\\\\"])
  t.eq(MarkdownTable.cells("| a \\_b\\_ | `x|y` |"), ["a \\_b\\_", "`x|y`"])
  t.expect(MarkdownTable.parse(["a | b", "not a delimiter"], start: 0) == nil)
  t.expect(MarkdownTable.parse(["just text", "|---|"], start: 0) == nil)
  // delimiter column count must match
  t.expect(MarkdownTable.parse(["| a | b |", "|---|"], start: 0) == nil)
}

func chatHighlightTests(_ t: T) throws {
  func kinds(_ code: String, _ lang: String) -> [(SyntaxHighlighter.Kind, String)] {
    SyntaxHighlighter.tokenize(code, lang: lang).map { ($0.kind, $0.text) }
  }
  let sw = SyntaxHighlighter.tokenize("let n = 42 // hi\nprint(\"a\\\"b\")", lang: "swift")
  t.eq(sw.map(\.text).joined(), "let n = 42 // hi\nprint(\"a\\\"b\")")  // lossless
  t.expect(sw.contains(.init(.keyword, "let")))
  t.expect(sw.contains(.init(.number, "42")))
  t.expect(sw.contains(.init(.comment, "// hi")))
  t.expect(sw.contains(.init(.function, "print")))
  t.expect(sw.contains(.init(.string, "\"a\\\"b\"")))

  let py = SyntaxHighlighter.tokenize("def f(x):\n    '''doc'''  # c\n    return 1.5", lang: "python")
  t.expect(py.contains(.init(.keyword, "def")))
  t.expect(py.contains(.init(.string, "'''doc'''")))
  t.expect(py.contains(.init(.comment, "# c")))
  t.expect(py.contains(.init(.number, "1.5")))

  let ts = SyntaxHighlighter.tokenize("const s = `a${b}`; /* c */ class Foo {}", lang: "ts")
  t.expect(ts.contains(.init(.string, "`a${b}`")))
  t.expect(ts.contains(.init(.comment, "/* c */")))
  t.expect(ts.contains(.init(.type, "Foo")))

  let js = SyntaxHighlighter.tokenize("{\"k\": [true, 1e3, \"v\"]}", lang: "json")
  t.expect(js.contains(.init(.keyword, "true")))
  t.expect(js.contains(.init(.string, "\"k\"")))

  // unterminated string / unknown language stay lossless
  t.eq(SyntaxHighlighter.tokenize("say \"oops", lang: "go").map(\.text).joined(), "say \"oops")
  t.eq(kinds("whatever", "cobol").count, 1)
  t.expect(SyntaxHighlighter.supports("rs") && SyntaxHighlighter.supports("sh") && !SyntaxHighlighter.supports("zig"))
}

extension String {
  fileprivate func write(toPath p: String) throws {
    try write(toFile: p, atomically: true, encoding: .utf8)
  }
}

func attachmentStagingTests(_ t: T) throws {
  let dir = URL(fileURLWithPath: NSTemporaryDirectory() + "walrus-stage-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }

  // Raw image bytes get a file of their own, attached as an image.
  let bytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
  let staged = try AttachmentStaging.stage(imageData: bytes, ext: "png", in: dir.appendingPathComponent("a"))
  t.eq(staged.kind, .image)
  t.eq(staged.mimeType, "image/png")
  t.eq(try Data(contentsOf: URL(fileURLWithPath: staged.path)), bytes)
  t.expect(staged.name.hasPrefix("Image ") && staged.name.hasSuffix(".png"))
  // Two pastes in the same second don't overwrite each other.
  let again = try AttachmentStaging.stage(imageData: bytes, in: dir.appendingPathComponent("a"))
  t.expect(again.path != staged.path)

  // Dropped URLs: files attach (image vs file by extension); folders and missing files don't.
  let txt = dir.appendingPathComponent("notes.txt")
  try "hi".write(to: txt, atomically: true, encoding: .utf8)
  let copies = dir.appendingPathComponent("copies")
  let got = AttachmentStaging.attachments(for: [
    txt, URL(fileURLWithPath: staged.path), dir, dir.appendingPathComponent("missing.png"),
    URL(string: "https://example.com/x.png")!,
  ], imageDir: copies)
  t.eq(got.map(\.kind), [.file, .image])
  t.eq(got.first?.name, "notes.txt")
  t.eq(got.first?.path, txt.path)  // files stay where they are
  // Folders go into the message as paths: relative inside the checkout, quoted if they hold a space.
  let sub = dir.appendingPathComponent("src/ui"), spaced = dir.appendingPathComponent("my docs")
  for d in [sub, spaced] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
  t.expect(AttachmentStaging.isFolder(sub) && !AttachmentStaging.isFolder(txt))
  t.expect(!AttachmentStaging.isFolder(dir.appendingPathComponent("missing")))
  t.eq(AttachmentStaging.folderMentions([sub, spaced], cwd: dir.path), "@src/ui/ `my docs/` ")
  t.eq(AttachmentStaging.folderMentions([sub], cwd: spaced.path), sub.standardizedFileURL.path + "/ ")
  // Images are copied (a dragged temp file may vanish before send), keeping the name.
  t.expect(got[1].path.hasPrefix(copies.path))
  t.eq(got[1].name, (staged.path as NSString).lastPathComponent)
  t.eq(try Data(contentsOf: URL(fileURLWithPath: got[1].path)), bytes)

  // Formats agents can't take inline are converted to PNG on the way in.
  let tiffURL = dir.appendingPathComponent("shot.tiff")
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  try rep.tiffRepresentation!.write(to: tiffURL)
  let conv = AttachmentStaging.attachments(for: [tiffURL], imageDir: copies)
  t.eq(conv.first?.name, "shot.png")
  t.eq(conv.first?.mimeType, "image/png")

  // A file that claims to need conversion but isn't an image is dropped, not sent as-is.
  let bogus = dir.appendingPathComponent("bogus.tiff")
  try Data("not an image".utf8).write(to: bogus)
  t.eq(AttachmentStaging.attachments(for: [bogus], imageDir: copies).count, 0)

  // Clipboard bytes: inline formats pass through; TIFF becomes PNG; junk is rejected.
  t.eq(AttachmentStaging.normalized(bytes, typeIdentifier: "public.png")?.ext, "png")
  t.eq(AttachmentStaging.normalized(bytes, typeIdentifier: "public.png")?.data, bytes)
  let tiffPNG = AttachmentStaging.normalized(rep.tiffRepresentation!, typeIdentifier: "public.tiff")
  t.eq(tiffPNG?.ext, "png")
  t.eq(tiffPNG.map { Array($0.data.prefix(4)) }, [0x89, 0x50, 0x4E, 0x47])
  t.expect(AttachmentStaging.normalized(Data([1, 2, 3]), typeIdentifier: "public.tiff") == nil)

  // EXIF orientation is applied when converting: a 4×2 image tagged "rotate 90°" comes out 2×4.
  let wide = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  let jpegOut = NSMutableData()
  let dest = CGImageDestinationCreateWithData(jpegOut, "public.tiff" as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, wide.cgImage!, [kCGImagePropertyOrientation: 6] as CFDictionary)
  t.expect(CGImageDestinationFinalize(dest))
  if let out = AttachmentStaging.normalized(jpegOut as Data, typeIdentifier: "public.tiff")?.data,
    let r = NSBitmapImageRep(data: out)
  {
    t.eq([r.pixelsWide, r.pixelsHigh], [2, 4])
  } else {
    t.fail("rotated TIFF didn't convert")
  }

  // Discard deletes only what staging made (and its per-copy folder), never user files.
  let copied = got[1]
  AttachmentStaging.discard(copied, dir: copies)
  t.expect(!FileManager.default.fileExists(atPath: copied.path))
  t.expect(!FileManager.default.fileExists(atPath: (copied.path as NSString).deletingLastPathComponent))
  AttachmentStaging.discard(got[0], dir: copies)
  t.expect(FileManager.default.fileExists(atPath: txt.path))

  // Merge keeps order and drops paths already attached.
  let merged = AttachmentStaging.merge([got[0]], [got[1], PromptBuilder.attachment(path: got[0].path)])
  t.eq(merged.map(\.path), [got[0].path, got[1].path])
}
