import Foundation

/// Recognises a remote call that failed because a prompt was refused (`Git.remote` never lets one
/// appear). A flow that needs a dialog, such as Git Credential Manager's full sign-in, then fails
/// with text that says little about what to do; the hint names the way out.
package enum GitRemoteFailure {
  /// Appended to the error Git printed.
  package static let hint =
    "Walrus can't ask for a password here. Sign in from a terminal once (for example run `git fetch` in this repository), then try again."

  /// Lower-cased fragments of what Git, SSH and credential helpers print when a prompt was refused.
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

  package static func refusedPrompt(_ stderr: String) -> Bool {
    let s = stderr.lowercased()
    return markers.contains { s.contains($0) }
  }

  /// Adds the hint on its own line for a refused prompt, unless it is already there.
  package static func annotated(_ stderr: String) -> String {
    guard refusedPrompt(stderr), !stderr.contains(hint) else { return stderr }
    let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed + "\n" + hint
  }
}
