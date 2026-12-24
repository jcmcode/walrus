import Foundation
import WalrusCore

func fileTreeTests(_ t: T) throws {
  let tree = FileTree.build(["src/b.swift", "README.md", "src/a/x.ts", "src/A.swift", "z/y"])
  t.eq(tree.map(\.name), ["src", "z", "README.md"])
  t.eq(tree[0].children.map(\.name), ["a", "A.swift", "b.swift"])
  t.eq(tree[0].children[0].children[0].path, "src/a/x.ts")
  t.eq(FileTree.visibleRows(tree, expanded: []).count, 3)
  t.eq(FileTree.visibleRows(tree, expanded: ["src"]).count, 6)
  t.eq(FileTree.visibleRows(tree, expanded: ["src", "src/a"]).map(\.depth).max(), 2)
  let rows = FileTree.visibleRows(tree, expanded: ["src/a", "z"])
  t.eq(rows.map(\.node.path), ["src", "z", "z/y", "README.md"])
  t.eq(rows.map(\.depth), [0, 0, 1, 0])
  t.eq(rows.map(\.node.fileCount), [3, 1, 1, 1])
  let conflict = FileTree.build(["src/a", "src/a", "src/b", "src/b/c"])
  t.eq(FileTree.visibleRows(conflict, expanded: ["src"]).map(\.node.id), ["src", "src/b", "src/a"])
  t.eq(conflict.first?.fileCount, 2)
  t.eq(FileTree.ancestors("a/b/c.txt"), ["a", "a/b"])
  t.eq(FileTree.filter(["src/main.swift", "docs/x.md", "m_a_i_n.txt"], query: "main").first, "src/main.swift")
  t.eq(FileTree.filter(["a"], query: "").count, 0)
  let b = FileTree.badges([
    GitFileChange(path: "src/a.swift", area: .unstaged, status: "M"),
    GitFileChange(path: "new.txt", area: .untracked, status: "?"),
    GitFileChange(path: "src/n.swift", area: .staged, status: "A"),
  ])
  t.eq(b["src/a.swift"], "M")
  t.eq(b["new.txt"], "?")
  t.eq(b["src/n.swift"], "A")
  t.eq(b["src"], "•")
}

func syntaxTests(_ t: T) throws {
  t.eq(Language.detect(path: "a/b/Foo.swift"), .swift)
  t.eq(Language.detect(path: "x.tsx"), .typescript)
  t.eq(Language.detect(path: "x.py"), .python)
  t.eq(Language.detect(path: "Cargo.toml"), .toml)
  t.eq(Language.detect(path: "README"), .plain)

  func kinds(_ s: String, _ l: Language) -> [String] {
    let ns = s as NSString
    return Syntax.tokenize(s, language: l).map { "\($0.kind):\(ns.substring(with: $0.range))" }
  }
  let sw = kinds("let x = \"hi // no\" // c\nfunc go() { 42 }", .swift)
  t.expect(sw.contains("keyword:let"))
  t.expect(sw.contains("string:\"hi // no\""))
  t.expect(sw.contains("comment:// c"))
  t.expect(sw.contains("number:42"))
  t.expect(sw.contains("function:go"))
  t.expect(!sw.contains { $0.hasPrefix("comment:// no") }, "comment inside string ignored")
  t.expect(kinds("def f(): # note\n  return 1", .python).contains("comment:# note"))
  t.expect(kinds("{\"a\": [true, 1.5]}", .json).contains("key:\"a\""))
  t.expect(kinds("name = \"x\"\n[pkg]", .toml).contains("key:name"))
  t.expect(kinds("/* a\nb */ x", .typescript).contains("comment:/* a\nb */"))
  t.expect(kinds("# Title\ntext", .markdown).contains("keyword:# Title"))
  t.eq(Syntax.tokenize("anything", language: .plain).count, 0)
  // range-limited scan
  let text = "let a = 1\nlet b = 2\n"
  let part = Syntax.tokenize(text, language: .swift, range: NSRange(location: 10, length: 9))
  t.expect(part.allSatisfy { $0.range.location >= 10 })
  t.expect(Language.go.usesHardTabs && Language.swift.indentWidth == 4 && Language.json.indentWidth == 2)
}
