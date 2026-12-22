import Foundation
import WalrusCore

func diffCommentTests(_ t: T) throws {
  let add = DiffLine(kind: .add, text: "  let x = 1", newNo: 42)
  let del = DiffLine(kind: .del, text: "  let x = 0", oldNo: 40)
  let ctx = DiffLine(kind: .context, text: "}", oldNo: 41, newNo: 43)
  let note = DiffLine(kind: .note, text: "\\ No newline at end of file")
  let path = "Sources/App/Main.swift"

  t.eq(DiffComment.reference(path: path, row: add), "Sources/App/Main.swift:42")
  t.eq(DiffComment.reference(path: path, row: del), "Sources/App/Main.swift:40 (removed)")
  t.eq(DiffComment.reference(path: path, row: ctx), "Sources/App/Main.swift:43")
  t.eq(DiffComment.reference(path: path, row: note), path)

  t.eq(
    DiffComment.line(path: path, row: add, comment: "  why 1?\n"),
    "Sources/App/Main.swift:42\n```diff\n+  let x = 1\n```\nwhy 1?\n")
  t.eq(
    DiffComment.line(path: path, row: del, comment: "keep this"),
    "Sources/App/Main.swift:40 (removed)\n```diff\n-  let x = 0\n```\nkeep this\n")
  t.eq(DiffComment.line(path: path, row: ctx, comment: " "), "Sources/App/Main.swift:43\n```diff\n }\n```\n")
  // Code holding a fence can't close the quote early.
  let fence = DiffLine(kind: .add, text: "```swift", newNo: 3)
  t.eq(DiffComment.line(path: "R.md", row: fence, comment: "c"), "R.md:3\n````diff\n+```swift\n````\nc\n")
  let long = DiffLine(kind: .add, text: String(repeating: "x", count: 5000), newNo: 1)
  let clipped = DiffComment.line(path: "min.js", row: long, comment: "c")
  t.expect(clipped.count < 500 && clipped.contains("…\n"), "long lines are clipped")

  // A tab is drawn as four columns, so the width reserved for a row counts four.
  t.eq(DiffDisplay.columns("\tx"), 5)
  t.eq(DiffDisplay.text("a\tb"), "a    b")
  t.eq(DiffDisplay.columns(String(repeating: "x", count: 3000)), DiffDisplay.maxLineChars + 1)

  let header = "@@ -40,2 +42,2 @@ func main() {"
  let lines = [del, add, ctx, note]
  t.eq(
    DiffComment.hunkText(header: header, lines: lines),
    "@@ -40,2 +42,2 @@ func main() {\n-  let x = 0\n+  let x = 1\n }\n\\ No newline at end of file")
  t.eq(
    DiffComment.hunk(path: path, header: header, lines: lines),
    "Sources/App/Main.swift:42-43\n```diff\n" + DiffComment.hunkText(header: header, lines: lines) + "\n```\n")
  t.eq(DiffComment.reference(path: path, lines: [add]), "Sources/App/Main.swift:42")
  t.eq(DiffComment.reference(path: path, lines: [del]), "Sources/App/Main.swift:40 (removed)")
  t.eq(DiffComment.reference(path: path, lines: []), path)
  let many = (1...500).map { (n: Int) in DiffLine(kind: .add, text: "l\(n)", newNo: n) }
  let big = DiffComment.hunk(path: "big.txt", header: "@@ -0,0 +1,500 @@", lines: many)
  t.expect(big.hasPrefix("big.txt:1-500\n") && big.contains("+l200\n… 300 more lines\n```\n"))
  t.expect(!big.contains("+l201\n"))
  t.eq(DiffComment.hunkText(header: "@@", lines: many).components(separatedBy: "\n").count, 501)  // copy is whole

  // Commit messages are only ever written by the thread's own agent, through a command line
  // made for it. An agent the helper doesn't know would fall back to Claude's CLI.
  let agents = AgentSpec.defaults
  t.eq(Set(agents.map(\.id)).isSuperset(of: CommitMessageAI.supportedAgents), true)
  for id in CommitMessageAI.supportedAgents {
    t.eq(CommitMessageAI.generator(for: id, available: agents)?.id, id)
    let clis = Set(CommitMessageAI.commands(agent: id).compactMap(\.first))
    t.expect(clis.count == 1 && (id == "claude") == clis.contains("claude"), "\(id) runs \(clis)")
  }
  t.eq(CommitMessageAI.generator(for: "my-local-agent", available: agents)?.id, nil)
  t.eq(CommitMessageAI.generator(for: "codex", available: agents.filter { $0.id != "codex" })?.id, nil)
  t.eq(CommitMessageAI.generator(for: "codex", available: [])?.id, nil)
  var custom = agents[0]
  custom.id = "my-local-agent"
  t.eq(CommitMessageAI.generator(for: custom.id, available: agents + [custom])?.id, nil)
}
