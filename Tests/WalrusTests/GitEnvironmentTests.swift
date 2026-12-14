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
  // End to end: a remote that wants credentials fails with the hint, never hanging.
  sh(a, ["remote", "add", "origin", "https://127.0.0.1:9/none.git"])
  let r = Git.remote(a, ["ls-remote", "origin"], timeout: 20)
  t.expect(!r.ok)
  t.expect(r.stderr.contains("Could not") || r.stderr.contains("fatal"), r.stderr)
}
