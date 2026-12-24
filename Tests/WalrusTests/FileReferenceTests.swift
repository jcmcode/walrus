import Foundation
import WalrusCore

func fileReferenceTests(_ t: T) throws {
  t.expect(FileReference.isCandidate("beach.html"))
  t.expect(FileReference.isCandidate("docs/plan.md"))
  t.expect(FileReference.isCandidate("./a/b.swift:12:3"))
  t.expect(FileReference.isCandidate("~/x/y.md"))
  t.expect(FileReference.isCandidate("Sources/WalrusCore"))
  t.expect(!FileReference.isCandidate("swift build"))
  t.expect(!FileReference.isCandidate("--verbose"))
  t.expect(!FileReference.isCandidate("https://example.com/a.md"))
  t.expect(!FileReference.isCandidate("1.5"))
  t.expect(!FileReference.isCandidate("foo"))
  t.expect(!FileReference.isCandidate("e.g."))
  t.expect(!FileReference.isCandidate("a || b.c"))
  t.expect(!FileReference.isCandidate("dir/"))

  let r = FileReference.resolve("docs/plan.md:42", cwd: "/work/proj")
  t.eq(r?.absolutePath, "/work/proj/docs/plan.md")
  t.eq(r?.relativePath, "docs/plan.md")
  t.eq(r?.line, 42)
  t.eq(FileReference.resolve("/work/proj/a/../b.txt", cwd: "/work/proj")?.relativePath, "b.txt")
  t.eq(FileReference.resolve("../other/x.md", cwd: "/work/proj")?.relativePath, nil)
  t.eq(FileReference.resolve("../other/x.md", cwd: "/work/proj")?.absolutePath, "/work/other/x.md")
  t.eq(FileReference.resolve("file:///work/proj/My%20Doc.md", cwd: "/work/proj")?.relativePath, "My Doc.md")
  t.eq(FileReference.resolve("README.md#L7", cwd: "/w")?.line, 7)
  t.eq(FileReference.resolve("/work/projx/a.md", cwd: "/work/proj")?.relativePath, nil)

  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-ref-\(UUID().uuidString)")
  try FileManager.default.createDirectory(
    at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  try "hi".write(to: dir.appendingPathComponent("docs/plan.md"), atomically: true, encoding: .utf8)
  t.expect(FileReference.existing("docs/plan.md", cwd: dir.path) != nil)
  t.expect(FileReference.existing("docs/missing.md", cwd: dir.path) == nil)
  t.eq(FileReference.existing("docs/plan.md:3", cwd: dir.path)?.line, 3)
  t.expect(FileReference.existing("docs", cwd: dir.path) == nil)  // directories don't count

  let md = """
    See `beach.html` and [plan](docs/plan.md "t") or `swift build`.
    ```
    `inside.fence`
    ```
    Also [web](https://x.com/a.md) and `Sources/App`.
    """
  t.eq(FileReference.candidates(inMarkdown: md), ["beach.html", "docs/plan.md", "Sources/App"])

  let images = "📷 See docs/after.PNG, (before.jpeg) or ~/shots/test.webp. Leave https://host/a.png and b.png.json alone."
  t.eq(FileReference.imageReferences(in: images).map { String(images[$0]) },
       ["docs/after.PNG", "before.jpeg", "~/shots/test.webp"])
  t.expect(FileReference.candidates(inMarkdown: "![preview](<My screen.png>)").contains("My screen.png"))
  let numbered = "Screenshot #12 (1).png"
  t.expect(FileReference.candidates(inMarkdown: "`\(numbered)`").contains(numbered))
  t.eq(FileReference.resolve(numbered, cwd: dir.path)?.relativePath, numbered)
  t.eq(FileReference.candidates(inMarkdown: "Wrote out/report.pdf and `Q3 plan #2.pdf`."), ["Q3 plan #2.pdf", "out/report.pdf"])
  t.eq(FileReference.candidates(inMarkdown: "Made app.icns, too."), ["app.icns"])
  t.eq(FileReference.resolve("Q3 plan #2.pdf", cwd: "/tmp/w")?.absolutePath, "/tmp/w/Q3 plan #2.pdf")
  t.eq(FileReference.resolve("report.pdf#page=2", cwd: "/tmp/w")?.absolutePath, "/tmp/w/report.pdf")
  let plain = "See assets/icon@2x.png."
  t.eq(FileReference.imageReferences(in: plain).map { String(plain[$0]) }, ["assets/icon@2x.png"])
  for markup in ["[Open](<Screenshot (1).png>)", "[Open](Screenshot%20(1).png)"] {
    t.expect(FileReference.candidates(inMarkdown: markup).contains("Screenshot (1).png"))
  }
  for (link, name) in [("[report](<Report (1).csv>)", "Report (1).csv"),
                       ("[report](Monthly%20Sales.csv)", "Monthly Sales.csv"),
                       ("[notes](My%20Notes.md)", "My Notes.md")] {
    try Data().write(to: dir.appendingPathComponent(name))
    let existing = FileReference.candidates(inMarkdown: link).compactMap {
      FileReference.existingPath($0, cwd: dir.path)?.relativePath
    }
    t.eq(existing, [name])
  }
  for name in ["screen%20v2.png", "screen v2.png"] {
    try Data().write(to: dir.appendingPathComponent(name))
    t.eq(FileReference.existing(name, cwd: dir.path)?.relativePath, name)
    t.eq(FileReference.resolve(dir.appendingPathComponent(name).absoluteString, cwd: dir.path)?.relativePath, name)
  }
  t.eq(FileReference.candidates(inMarkdown: "```\nignore.png\n```\nimage.heic"), ["image.heic"])

  t.expect(FileReference.isMarkdown("a/B.MD"))
  t.expect(!FileReference.isMarkdown("a.mdx.txt"))

  let segs = MarkdownSegments.split("# T\n\n![logo](img/a.png)\ntext\n```\n![no](x.png)\n```")
  t.eq(segs.count, 3)
  t.eq(segs[1], .image(alt: "logo", src: "img/a.png"))
  if case .markdown(let m) = segs[2] {
    t.expect(m.contains("![no](x.png)"))
  } else {
    t.fail("expected markdown")
  }
}
