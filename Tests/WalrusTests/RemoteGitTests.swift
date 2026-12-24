import Foundation
import WalrusCore

/// The same executable handles ACP, one-shot scripts and Git's full-duplex pack stream.
/// Require the real device options even on the Git calls. No fallback to a network ssh.
func withGitDevice(_ dir: URL, _ body: (RemoteDevice, URL, URL) throws -> Void) throws {
  let home = dir.appendingPathComponent("device home")
  let local = dir.appendingPathComponent("source")
  let ssh = dir.appendingPathComponent("ssh 'tool")
  let key = dir.appendingPathComponent("key 'with $spaces").path
  let device = RemoteDevice(name: "Build box", destination: "user@2001:db8::4", port: 2202, identityFile: key)
  for folder in [home, local] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
  let args = RemoteCommand.arguments(device, script: "").dropLast()
  let script = """
    #!/bin/sh
    for expected in \(args.map(RemoteCommand.quote).joined(separator: " ")); do
      [ "$1" = "$expected" ] || { echo 'wrong SSH option' >&2; exit 1; }
      shift
    done
    [ "$#" = 1 ] || exit 1
    cd \(RemoteCommand.quote(home.path)) || exit 1
    exec /usr/bin/env -i HOME="$PWD" SHELL=/bin/sh PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 /bin/sh -c "$1"
    """
  try script.write(to: ssh, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
  let previous = RemoteCommand.testExecutable
  RemoteCommand.testExecutable = ssh.path
  defer { RemoteCommand.testExecutable = previous }
  try git(local, "init", "-q", "-b", "main")
  try git(local, "config", "user.name", "Test")
  try git(local, "config", "user.email", "test@example.com")
  try Data("base".utf8).write(to: local.appendingPathComponent("file"))
  try Data(".env\n".utf8).write(to: local.appendingPathComponent(".gitignore"))
  try git(local, "add", ".")
  try git(local, "commit", "-qm", "start")
  try body(device, home, local)
}

func remoteGitTests(_ t: T) throws {
  try withDirectory("remote-git") { dir in
    try withGitDevice(dir) { device, home, local in
      let repo = local.path
      func refused<T>(_ result: Result<T, RemoteError>, _ detail: String) {
        guard case .failure(let error) = result else { return t.fail("Expected refusal: \(detail)") }
        t.expect(error.message.localizedCaseInsensitiveContains(detail), error.message)
      }
      RemoteConnection.refuse("isolated")
      refused(RemoteGit.createCopy(of: repo, on: device, folder: "~/app"), "isolated")
      RemoteConnection.refuse(nil)
      let odd = "code '$(false)' $foo #1: %21 !"
      let folder = home.appendingPathComponent(odd)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let origin = "git@example.invalid:team/project.git"
      try git(local, "remote", "add", "origin", origin)
      try git(local, "config", "core.sshCommand", "false")
      try git(local, "config", "url.file:///missing.insteadOf", "ssh://")
      try git(local, "config", "push.followTags", "true")
      try git(local, "tag", "-a", "extra", "-m", "tag")
      try Data("staged".utf8).write(to: local.appendingPathComponent("file"))
      try git(local, "add", "file")
      try Data("dirty".utf8).write(to: local.appendingPathComponent("file"))
      let head = Git.resolveCommit(repo)!
      let copy = try RemoteGit.createCopy(of: repo, on: device, folder: "~/" + odd).get()
      t.eq(copy.location.path, Git.canonicalPath(folder.path))
      t.eq(Git.resolveCommit(folder.path), head)
      t.eq(Git.currentBranch(folder.path), "main")
      t.eq(Git.resolveCommit(folder.path, ref: "extra"), nil)
      t.eq(Shell.run(["git", "config", "remote.origin.url"], cwd: folder.path).stdout, origin + "\n")
      t.eq(try RemoteGit.createCopy(of: repo, on: device, folder: folder.path).get().location, copy.location)
      let other = home.appendingPathComponent("other")
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
      try Data().write(to: other.appendingPathComponent(".hidden"))
      refused(RemoteGit.createCopy(of: repo, on: device, folder: "~/other"), "empty")
      try git(other, "init", "-q", "-b", "main")
      try git(other, "commit", "--allow-empty", "-qm", "unrelated")
      refused(RemoteGit.createCopy(of: repo, on: device, folder: "~/other"), "unrelated")
      try git(local, "remote", "set-url", "origin", "https://example:secret@example.invalid/project")
      let second = try RemoteGit.createCopy(of: repo, on: device, folder: "~/new/nested").get()
      t.expect(!Shell.run(["git", "config", "remote.origin.url"], cwd: second.location.path).ok)
      let hook = folder.appendingPathComponent(".git/hooks/post-checkout")
      try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("#!/bin/sh\nexit 1\n".utf8).write(to: hook)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
      try Data("keep".utf8).write(to: folder.appendingPathComponent("file"))
      let branch = "subagent/task-'$"
      func create() -> Result<RemoteGit.Worktree, RemoteError> {
        RemoteGit.createWorktree(repo: repo, copy: copy, device: device, branch: branch, commit: head, skills: nil)
      }
      let wt = try create().get()
      let tree = URL(fileURLWithPath: wt.path)
      refused(create(), "exists")
      t.eq(Git.resolveCommit(wt.path), head)
      t.eq(try String(contentsOf: tree.appendingPathComponent("file"), encoding: .utf8), "base")
      try git(tree, "commit", "--allow-empty", "-qm", "task")
      let info = try RemoteGit.status(of: wt, on: device).get()
      t.eq(info.commits.map(\.subject), ["task"])
      t.expect(!info.isDirty)
      func fetch() -> Result<String, RemoteError> {
        RemoteGit.fetch(branch: branch, from: device, copy: copy, into: repo)
      }
      t.eq(try fetch().get(), info.headSHA)
      try git(tree, "commit", "--allow-empty", "-qm", "advance")
      t.eq(try fetch().get(), Git.resolveCommit(wt.path))
      t.eq(try String(contentsOf: local.appendingPathComponent("file"), encoding: .utf8), "dirty")
      t.eq(Shell.run(["git", "show", ":file"], cwd: repo).stdout, "staged")
      refused(RemoteGit.fetch(branch: "main", from: device, copy: copy, into: repo), "checked out")
      try git(local, "branch", "-f", branch, head)
      let sibling = dir.appendingPathComponent("sibling")
      try git(local, "worktree", "add", "-q", sibling.path, branch)
      refused(fetch(), "checked out")
      try git(sibling, "commit", "--allow-empty", "-qm", "diverge")
      let diverged = Git.resolveCommit(sibling.path)
      try git(local, "worktree", "remove", sibling.path)
      refused(fetch(), "diverged")
      t.eq(Git.resolveCommit(repo, ref: branch), diverged)
      try Data("staged".utf8).write(to: tree.appendingPathComponent("file"))
      try git(tree, "add", "file")
      try Data("work".utf8).write(to: tree.appendingPathComponent("file"))
      try Data("new".utf8).write(to: tree.appendingPathComponent("new"))
      t.eq(try RemoteGit.status(of: wt, on: device).get().uncommitted.count, 3)
      // The device is asked who works in the folder, whatever this Mac believes. Someone else's
      // agent keeps it; the leaving thread's own is ended first.
      let mine = UUID()
      let run = home.appendingPathComponent(".walrus/run")
      try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
      let standIn = home.appendingPathComponent("relay-test.js")  // what `ps` shows is all that counts
      try "setInterval(() => {}, 1000)".write(to: standIn, atomically: true, encoding: .utf8)
      let agent = Process()
      agent.executableURL = URL(fileURLWithPath: Shell.which("node") ?? "/usr/bin/false")
      agent.arguments = [standIn.path, "serve", mine.uuidString, "fake", wt.path, "agent"]
      try agent.run()
      defer { if agent.isRunning { agent.terminate() } }
      let lock = run.appendingPathComponent(mine.uuidString + ".3.lock")
      let inside = wt.path + "/app-é"  // a subfolder, with a name process listings mangle
      try "\(agent.processIdentifier)\n\(inside)\n".write(to: lock, atomically: true, encoding: .utf8)
      Thread.sleep(forTimeInterval: 0.3)
      refused(RemoteGit.removeWorktree(wt, on: device), "Another chat")
      refused(RemoteGit.removeWorktree(wt, on: device, endingAgentsOf: [UUID()]), "Another chat")
      try "\(agent.processIdentifier)\n".write(to: lock, atomically: true, encoding: .utf8)
      refused(RemoteGit.removeWorktree(wt, on: device), "Another chat")  // it can't be told where
      try "\(agent.processIdentifier)\n\(wt.path)\n".write(to: lock, atomically: true, encoding: .utf8)
      t.expect(agent.isRunning && FileManager.default.fileExists(atPath: wt.path))
      let saved = try RemoteGit.removeWorktree(wt, on: device, endingAgentsOf: [mine]).get()
      t.expect(!agent.isRunning, "removed under a running agent")
      guard let saved else { return t.fail("missing recovery branch") }
      t.eq(Shell.run(["git", "show", saved + "^:file"], cwd: folder.path).stdout, "staged")
      t.eq(Shell.run(["git", "show", saved + ":file"], cwd: folder.path).stdout, "work")
      t.eq(Shell.run(["git", "show", saved + ":new"], cwd: folder.path).stdout, "new")
      t.eq(Git.resolveCommit(folder.path), head)
      t.eq(try String(contentsOf: folder.appendingPathComponent("file"), encoding: .utf8), "keep")
      refused(create(), "branch")
      try git(folder, "-c", "core.hooksPath=/dev/null", "worktree", "add", wt.path, branch)
      refused(RemoteGit.removeWorktree(wt, on: device), "Walrus created")
      t.expect(FileManager.default.fileExists(atPath: wt.path))
      t.eq(Shell.run(["git", "for-each-ref", "refs/walrus/base/"], cwd: folder.path).stdout, "")
      try Data("*.big filter=lfs diff=lfs\n".utf8).write(to: local.appendingPathComponent(".gitattributes"))
      try git(local, "add", ".gitattributes")
      try git(local, "commit", "-qm", "LFS")
      refused(RemoteGit.createCopy(of: repo, on: device, folder: "~/lfs"), "Git LFS")
      try git(local, "update-index", "--add", "--cacheinfo", "160000," + head + ",dependency")
      try git(local, "commit", "-qm", "submodule")
      refused(RemoteGit.createCopy(of: repo, on: device, folder: "~/modules"), "submodule")
    }
  }
}
