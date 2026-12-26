import WalrusCore

func markdownLinesTests(_ t: T) throws {
  t.eq(MarkdownLines.joined(["See the plan and", "the **style", "notes**."]), "See the plan and the **style notes**.")
  t.eq(MarkdownLines.joined(["One ", "  two"]), "One two")
  // Hard breaks: two spaces or a backslash, but not an escaped backslash.
  t.eq(MarkdownLines.joined(["One  ", "two"]), "One\ntwo")
  t.eq(MarkdownLines.joined(["One\\", "two"]), "One\ntwo")
  t.eq(MarkdownLines.joined(["One\\\\", "two"]), "One\\\\ two")
  // Shown as written.
  t.eq(MarkdownLines.joined(["Title", "===", "text"]), "Title\n===\ntext")
  t.eq(MarkdownLines.joined(["[a]: https://a.test", "[b]: https://b.test"]), "[a]: https://a.test\n[b]: https://b.test")
  t.eq(MarkdownLines.joined(["[!NOTE]", "Read this", "first."]), "[!NOTE]\nRead this first.")
  t.eq(MarkdownLines.joined(["    let a = 1", "    let b = 2"]), "    let a = 1\n    let b = 2")
  t.eq(MarkdownLines.joined([]), "")
  // HTML keeps its lines, and a comment or <pre> stays open across paragraphs.
  t.eq(MarkdownLines.joined(["<details>", "<summary>A</summary>"]), "<details>\n<summary>A</summary>")
  t.eq(MarkdownLines.joined(["one", "two -->"]), "one\ntwo -->")
  t.eq(MarkdownLines.openHTML(nil, after: ["<!--", "one"]), "-->")
  t.eq(MarkdownLines.openHTML("-->", after: ["two", "-->"]), nil)
  t.eq(MarkdownLines.openHTML(nil, after: ["<pre>a</pre>", "write `<!--` to start"]), nil)
}
