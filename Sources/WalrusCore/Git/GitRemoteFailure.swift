import Foundation

/// Recognises a remote Git call that failed because a credential, passphrase or host-key
/// prompt was refused. `Git.remote` never lets one appear (nobody could answer it from a
/// click, and a stuck one would hang the rail), so a flow that needs a GUI dialog, such as
/// Git Credential Manager's full sign-in or a `core.askPass` helper, fails at once with
/// text that says little about what to do. The hint names the way out.
package enum GitRemoteFailure {
  /// What to do next, appended to the error Git printed.
  package static let hint =
    "Walrus can't ask for a password here. Sign in from a terminal once (for example run `git fetch` in this repository), then try again."

  /// Lower-cased fragments of the messages Git, SSH and credential helpers print when a prompt
  /// they needed was refused.
  private static let markers = [
    "terminal prompts disabled",
    "could not read username",
    "could not read password",
    "authentication failed",
    "host key verification failed",
    "no matching host key",
    "remote host identification has changed",
    "permission denied (publickey",
    "askpass",
    "interactive authentication is disabled",
    "gcm_interactive",
    "interactive logon is disabled",
    "unable to prompt",
  ]

  /// True when `stderr` shows a refused prompt or a failed sign-in.
  package static func refusedPrompt(_ stderr: String) -> Bool {
    let s = stderr.lowercased()
    return markers.contains { s.contains($0) }
  }

  /// `stderr` with the hint on a line of its own when it is a refused-prompt failure, and
  /// unchanged otherwise (or when the hint is already there).
  package static func annotated(_ stderr: String) -> String {
    guard refusedPrompt(stderr), !stderr.contains(hint) else { return stderr }
    let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed + "\n" + hint
  }
}
