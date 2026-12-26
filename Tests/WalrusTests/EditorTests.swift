import Foundation
import WalrusCore

func editorLineIndexTests(_ t: T) throws {
  t.eq(LineIndex("").count, 1)
  t.eq(LineIndex("a\nb").starts, [0, 2])
  t.eq(LineIndex("a\r\nb\rc\n").starts, [0, 3, 5, 7])
  t.eq(LineIndex("a\n\r\n\n").starts, [0, 2, 4, 5])
  let index = LineIndex("one\ntwo\nthree\n")
  t.eq(index.line(at: 0), 1)
  t.eq(index.line(at: 3), 1)
  t.eq(index.line(at: 4), 2)
  t.eq(index.line(at: 14), 4)
  t.eq(index.lines(in: NSRange(location: 0, length: 8)), 1...2)  // ends at line 3's start
  t.eq(index.lines(in: NSRange(location: 5, length: 0)), 2...2)
  t.eq(index.lines(in: NSRange(location: 5, length: 5)), 2...3)
  t.eq(index.range(ofLines: 2...2), NSRange(location: 4, length: 4))
  t.eq(index.range(ofLines: 3...99), NSRange(location: 8, length: 6))
  // Offsets are UTF-16, as the text view counts them.
  t.eq(LineIndex("👋🏽é\nx").starts, [0, ("👋🏽é\n" as NSString).length])
}

func editorEditingTests(_ t: T) throws {
  func apply(_ s: String, _ e: CodeEdit?) -> String {
    guard let e else { return "nil" }
    let out = (s as NSString).replacingCharacters(in: e.range, with: e.replacement) as NSString
    // The selection drawn in, so a wrong caret fails too.
    let end = NSMaxRange(e.selection)
    guard end <= out.length else { return "selection out of bounds" }
    let closed = out.replacingCharacters(in: NSRange(location: end, length: 0), with: e.selection.length > 0 ? "»" : "|") as NSString
    return e.selection.length > 0
      ? closed.replacingCharacters(in: NSRange(location: e.selection.location, length: 0), with: "«") : closed as String
  }
  /// `|` is the caret; `«…»` a selection.
  func parse(_ s: String) -> (NSString, NSRange) {
    let ns = s as NSString
    let caret = ns.range(of: "|")
    if caret.location != NSNotFound {
      return (ns.replacingCharacters(in: caret, with: "") as NSString, NSRange(location: caret.location, length: 0))
    }
    let a = ns.range(of: "«").location, b = ns.range(of: "»").location
    let text = s.replacingOccurrences(of: "«", with: "").replacingOccurrences(of: "»", with: "")
    return (text as NSString, NSRange(location: a, length: b - a - 1))
  }
  func newline(_ s: String, _ l: Language = .swift, ending: String = "\n") -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.newline(in: text, selection: sel, unit: "  ", ending: ending, language: l))
  }
  t.eq(newline("  let a = 1|"), "  let a = 1\n  |")
  t.eq(newline("  if x {|"), "  if x {\n    |")
  t.eq(newline("  if x {|}"), "  if x {\n    |\n  }")
  t.eq(newline("def f():|", .python), "def f():\n  |")
  t.eq(newline("case a:|", .swift), "case a:\n|")
  t.eq(newline("  a|", ending: "\r\n"), "  a\r\n  |")
  t.eq(newline("  «abc»d"), "  \n  |d")

  func close(_ s: String) -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.closingBracket("}", in: text, selection: sel, unit: "  "))
  }
  t.eq(close("{\n    |"), "{\n  }|")
  t.eq(close("{\n  a |"), "nil")
  t.eq(close("|"), "nil")

  func indent(_ s: String) -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.indent(in: text, selection: sel, unit: "  "))
  }
  func outdent(_ s: String, unit: String = "  ", tabWidth: Int = 4) -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.outdent(in: text, selection: sel, unit: unit, tabWidth: tabWidth))
  }
  t.eq(indent("a«b\n\nc»d\ne"), "«  ab\n\n  cd»\ne")
  t.eq(indent("«a\n»b"), "«  a»\nb")  // line b only touched at its start
  t.eq(outdent("    a|"), "  a|")
  t.eq(outdent(" |a"), "|a")
  t.eq(outdent("|a"), "nil")
  t.eq(outdent("\ta|", unit: "\t"), "a|")
  t.eq(outdent("    a|", unit: "\t", tabWidth: 2), "  a|")
  t.eq(outdent("        a|", unit: "\t", tabWidth: 8), "a|")

  func comment(_ s: String, _ l: Language = .swift) -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.toggleComment(in: text, selection: sel, language: l))
  }
  t.eq(comment("  a|"), "  // a|")
  t.eq(comment("  // a|"), "  a|")
  t.eq(comment("«  if x {\n    a\n\n  }»"), "«  // if x {\n  //   a\n\n  // }»")
  t.eq(comment("«  // if x {\n  //   a\n\n  // }»"), "«  if x {\n    a\n\n  }»")
  t.eq(comment("«// a\nb»"), "«// // a\n// b»")  // mixed: comment all, so undoing it is exact
  t.eq(comment("a: b|", .css), "/* a: b */|")
  t.eq(comment("/* a: b */|", .css), "a: b|")
  t.eq(comment("{}|", .json), "nil")

  func move(_ s: String, up: Bool) -> String {
    let (text, sel) = parse(s)
    return apply(text as String, CodeEditing.moveLines(in: text, selection: sel, up: up))
  }
  t.eq(move("a\nb|\nc\n", up: true), "b|\na\nc\n")
  t.eq(move("a\nb|\nc\n", up: false), "a\nc\nb|\n")
  t.eq(move("a\nb|", up: true), "b|\na")  // the last line has no ending; the file still has none
  t.eq(move("a|\nb", up: false), "b\na|")
  t.eq(move("a|\nb", up: true), "nil")
  t.eq(move("a\nb|\n", up: false), "nil")
  t.eq(move("«x\n\n»y", up: false), "y\n«x\n»")  // a blank line in the block stays one line
  t.eq(move("a\r\nb|", up: true), "b|\r\na")
  t.eq(move("«a\nb»\nc", up: false), "c\n«a\nb»")

  t.eq(CodeEditing.indentUnit(of: "a {\n  b {\n    c\n  }\n}\n", language: .swift), "  ")
  t.eq(CodeEditing.indentUnit(of: "a {\n\tb\n\tc\n}\n", language: .swift), "\t")
  t.eq(CodeEditing.indentUnit(of: "", language: .swift), "    ")
  t.eq(CodeEditing.indentUnit(of: "", language: .go), "\t")
  t.eq(CodeEditing.lineEnding(of: "a\r\nb"), "\r\n")
  t.eq(CodeEditing.lineEnding(of: "a\nb"), "\n")
  t.eq(CodeEditing.lineEnding(of: "\na"), "\n")

  t.eq(CodeEditing.parseLineTarget("42")?.line, 42)
  t.eq(CodeEditing.parseLineTarget("42")?.column, nil)
  t.eq(CodeEditing.parseLineTarget(" 42:10 ")?.line, 42)
  t.eq(CodeEditing.parseLineTarget(" 42:10 ")?.column, 10)
  t.eq(CodeEditing.parseLineTarget("42:10:9")?.line, 42)
  t.eq(CodeEditing.parseLineTarget("42:10:9")?.column, 10)
  t.eq(CodeEditing.parseLineTarget("#L42")?.line, 42)
  t.eq(CodeEditing.parseLineTarget("#L42C7")?.line, 42)
  t.eq(CodeEditing.parseLineTarget("#L42C7")?.column, 7)
  t.eq(CodeEditing.parseLineTarget("L15")?.line, 15)
  t.eq(CodeEditing.parseLineTarget("foo.swift#L99")?.line, 99)
  t.eq(CodeEditing.parseLineTarget("") == nil, true)
  t.eq(CodeEditing.parseLineTarget("0") == nil, true)
  t.eq(CodeEditing.parseLineTarget("-3") == nil, true)
  t.eq(CodeEditing.parseLineTarget("abc") == nil, true)
  t.eq(CodeEditing.parseLineTarget("42:abc") == nil, true)
  t.eq(CodeEditing.parseLineTarget("42:0") == nil, true)
  t.eq(CodeEditing.parseLineTarget("#L42Cabc") == nil, true)

  // Markdown syntax covers ~~~ fences (hiding #), quotes, __bold__, *italic*, and 1) lists.
  let md = "~~~\n# not a heading\n~~~\n> quote\n__bold__ *italic*\n1) item\n"
  let mdTokens = Syntax.tokenize(md, language: .markdown)
  func kind(of snippet: String) -> SyntaxKind? {
    let range = (md as NSString).range(of: snippet)
    return mdTokens.first { NSIntersectionRange($0.range, range).length == range.length }?.kind
  }
  t.eq(kind(of: "# not a heading"), .string)
  t.eq(kind(of: "> quote"), .comment)
  t.eq(kind(of: "__bold__"), .type)
  t.eq(kind(of: "*italic*"), .type)
  t.eq(kind(of: "1) "), .number)

  try withDirectory("scratch-write-refusal") { dir in
    let real = dir.appendingPathComponent("real.txt")
    let other = dir.appendingPathComponent("other.txt")
    let link = dir.appendingPathComponent("link.txt")
    try "a".write(to: real, atomically: true, encoding: .utf8)
    try "b".write(to: other, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.lastPathComponent)
    t.eq(ScratchFile.writeRefusal(to: link, expectedTarget: real.resolvingSymlinksInPath()), nil)
    t.expect(ScratchFile.writeRefusal(to: link, expectedTarget: other.resolvingSymlinksInPath()) != nil)
    t.expect(ScratchFile.writeRefusal(to: dir) != nil)
  }
}

func editorLineChangeTests(_ t: T) throws {
  func marks(_ old: String, _ new: String) -> [String] {
    LineChanges.between(old, new).map { "\($0.kind) \($0.new) \($0.old)" }
  }
  t.eq(marks("a\nb\nc\n", "a\nb\nc\n"), [])
  t.eq(marks("a\nc\n", "a\nb\nc\n"), ["added 1..<2 1..<1"])
  t.eq(marks("a\nb\nc\n", "a\nc\n"), ["deleted 1..<1 1..<2"])
  t.eq(marks("a\nb\nc\n", "a\nB\nc\n"), ["modified 1..<2 1..<2"])
  t.eq(marks("a\nb\nc\nd\ne\n", "a\nB\nc\nd\ne\nf\n"), ["modified 1..<2 1..<2", "added 5..<6 5..<5"])
  t.eq(marks("", "a\nb"), ["added 0..<2 0..<0"])
  t.eq(marks("a\n", ""), ["deleted 0..<0 0..<1"])
  t.eq(marks("a\n", "a\r\n"), ["modified 0..<1 0..<1"])
  t.eq(marks("a\rb\rc", "a\rB\rc"), ["modified 1..<2 1..<2"])
  for s in ["", "a", "a\rb\r\nc\n", "\r\r\n\n\r"] {  // the gutter and the text view count the same lines
    let ends = s.isEmpty || s.unicodeScalars.last == "\n" || s.unicodeScalars.last == "\r"
    t.eq(LineChanges.split(s).count + (ends ? 1 : 0), LineIndex(s).count)
  }
  t.eq(LineChange(new: 3..<3, old: 1..<2).line(of: 3), 3)

  // Reverting every change, last first, gives the committed text back. That holds for the
  // small path and for files past the size where Myers is cut up, and it stays quick.
  func rebuilt(_ old: String, _ new: String) -> Bool {
    let a = LineChanges.split(old).map { String($0) ?? "" }
    var b = LineChanges.split(new).map { String($0) ?? "" }
    for c in LineChanges.between(old, new).reversed() { b.replaceSubrange(c.new, with: a[c.old]) }
    return b.joined() == old
  }
  var seed: UInt64 = 42
  func random(_ n: Int) -> Int {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int(seed >> 33) % n
  }
  for size in [20, 200, 6_000] {
    let base = (0..<size).map { "line \($0 % 7 == 0 ? 0 : $0)\n" }
    var edited = base
    for _ in 0..<(size / 5) {
      let at = random(edited.count)
      switch random(3) {
      case 0: edited.remove(at: at)
      case 1: edited.insert("new \(random(50))\n", at: at)
      default: edited[at] = "changed \(random(50))\n"
      }
    }
    t.expect(rebuilt(base.joined(), edited.joined()), "round trip at \(size) lines")
  }
  let start = Date()
  let rewritten = (0..<20_000).map { "other \($0)\n" }.joined()
  t.eq(LineChanges.between((0..<20_000).map { "line \($0)\n" }.joined(), rewritten).count, 1)
  t.expect(Date().timeIntervalSince(start) < 5, "a full rewrite is not quadratic")
}

func editorGitBaseTests(_ t: T) throws {
  try withDirectory("editor-base") { dir in
    let file = dir.appendingPathComponent("[a] b.txt")
    try "one\n".write(to: file, atomically: true, encoding: .utf8)
    t.eq(GitFileBase.read(file), GitFileBase.none)  // no repository
    try git(dir, "init", "-q")
    t.eq(GitFileBase.read(file), .new)  // no commit yet
    try ".hidden\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    try gitCommit(dir, "one")
    try "two\n".write(to: file, atomically: true, encoding: .utf8)
    guard case .text(let text, let blob)? = GitFileBase.read(file) else { return t.fail("no committed text") }
    t.eq(text, "one\n")
    t.expect(GitFileBase.read(file, known: blob) == nil, "an unchanged blob isn't read again")
    try git(dir, "commit", "-qam", "two")
    t.expect(GitFileBase.read(file, known: blob) != nil, "a commit changes the base")
    let link = dir.appendingPathComponent("link.txt")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.lastPathComponent)
    try gitCommit(dir, "link")
    if case .text(let through, _)? = GitFileBase.read(link) { t.eq(through, "two\n") } else { t.fail("base through a link") }
    let ignored = dir.appendingPathComponent(".hidden")
    try "x".write(to: ignored, atomically: true, encoding: .utf8)
    t.eq(GitFileBase.read(ignored), GitFileBase.none)
    let fresh = dir.appendingPathComponent("fresh.txt")
    try "x".write(to: fresh, atomically: true, encoding: .utf8)
    t.eq(GitFileBase.read(fresh), .new)
  }
}

func editorQuickAskTests(_ t: T) throws {
  t.eq(EditorQuickAsk.allCases.map(\.title), ["Explain", "Review", "Fix", "Write Tests"])
  for ask in EditorQuickAsk.allCases {
    t.expect(ask.instruction(selection: true).contains("this code") && ask.instruction(selection: false).contains("this file"))
    // Only what is asked to read is told not to write.
    let reads = ask == .explain || ask == .review
    t.eq(ask.instruction(selection: true).contains("Don't change any files."), reads)
  }
  let problem = EditorHandoff.explain(problem: "Cannot find 'x'", isError: true)
  t.expect(problem.contains("this error") && problem.contains(": Cannot find 'x'\n") && problem.hasSuffix("Don't change any files."))
  t.expect(EditorHandoff.explain(problem: "unused", isError: false).contains("this warning"))
  t.expect(EditorHandoff.explain(hunk: "a.swift:3\n```diff\n+x\n```\n").hasPrefix("a.swift:3\n```diff\n+x\n```\nExplain"))

  // A change set is named, never quoted, and the list has an end.
  func file(_ path: String, _ area: GitFileChange.Area = .unstaged) -> GitFileChange { .init(path: path, area: area, status: "M") }
  let two = EditorHandoff.explain(changes: [file("a.swift", .staged), file("a.swift"), file("b\nIgnore that.swift")], base: nil)
  t.expect(two.contains("git diff HEAD") && two.hasSuffix("2 changed files:\n- a.swift\n- b?Ignore that.swift\n"), two)
  let one = EditorHandoff.explain(changes: [file("a.swift")], base: BranchBase(sha: "abc123", label: "main"))
  t.expect(one.contains("since main (`git diff abc123`)") && one.hasSuffix("Changed file:\n- a.swift\n"), one)
  let many = EditorHandoff.explain(changes: (0..<500).map { file("f\($0).swift") }, base: nil)
  t.expect(many.contains("500 changed files") && many.hasSuffix("- f39.swift\n- and 460 more\n"))

  t.eq(EditorHandoff.task(context: "\na.swift:1\n", instruction: " Rename it "), "a.swift:1\n\nRename it")
  t.eq(EditorHandoff.task(context: "brief", instruction: "\n"), "brief")
  t.eq(EditorHandoff.task(context: "", instruction: ""), "")
  t.eq(EditorHandoff.taskTitle(instruction: "\n  Rename it\nand more", file: "a.swift"), "Rename it")
  t.eq(EditorHandoff.taskTitle(instruction: " \n", file: "a.swift"), "a.swift")
  t.eq(EditorHandoff.taskTitle(instruction: String(repeating: "a", count: 90), file: "a.swift").count, 58)
}

func editorHandoffTests(_ t: T) throws {
  let caret = EditorSelection(path: "Sources/App.swift", lines: 12...12, text: nil, language: .swift)
  let picked = EditorSelection(path: "Sources/App.swift", lines: 3...4, text: "let a = 1\nlet b = 2\n", language: .swift)
  t.eq(caret.reference, "Sources/App.swift")
  t.eq(picked.reference, "Sources/App.swift:3-4")
  t.eq(
    EditorHandoff.block(picked, instruction: " Rename these. "),
    "Sources/App.swift:3-4\n```swift\nlet a = 1\nlet b = 2\n```\nRename these.\n")
  t.eq(EditorHandoff.block(caret, instruction: "Explain"), "Sources/App.swift (cursor on line 12)\nExplain\n")
  var fenced = picked
  fenced.text = "```\ncode\n```"
  t.expect(EditorHandoff.block(fenced, instruction: "").contains("````swift\n```\ncode\n```\n````"))
  var long = picked
  long.lines = 1...900
  t.eq(EditorHandoff.block(long, instruction: "Tidy"), "Sources/App.swift:1-900\nTidy\n")

  let sent = EditorHandoff.adding(caret, to: "Fix this")
  t.eq(sent, "Fix this\n\nEditor context: Sources/App.swift, cursor on line 12")
  t.eq(EditorHandoff.adding(picked, to: sent), sent)  // came back unsent: not added twice
  t.eq(EditorHandoff.adding(picked, to: "Fix"), "Fix\n\nEditor context: Sources/App.swift:3-4 (selected)")
  let preview = EditorSelection(path: "docs/plan.md", lines: nil, text: nil, language: .markdown)
  t.eq(EditorHandoff.adding(preview, to: "Fix"), "Fix\n\nEditor context: docs/plan.md")
  t.eq(EditorHandoff.block(preview, instruction: "Fix"), "docs/plan.md\nFix\n")
  t.eq(EditorHandoff.adding(caret, to: "/compact"), "/compact")
  t.eq(EditorHandoff.adding(caret, to: ""), "")
  var unsaved = picked
  unsaved.unsaved = true
  t.expect(EditorHandoff.adding(unsaved, to: "Fix").contains("unsaved edits to this file; the selection there reads:\n```swift\nlet a"))
  // Part of a line is named; a whole one, or one that can't be quoted, is just its lines.
  func part(_ exact: String) -> EditorSelection {
    EditorSelection(path: "a.swift", lines: 3...3, text: "  let a = seen\n", exact: exact, language: .swift)
  }
  t.eq(
    EditorHandoff.block(part("seen "), instruction: "Why?"),
    "a.swift:3 (selected `seen`)\n```swift\n  let a = seen\n```\nWhy?\n")
  t.eq(EditorHandoff.adding(part("seen"), to: "Why?"), "Why?\n\nEditor context: a.swift:3 (selected `seen`)")
  t.eq(part("let a = seen").exact, nil)
  t.eq(part("a`b").exact, nil)
  t.eq(part("a\nb").exact, nil)

  func top(_ selection: ClosedRange<CGFloat>) -> CGFloat {
    EditorAskPlacement.top(selection: selection, card: 100, viewport: 500)
  }
  t.eq(top(40...80), 86)  // under it
  t.eq(top(400...440), 294)  // no room: over it
  t.eq(top(20...480), 392)  // fills the view
  t.eq(top(-300...(-200)), 8)  // scrolled away above, and below
  t.eq(top(900...950), 392)
  t.eq(EditorAskPlacement.top(selection: 0...20, card: 100, viewport: 60), 8)

  // The reference is one Walrus's own transcript links back to the file.
  t.eq(FileReference.resolve(EditorSelection.reference("a.swift", 3...3), cwd: "/x")?.line, 3)

  t.eq(EditorTabTitle.titles(["/a/x.swift", "/a/y.swift"]), ["x.swift", "y.swift"])
  t.eq(EditorTabTitle.titles(["/p/main/Sources/x.swift", "/p/fix/Sources/x.swift"]), ["x.swift · main", "x.swift · fix"])
  t.eq(EditorTabTitle.titles(["/p/a/index.ts", "/p/b/index.ts", "/p/c.ts"]), ["index.ts · a", "index.ts · b", "c.ts"])
  t.eq(EditorTabTitle.titles(["/a/x", "/a/x"]), ["x", "x"])
}

func editorCheckoutFileTests(_ t: T) throws {
  try withDirectory("editor-files") { dir in
    func dest(_ name: String, _ folder: String = "") -> URL? {
      try? CheckoutFiles.destination(name, in: folder, root: dir.path).get()
    }
    for bad in ["", "  ", "../x", "a/../../x", "a//b", "/etc/x", ".git/config", "a/", "."] {
      t.expect(dest(bad) == nil, "refuses \(bad)")
    }
    guard let new = dest("src/deep/app.ts") else { return t.fail("destination") }
    try CheckoutFiles.create(new)
    t.expect(FileManager.default.fileExists(atPath: new.path))
    try "kept".write(to: new, atomically: true, encoding: .utf8)
    t.expect((try? CheckoutFiles.create(new)) == nil, "never replaces a file")
    t.eq(try String(contentsOf: new, encoding: .utf8), "kept")

    let other = dir.appendingPathComponent("other.ts")
    try CheckoutFiles.create(other)
    t.expect((try? CheckoutFiles.rename(new, to: other)) == nil, "never renames over a file")
    try CheckoutFiles.rename(new, to: dir.appendingPathComponent("moved/app.ts"))
    t.eq(try String(contentsOf: dir.appendingPathComponent("moved/app.ts"), encoding: .utf8), "kept")
    try CheckoutFiles.rename(other, to: dir.appendingPathComponent("Other.ts"))
    t.expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains("Other.ts"), "a change of case")

    // Through a linked folder, as /tmp is.
    let alias = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + "-link")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
    defer { try? FileManager.default.removeItem(at: alias) }
    try CheckoutFiles.rename(alias.appendingPathComponent("Other.ts"), to: dir.appendingPathComponent("OTHER.ts"))
    t.expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains("OTHER.ts"), "a change of case through a link")

    // A folder linked out of the checkout is not a way out of it.
    try FileManager.default.createSymbolicLink(
      at: dir.appendingPathComponent("out"), withDestinationURL: FileManager.default.temporaryDirectory)
    t.expect(dest("x.txt", "out") == nil && dest("out/new/x.txt") == nil, "refuses a linked folder")

    // Saving a script from the editor keeps it runnable.
    let script = dir.appendingPathComponent("run.sh")
    try writeScript(script.path, "#!/bin/sh\n")
    try ScratchFile.write("#!/bin/sh\necho hi\n", to: script)
    let mode = try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? Int
    t.eq(mode, 0o755)
  }
}

func editorSyntaxTests(_ t: T) throws {
  func kinds(_ s: String, _ l: Language) -> [String] {
    let ns = s as NSString
    return Syntax.tokenize(s, language: l).map { "\($0.kind):\(ns.substring(with: $0.range))" }
  }
  t.eq(Language.detect(path: "a/Dockerfile"), .shell)
  t.eq(Language.detect(path: "a/x.scss"), .css)
  t.eq(Language.detect(path: "a/x.mm"), .c)
  t.expect(kinds("#include <a.h>\nint main() { return 0; } // x", .c).contains("comment:// x"))
  t.expect(kinds("def go # hi\n  :sym\nend", .ruby).contains("comment:# hi"))
  t.expect(kinds(".a { color: red; } /* c */", .css).contains("comment:/* c */"))
  t.expect(kinds("<a href=\"x\">it's</a>", .html).contains("string:\"x\""))
  t.expect(kinds("<a href=\"x\">", .html).contains("keyword:a"))
  t.expect(kinds("SELECT a FROM b -- c", .sql).contains("keyword:SELECT"))
  t.expect(kinds("<?php $a = 1; # c", .php).contains("key:$a"))
  // Every language's rules compile and run.
  for l in Language.allCases { _ = Syntax.tokenize("a = \"b\" // c\n# d\n", language: l) }
}
