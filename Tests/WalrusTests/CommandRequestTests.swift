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

  // The one-line preview is the command as sent: nothing stripped, nothing left out unsaid.
  func preview(_ command: String) -> String? {
    let input = String(decoding: (try? JSONEncoder().encode(["command": command])) ?? Data(), as: UTF8.self)
    return CommandRequest.preview(of: ToolInfo(id: "1", title: "Tool", kind: "execute", status: "pending", rawInput: input))
  }
  t.eq(preview("rm -rf **/build"), "Asks to run rm -rf **/build")
  t.eq(preview("python __main__.py"), "Asks to run python __main__.py")
  t.eq(preview("# list files\nrm -rf dist"), "Asks to run a 2-line command")
  t.eq(preview("ls\u{200B}"), #"Asks to run ls\u{200B}"#)
  t.expect(preview("") == nil, "nothing to run")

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
