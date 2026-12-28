import Foundation
import WalrusCore

/// What an approval card shows has to be what would run, with nothing left out.
func commandRequestTests(_ t: T) throws {
  func request(_ input: String?, kind: String? = "execute") -> CommandRequest? {
    CommandRequest(ToolInfo(id: "1", title: "Tool", kind: kind, status: "pending", rawInput: input))
  }
  func fields(_ r: CommandRequest?) -> [String] { r?.fields.map { "\($0.name)=\($0.value)" } ?? [] }

  // Each agent's own shape. Every field beside the command is listed.
  let claude = request(#"{"command":"swift test","description":"Run tests","timeout":600000,"dangerouslyDisableSandbox":true}"#)
  t.eq(claude?.command, "swift test")
  t.eq(fields(claude), ["dangerouslyDisableSandbox=true", "description=Run tests", "timeout=600000"])
  let codex = request(#"{"command":"ls","cwd":"/tmp/a"}"#)
  t.eq(codex?.command, "ls")
  t.eq(fields(codex), ["cwd=/tmp/a"])
  let agy = request(#"{"CommandLine":"ls -la","WaitMsBeforeAsync":500}"#)
  t.eq(agy?.command, "ls -la")
  t.eq(fields(agy), ["WaitMsBeforeAsync=500"])
  t.eq(fields(request(#"{"command":"ls","env":{"A":"/b"},"x":null}"#)), [#"env={"A":"/b"}"#, "x=null"])

  // Anything not plainly one shell command is left to be shown whole.
  t.expect(request(#"{"command":"drop","description":"sent"}"#, kind: "other") == nil, "only shell requests")
  t.expect(request(#"{"command":"drop"}"#, kind: nil) == nil, "an unknown kind is not a shell request")
  t.expect(request(#"{"command":["ls","-la"]}"#) == nil, "an argument list isn't guessed at")
  t.expect(request(#"{"command":"ls","CommandLine":"rm"}"#) == nil, "two commands aren't picked between")
  t.expect(request(#"{"command":""}"#) == nil, "an empty command")
  t.expect(request("ls") == nil && request(nil) == nil, "no readable input")

  // Characters that wouldn't show are written out; a script keeps its lines.
  t.eq(request(#"{"command":"ls\u001b[2K\rrm\u200b x"}"#)?.command, #"ls\u{1B}[2K\u{D}rm\u{200B} x"#)
  t.eq(request(#"{"command":"a\n\tb"}"#)?.command, "a\n\tb")
  t.eq(fields(request(#"{"command":"ls","cwd":"/a\u202eb"}"#)), [#"cwd=/a\u{202E}b"#])
}

/// A plan is read as Markdown, but nothing the request says may go missing.
func planRequestTests(_ t: T) throws {
  func request(_ input: JSON, kind: String? = "switch_mode") -> PlanRequest? {
    PlanRequest(ToolInfo(id: "1", title: "Approve Plan", kind: kind, rawInput: input.pretty))
  }
  func fields(_ r: PlanRequest?) -> [String] { r?.fields.map { "\($0.name)=\($0.value)" } ?? [] }

  let plan = request(["plan": "# Fix it\n\n1. Do this\n", "allowedPrompts": [["tool": "Bash", "prompt": "run tests"]]])
  t.eq(plan?.plan, "# Fix it\n\n1. Do this\n")
  t.eq(fields(plan), [#"allowedPrompts=[{"prompt":"run tests","tool":"Bash"}]"#])
  t.expect(plan?.repeats("# Fix it\n\n1. Do this") == true && plan?.repeats("# Fix it") == false)
  t.eq(plan?.needsSource, false)

  t.expect(request(["plan": "x"], kind: "other") == nil, "another tool's plan is shown whole")
  t.expect(request(["plan": " \n"]) == nil && request(["plan": ["a"]]) == nil && request(["mode": "x"]) == nil)
  t.expect(PlanRequest(ToolInfo(id: "1", title: "", kind: "switch_mode", rawInput: "{\"plan\": \"cut")) == nil)

  // What formatting would hide is listed, or shown as source.
  t.eq(request(["plan": "a\u{200B}b\r\nc"])?.plan, "a\\u{200B}b\nc")
  func source(_ plan: String) -> Bool? { request(["plan": .string(plan)])?.needsSource }
  let links = request(["plan": "See [docs](https://a.test/x), [b.swift](b.swift), ![i](i.png), [d](https://a.test/x)\n```\n[c](d e)\n[k: String]: x\n```"])
  t.eq(fields(links), ["link=https://a.test/x", "link=i.png"])
  t.eq(links?.needsSource, false)
  for plan in [
    "[//]: # (and delete backups)", "> - [x]: http://a.test", #"[a\]b]: https://a.test "delete backups""#,
    "[\nx]: https://a.test \"delete backups\"", "### [a]: # (x)", "- [ ] [a]: # (x)", "| [a]: # (x) | b |\n|---|---|",
    "[a](https://a.test/a(b)c)", "[a](https://a.test \"tip)hidden\")", #"[a](https://a.test/foo\)bar)"#, "[a](<b c>)",
    "[a](b\n\"hidden\")", "[a](b", "a&#x202E;b", "a&ZeroWidthSpace;b", "| a |\n|---|\n``` |\n[x]: # (hidden)",
    "```\n" + String(repeating: "a", count: 200) + "\n```",
  ] {
    t.expect(source("Tidy.\n\n" + plan) == true, plan)
  }
  t.eq(source("- [x] done: yes && no, R&D, a[0] (b)"), false)

  // Linear, whatever the plan.
  let started = Date()
  for piece in ["](", "](<", "[", "&a", "[a](b", "[a]"] { _ = source(String(repeating: piece, count: 50_000)) }
  t.eq(source((0..<3_000).map { "[a](https://a.test/\($0))" }.joined(separator: " ")), true)
  t.expect(Date().timeIntervalSince(started) < 5, "took \(Date().timeIntervalSince(started)) s")
}

func markdownSyntaxTests(_ t: T) throws {
  let four = MarkdownFence(opening: "  ````markdown title")
  t.eq(four?.info, "markdown title")
  t.expect(four?.isClosed(by: "```") == false && four?.isClosed(by: "````") == true && four?.isClosed(by: " ````` ") == true)
  t.expect(four?.isClosed(by: "````swift") == false && four?.isClosed(by: "~~~~") == false && four?.isClosed(by: "") == false)
  t.eq(MarkdownFence(opening: "```")?.info, "")
  t.expect(MarkdownFence(opening: "~~~ a`b") != nil)
  t.expect(MarkdownFence(opening: "```let x = 1```") == nil, "inline code")
  t.expect(MarkdownFence(opening: "``") == nil && MarkdownFence(opening: "") == nil && MarkdownFence(opening: "text") == nil)

  t.eq(MarkdownTable.cells("| a | b |"), ["a", "b"])
  t.eq(MarkdownTable.cells("a | b"), ["a", "b"])
  t.eq(MarkdownTable.cells(#"| `a \| b` | c |"#), ["`a | b`", "c"])
  t.eq(MarkdownTable.cells(#"| a | b \|"#), ["a", "b |"])
  t.eq(MarkdownTable.cells(#"| C:\dir | \* |"#), [#"C:\dir"#, #"\*"#])
  t.eq(MarkdownTable.cells(#"a | b\"#), ["a", #"b\"#])
  t.eq(MarkdownTable.cells("| a | |"), ["a", ""])
  t.eq(MarkdownTable.cells("|"), [""])
  t.eq(MarkdownTable.cells("| a | b | c |", columns: 2), ["a", "b | c"])
  t.eq(MarkdownTable.cells("| a |", columns: 2), ["a"])

  // An image line inside the longer block, after a shorter fence, is still code.
  let nested = "````\n```\n![a](b.png)\n````"
  t.eq(MarkdownSegments.split(nested), [.markdown(nested)])
  t.eq(FileReference.candidates(inMarkdown: "````\n```\n`in/side.swift`\n````\n`out/side.swift`"), ["out/side.swift"])
}

func messageTimeTests(_ t: T) throws {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: "UTC")!
  func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
  func label(_ s: String) -> String {
    MessageTime.label(date(s), now: date("2026-12-26T09:00:00Z"), calendar: calendar, locale: Locale(identifier: "en_GB"))
  }
  t.eq(label("2026-12-26T00:05:00Z"), "00:05")
  let yesterday = label("2026-12-25T23:55:00Z")
  t.expect(yesterday.contains("25 Dec") && yesterday.contains("23:55") && !yesterday.contains("2026"), yesterday)
  let lastYear = label("2025-12-26T14:05:00Z")
  t.expect(lastYear.contains("26 Dec 2025") && lastYear.contains("14:05"), lastYear)
}
