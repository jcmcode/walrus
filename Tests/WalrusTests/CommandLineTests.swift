import Foundation
import WalrusCore

func cmdlineTests(_ t: T) {
  t.eq(CommandLine.split("agent acp"), ["agent", "acp"])
  t.eq(CommandLine.inserting("-c x", afterFirstWordOf: "codex resume 'a b'"), "codex -c x resume 'a b'")
  t.eq(CommandLine.inserting("-c x", afterFirstWordOf: "'/Apps/My Tools/codex' resume a"), "'/Apps/My Tools/codex' -c x resume a")
  t.eq(CommandLine.inserting("-c x", afterFirstWordOf: "codex"), "codex -c x")
  t.eq(CommandLine.split("  a   b  "), ["a", "b"])
  t.eq(CommandLine.split("a 'b c' \"d e\""), ["a", "b c", "d e"])
  t.eq(CommandLine.split("a b\\ c"), ["a", "b c"])
  t.eq(CommandLine.split("say \"he said \\\"hi\\\"\""), ["say", "he said \"hi\""])
  t.eq(CommandLine.split("x ''"), ["x", ""])
  t.eq(CommandLine.split("'it'\\''s'"), ["it's"])
  t.eq(CommandLine.split("$ADAPTERS/bin/x --flag=1"), ["$ADAPTERS/bin/x", "--flag=1"])
  t.eq(CommandLine.join(["agent", "acp"]), "agent acp")
  t.eq(CommandLine.join(["a b"]), "'a b'")
  t.eq(CommandLine.join(["it's"]), "'it'\\''s'")
  let cases: [[String]] = [
    ["agent", "acp"],
    ["/Applications/My Agent.app/bin/agent", "--name", "it's \"quoted\""],
    ["a\\b", "", "tab\there", "new\nline", "$HOME/x", "~/y"],
    ["''", "\"\"", "\\", "'", "\""],
  ]
  for c in cases {
    t.eq(CommandLine.split(CommandLine.join(c)), c)
  }
}
