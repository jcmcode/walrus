import Foundation
import WalrusCore

func launchActivationTests(_ t: T) throws {
  let human: [[String]] = [["swift-run", "Walrus"], ["-zsh"], ["tmux", "-L", "walrus"]]
  func activates(_ ancestors: [[String]], env: [String: String] = [:], bundled: Bool = false) -> Bool {
    LaunchActivation.shouldActivate(env: env, bundled: bundled, ancestors: ancestors)
  }
  // A person running `swift run Walrus` (terminal, VS Code debugger, a Walrus tmux pane) gets it in front.
  t.eq(activates(human), true)
  t.eq(activates([["/Applications/Visual Studio Code.app/Contents/Resources/app/bin/lldb-dap"]]), true)
  // Anything an agent started stays back, however deep and whichever agent.
  for agent: [String] in [
    ["/Users/u/.local/bin/claude", "--output-format", "stream-json"],
    ["/Applications/Claude.app/Contents/MacOS/Claude"],
    ["codex", "resume", "abc"], ["/opt/homebrew/bin/codex-acp"], ["cursor-agent", "acp"],
    ["node", "--no-warnings", "/x/node_modules/@zed-industries/claude-code-acp/dist/index.js"],
    ["node", "/x/node_modules/@openai/codex/bin/codex.js"],
    ["/Applications/Walrus.app/Contents/MacOS/walrus-mcp", "--session-host"],
  ] {
    t.expect(!activates(human + [agent]), "\(agent)")
  }
  // Interpreters running something else, and names that merely contain an agent's, don't count.
  t.eq(activates(human + [["node", "/x/server.js"], ["/usr/local/bin/claude-squad-notes"]]), true)
  // Bundles leave activation to LaunchServices, so `open -g` holds.
  t.eq(activates(human, bundled: true), false)
  // Explicit override wins both ways; an empty value means unset.
  t.eq(activates(human, env: [LaunchActivation.backgroundOverride: "1"]), false)
  t.eq(activates(human + [["claude"]], env: [LaunchActivation.backgroundOverride: "0"]), true)
  t.eq(activates(human, env: [LaunchActivation.backgroundOverride: ""]), true)
  // Terminal UI agents' sessions carry the marker, for agent CLIs the name list doesn't know.
  t.eq(activates(human, env: [LaunchActivation.agentMarker: "1"]), false)
  // The live process tree is readable (this test runner has at least a shell above it).
  let live = LaunchActivation.ancestorCommands()
  t.expect(!live.isEmpty && !(live.first ?? []).isEmpty, "ancestors: \(live.prefix(2))")

  // The `open` shim adds -g once, goes first on PATH without duplicating itself.
  let path = AgentShims.prepending(to: "/opt/homebrew/bin:/usr/bin")
  guard let dir = AgentShims.directory() else { return t.fail("shim directory not writable") }
  t.eq(path, dir + ":/opt/homebrew/bin:/usr/bin")
  t.eq(AgentShims.prepending(to: path), path)
  let script = try String(contentsOfFile: dir + "/open", encoding: .utf8)
  t.expect(script.contains("exec /usr/bin/open -g \"$@\""))
  t.expect(FileManager.default.isExecutableFile(atPath: dir + "/open"))

  // Agents get the shim on PATH, and Codex (login shell per command) also through CODEX_CONFIG,
  // merged into the user's own config; an unreadable user value is left untouched.
  var env = ["PATH": "/usr/bin", "CODEX_CONFIG": #"{"model":"o3"}"#]
  AgentShims.apply(to: &env)
  t.eq(env["PATH"], dir + ":/usr/bin")
  let config = (try? JSONSerialization.jsonObject(with: Data((env["CODEX_CONFIG"] ?? "").utf8))) as? [String: String]
  t.eq(config, ["model": "o3", "shell_environment_policy.set.PATH": dir + ":/usr/bin"])
  var odd = ["PATH": "/usr/bin", "CODEX_CONFIG": "not json"]
  AgentShims.apply(to: &odd)
  t.eq(odd["CODEX_CONFIG"], "not json")
  t.eq(AgentShims.codexFlags(path: #"/a "b""#), ["-c", #"shell_environment_policy.set.PATH="/a \"b\"""#])
}
