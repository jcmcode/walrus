import Foundation
import WalrusCore

/// Walrus's own Git calls must act on the `-C` folder even when the app inherited
/// `GIT_DIR` and friends (launched from a hook),.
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

}
