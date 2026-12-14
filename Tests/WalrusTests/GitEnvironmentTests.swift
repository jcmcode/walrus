import Foundation
import WalrusCore

/// Walrus's own Git calls must act on the `-C` folder even when the app inherited
/// `GIT_DIR` and friends (launched from a hook), and a refused credential prompt must come
/// back with advice.
func gitEnvironmentTests(_ t: T) throws {
  let a = makeRepo()
  let b = makeRepo()
  defer { removeCheckout(a); removeCheckout(b) }
  sh(a, ["checkout", "-q", "-b", "in-a"])
  sh(b, ["checkout", "-q", "-b", "in-b"])

  var inherited = ProcessInfo.processInfo.environment
  inherited["GIT_DIR"] = b + "/.git"
  inherited["GIT_WORK_TREE"] = b
  inherited["GIT_INDEX_FILE"] = b + "/.git/index"
  inherited["GIT_COMMON_DIR"] = b + "/.git"

  func branch(_ env: [String: String]) -> String {
    Shell.runBytes(["git", "-C", a, "symbolic-ref", "--short", "HEAD"], env: env).result.stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  // The inherited variables really do override `-C`, so the checks below mean something.
  t.eq(branch(inherited), "in-b")
  t.eq(branch(Shell.repositoryNeutral(inherited)), "in-a")
  t.eq(branch(Shell.gitEnvironment(inherited)), "in-a")
  t.eq(branch(Git.nonInteractiveEnvironment(a, base: inherited)), "in-a")
  for name in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_NAMESPACE"] {
    t.expect(Shell.repositoryVariables.contains(name), name)
  }
  // Unrelated variables survive, and the default environment of the helpers is neutral.
  t.eq(Shell.repositoryNeutral(["PATH": "/x", "GIT_DIR": "/y"]), ["PATH": "/x"])
  for key in Shell.repositoryVariables { t.expect(Shell.repositoryNeutral()[key] == nil, key) }
  t.eq(Git.currentBranch(a), "in-a")
  // The default path itself: `Shell.run` given an inherited base that selects repo B.
  let viaRun = Shell.run(["git", "-C", a, "symbolic-ref", "--short", "HEAD"], timeout: 30, path: nil, base: inherited)
  t.eq(viaRun.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "in-a")
  // The process-level scrub: with the variables set in this process, a plain child sees
  // repo B until `dropInheritedRepositoryVariables` runs.
  setenv("GIT_DIR", b + "/.git", 1)
  setenv("GIT_WORK_TREE", b, 1)
  func plainChild() -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: Shell.which("git") ?? "/usr/bin/git")
    p.arguments = ["-C", a, "symbolic-ref", "--short", "HEAD"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try? p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }
  t.eq(plainChild(), "in-b")
  Shell.dropInheritedRepositoryVariables()
  t.expect(getenv("GIT_DIR") == nil && getenv("GIT_WORK_TREE") == nil)
  t.eq(plainChild(), "in-a")

  // Refused prompts get the sign-in hint; other failures and successes are untouched.
  for msg in [
    "fatal: could not read Username for 'https://github.com': terminal prompts disabled",
    "remote: Invalid username or password.\nfatal: Authentication failed for 'https://x/'",
    "Host key verification failed.\nfatal: Could not read from remote repository.",
    "git@github.com: Permission denied (publickey).",
  ] {
    t.expect(GitRemoteFailure.refusedPrompt(msg), msg)
    t.expect(GitRemoteFailure.annotated(msg).hasSuffix(GitRemoteFailure.hint), msg)
    t.eq(GitRemoteFailure.annotated(GitRemoteFailure.annotated(msg)), GitRemoteFailure.annotated(msg))
  }
  for msg in ["", "fatal: couldn't find remote ref refs/pull/9/head", "! [rejected] main -> main (fetch first)"] {
    t.expect(!GitRemoteFailure.refusedPrompt(msg), msg)
    t.eq(GitRemoteFailure.annotated(msg), msg)
  }
  // End to end through Git.remote: ssh is a script that refuses like a locked-down key.
  let scripts = scratchDir("ssh")
  defer { try? FileManager.default.removeItem(atPath: scripts) }
  func fakeSSH(_ name: String, _ message: String) -> String {
    let path = scripts + "/" + name
    try? "#!/bin/sh\necho '\(message)' >&2\nexit 255\n".write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o755)
    return path
  }
  sh(a, ["config", "core.sshCommand", fakeSSH("deny", "Permission denied (publickey).")])
  let denied = Git.remote(a, ["ls-remote", "ssh://x/y"], timeout: 30)
  t.expect(!denied.ok)
  t.expect(denied.stderr.hasSuffix(GitRemoteFailure.hint), denied.stderr)
  sh(a, ["config", "core.sshCommand", fakeSSH("down", "ssh: connect to host x port 22: Network is unreachable")])
  let down = Git.remote(a, ["ls-remote", "ssh://x/y"], timeout: 30)
  t.expect(!down.ok)
  t.expect(!down.stderr.contains(GitRemoteFailure.hint), down.stderr)
}
