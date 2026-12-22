import Foundation
import WalrusCore

/// Sample transcript for UI checking: run with WALRUS_DEMO=1.
enum DemoData {
  static let isEnabled = ProcessInfo.processInfo.environment["WALRUS_DEMO"] == "1"

  static let items: [ChatItem] = [
    ChatItem(id: "d1", kind: .user, text: "Can you add a `--verbose` flag to the CLI and make the parser reject unknown options?"),
    ChatItem(id: "d2", kind: .thought, text: "The user wants a flag plus stricter parsing. I should look at the current argument handling in main.swift first, then update the parser and its tests."),
    ChatItem(
      id: "d3", kind: .tool,
      tool: ToolInfo(
        id: "t1", title: "Read Sources/cli/Options.swift", kind: "read", status: "completed",
        content: [.text("struct Options {\n  var path: String\n  var force = false\n}")],
        locations: ["/repo/Sources/cli/Options.swift"])),
    ChatItem(
      id: "d4", kind: .tool,
      tool: ToolInfo(
        id: "t2", title: "grep \"parseArgs\"", kind: "search", status: "completed",
        content: [.text("Sources/cli/main.swift:12: let opts = parseArgs(CommandLine.arguments)\nSources/cli/Options.swift:8: func parseArgs(_ a: [String]) -> Options")])),
    ChatItem(
      id: "d5", kind: .assistant,
      text: """
        I found the parser. Here's the plan:

        ## Approach

        - Add a `verbose` property to `Options`
        - Throw `ParseError.unknownOption` for anything starting with `-` that we don't recognise
        - Cover both with **unit tests**

        > Note: this changes behaviour for scripts that pass stray flags, so it is a *breaking* change.

        Steps in order:

        1. Update the model
        2. Rewrite the loop
        3. Run the tests, see [Swift argument parsing](https://swift.org)

        ```swift
        enum ParseError: Error {
          case unknownOption(String)
        }
        ```
        """),
    ChatItem(
      id: "d6", kind: .plan,
      plan: [
        PlanEntry(content: "Add verbose flag to Options", status: "completed"),
        PlanEntry(content: "Reject unknown options in parseArgs", status: "in_progress"),
        PlanEntry(content: "Add tests", status: "pending"),
      ]),
    ChatItem(
      id: "d7", kind: .tool,
      tool: ToolInfo(
        id: "t3", title: "Edit Options.swift", kind: "edit", status: "completed",
        content: [
          .diff(
            path: "Sources/cli/Options.swift",
            oldText: "struct Options {\n  var path: String\n  var force = false\n}\n\nfunc parseArgs(_ a: [String]) -> Options {\n  var o = Options(path: \".\")\n  for arg in a.dropFirst() {\n    if arg == \"--force\" { o.force = true } else { o.path = arg }\n  }\n  return o\n}\n",
            newText: "struct Options {\n  var path: String\n  var force = false\n  var verbose = false\n}\n\nfunc parseArgs(_ a: [String]) throws -> Options {\n  var o = Options(path: \".\")\n  for arg in a.dropFirst() {\n    switch arg {\n    case \"--force\": o.force = true\n    case \"--verbose\", \"-v\": o.verbose = true\n    case _ where arg.hasPrefix(\"-\"): throw ParseError.unknownOption(arg)\n    default: o.path = arg\n    }\n  }\n  return o\n}\n")
        ],
        locations: ["/repo/Sources/cli/Options.swift"])),
    ChatItem(
      id: "d8", kind: .tool,
      tool: ToolInfo(
        id: "t4", title: "swift test", kind: "execute", status: "failed",
        content: [.text("Test Suite 'All tests' started\nerror: OptionsTests.testUnknown — XCTAssertThrowsError failed\nExecuted 4 tests, with 1 failure")],
        rawInput: "{\n  \"command\": \"swift test\"\n}")),
    ChatItem(
      id: "d9", kind: .tool,
      tool: ToolInfo(id: "t5", title: "swift test --filter OptionsTests", kind: "execute", status: "in_progress")),
    ChatItem(id: "d10", kind: .info, text: "Switched mode to Accept Edits"),
    ChatItem(id: "d11", kind: .error, text: "Agent process exited unexpectedly (code 1)."),
  ]

  static let permission = PermissionPrompt(
    id: "p1",
    tool: ToolInfo(
      // The shape Claude sends: the description comes again as content.
      id: "t6", title: "rm -rf .build && swift build", kind: "execute", status: "pending",
      content: [.text("Rebuild from scratch")],
      rawInput: "{\"command\":\"rm -rf .build && swift build\",\"description\":\"Rebuild from scratch\",\"timeout\":600000}"),
    options: [
      PermissionOption(id: "a", name: "Allow once", kind: "allow_once"),
      PermissionOption(id: "b", name: "Always allow", kind: "allow_always"),
      PermissionOption(id: "c", name: "Reject", kind: "reject_once"),
    ])
}
