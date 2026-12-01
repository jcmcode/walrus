import Foundation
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
  t.eq(Mentions.active(in: "mail me@x.com", cursor: 13)?.query, nil)  // not at word start
  t.expect(Mentions.active(in: "see @a b", cursor: 8) == nil)  // whitespace after the mention
  t.eq(Mentions.active(in: "a @b c", cursor: 4)?.query, "b")  // cursor mid-text
  t.eq(Mentions.extract("look at @a/b.swift, and @c.md. @a/b.swift"), ["a/b.swift", "c.md."])
  t.eq(Mentions.extract("email me@x.com"), [])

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
