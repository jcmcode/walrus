import Foundation

/// Blocking Git operations. Only commits cross the SSH connection. In particular, the
/// device's own checkout is never the staging area for an agent's work.
public enum RemoteGit {
  public struct Worktree: Hashable, Sendable {
    public let copy: RemoteCopy
    public let path: String
    public let branch: String
    public let baseSHA: String
    public let baselineSHA: String

    public init(copy: RemoteCopy, path: String, branch: String, baseSHA: String, baselineSHA: String) {
      self.copy = copy
      self.path = path
      self.branch = branch
      self.baseSHA = baseSHA
      self.baselineSHA = baselineSHA
    }
  }

  private static let q = RemoteCommand.quote

  private static func check(_ device: RemoteDevice, _ copy: RemoteCopy? = nil) throws {
    if let problem = RemoteConnection.refused ?? device.problem { throw RemoteError(message: problem) }
    if let copy, copy.location.deviceID != device.id || !validPath(copy.location.path) {
      throw RemoteError(message: "Check the repository folder and device for this copy.")
    }
  }

  private static func validPath(_ path: String) -> Bool {
    path.hasPrefix("/") && path != "/" && !path.contains("\n") && !path.contains("\0")
  }

  private static func result<T>(_ body: () throws -> T) -> Result<T, RemoteError> {
    do { return .success(try body()) }
    catch let e as RemoteError { return .failure(e) }
    catch let e as GitError { return .failure(RemoteError(message: e.message)) }
    catch { return .failure(RemoteError(message: error.localizedDescription)) }
  }

  private static let prelude = """
    set -e
    fail() { printf '%s\\n' "\(RemoteCommand.errorMark)$1" >&2; exit 90; }
    command -v git >/dev/null || fail 'Install Git on this device to use repository copies.'
    unset \(Shell.repositoryVariables.sorted().joined(separator: " ")) GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG
    unset GIT_EXTERNAL_DIFF GIT_DIFF_OPTS CDPATH
    export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_ALLOW_PROTOCOL='' GIT_LFS_SKIP_SMUDGE=1
    empty_folder() {
      contents=$(find . ! -name . -print -quit) || fail 'Can’t read this folder.'
      [ -z "$contents" ]
    }
    g() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.ignoreStat=false \
      -c core.splitIndex=false -c submodule.recurse=false -c gc.auto=0 -c maintenance.auto=false \
      -c core.alternateRefsCommand=false -c commit.gpgSign=false -c log.showSignature=false "$@"; }

    """

  /// Login banners aren't Git data, and a shell startup file can exit successfully without
  /// running our script. Require both ends of the reply.
  private static func run(_ device: RemoteDevice, _ script: String) throws -> String {
    try check(device)
    let mark = UUID().uuidString
    let command = prelude + "printf '\(mark)'\n" + script + "\nprintf '\(mark)'\n"
    let r = Shell.capture(RemoteCommand.executable(), RemoteCommand.arguments(device, script: command),
      env: Shell.gitEnvironment(), cwd: nil, timeout: 180)
    let parts = r.stdout.components(separatedBy: mark)
    guard r.ok, parts.count == 3 else {
      let lines = r.stderr.components(separatedBy: "\n")
      if r.status == 255 || lines.contains(where: { $0.hasPrefix(RemoteCommand.errorMark) }) {
        throw RemoteError.explain(status: r.status, stderr: lines, device: device)
      }
      throw RemoteError(message: "Git on \(device.displayName) didn’t finish. " + r.stderr.suffix(1200))
    }
    return parts[1]
  }

  private static func local(_ repo: String, _ args: [String], ssh: String? = nil) -> Shell.Result {
    var env = Shell.gitEnvironment()
    env["GIT_CONFIG"] = nil
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_ALLOW_PROTOCOL"] = ssh == nil ? "" : "ssh"
    env["GIT_SSH_VARIANT"] = "simple"
    env["GIT_SSH_COMMAND"] = ssh
    let flags = Git.throwawayIndexConfig + ["-c", "protocol.version=0", "-c", "core.alternateRefsCommand=false"]
    return Shell.run(["git", "-C", repo] + flags + args, cwd: nil, timeout: 300, path: nil, base: env)
  }

  /// Use the pack plumbing so remotes, URL rewrites, push defaults, tracking refs and
  /// pre-push hooks have no say. Git supplies two arguments (host and command). Ignore
  /// both: ssh gets exactly the argv the device probe uses, including the wrapped script.
  private static func transfer(_ repo: String, _ copy: RemoteCopy, _ device: RemoteDevice,
    _ ref: String, push commit: String? = nil) throws -> String {
    try check(device, copy)
    let service = commit == nil ? "upload-pack" : "receive-pack"
    let script = prelude + openCopy(copy) + "\ng \(service) ."
    let argv = [RemoteCommand.executable()] + RemoteCommand.arguments(device, script: script)
    let ssh = "/bin/sh -c " + q("exec " + argv.map(q).joined(separator: " ")) + " walrus"
    let endpoint = "ssh://walrus.invalid/repository"
    let args = commit.map { ["send-pack", "--no-signed", endpoint, "\($0):\(ref)"] }
      ?? ["fetch-pack", "--no-progress", endpoint, ref]
    return try Git.checked(local(repo, args, ssh: ssh))
  }

  private static func openCopy(_ copy: RemoteCopy) -> String {
    """
    repo=\(q(copy.location.path))
    cd -- "$repo" && [ "$(pwd -P)" = "$repo" ] && [ -e .git ] &&
      [ "$(g rev-parse --show-toplevel)" = "$repo" ] || fail 'The device copy moved or is no longer a repository.'
    if g config --local --includes --get-regexp '^filter\\..*\\.(clean|smudge|process)$' >/dev/null; then
      fail 'This copy has repository-local Git filter commands. Choose a copy without them.'
    fi
    """
  }

  private static func validate(_ branch: String) throws {
    guard !branch.hasPrefix("-"), !branch.contains("\0"),
      local("/", ["check-ref-format", "refs/heads/" + branch]).ok
    else { throw RemoteError(message: "Invalid Git branch name.") }
  }

  /// A gitlink or LFS pointer alone would look like a successful checkout but leave files
  /// missing. Don't let a filter try to download them with the device's credentials.
  private static func supported(_ repo: String, commit: String) throws {
    let entries = try Git.checked(local(repo, ["ls-tree", "-r", commit])) + "\n"
    if entries.split(separator: "\n").contains(where: { $0.hasPrefix("160000 ") || $0.hasSuffix("\t.gitmodules") }) {
      throw RemoteError(message: "Device copies don’t transfer submodule repositories. Choose a commit without submodules.")
    }
    let lfs = local(repo, ["grep", "-q", "-E", "(^|[[:space:]])filter=lfs([[:space:]]|$)",
      commit, "--", ".gitattributes", ":(glob)**/.gitattributes"])
    if lfs.ok || entries.contains("\t.lfsconfig\n") {
      throw RemoteError(message: "Device copies don’t transfer Git LFS objects. Choose a commit without Git LFS.")
    }
    if lfs.status != 1 { throw Git.fail(lfs) }
    if try Git.checked(local(repo, ["rev-parse", "--is-shallow-repository"])) == "true" {
      throw RemoteError(message: "Device copies need full history. Unshallow this repository first.")
    }
  }

  /// Read the literal value, never a URL expanded through the user's insteadOf rules.
  private static func origin(_ repo: String) -> String? {
    guard let raw = Git.output(local(repo, ["config", "--local", "--get", "remote.origin.url"])),
      !raw.hasPrefix("-"), !raw.contains("?"), !raw.contains("#"), !raw.contains("\n") else { return nil }
    if raw.contains("://") {
      guard let url = URLComponents(string: raw), url.password == nil,
        url.user == nil || url.scheme?.lowercased() == "ssh" else { return nil }
    } else if raw.contains("@") && raw.prefix(while: { $0 != "@" }).contains(":") { return nil }
    return raw
  }

  public static func createCopy(of localRepo: String, on device: RemoteDevice, folder: String)
    -> Result<RemoteCopy, RemoteError> {
    result {
      try check(device)
      guard validPath(folder) || ((folder == "~" || folder.hasPrefix("~/")) && !folder.contains("\n") && !folder.contains("\0"))
      else { throw RemoteError(message: "Enter a full folder path starting with / or ~/.") }
      guard let top = Git.topLevel(localRepo), let head = Git.resolveCommit(top) else {
        throw RemoteError(message: "Commit this project before copying it.")
      }
      let target = folder.hasPrefix("~") ? "\"$HOME\"" + q(String(folder.dropFirst())) : q(folder)
      let info = try run(device, """
        mkdir -p -- \(target) && cd -- \(target) || fail 'Can’t open the folder on this device.'
        pwd -P
        if [ -e .git ] && [ "$(g rev-parse --show-toplevel)" = "$(pwd -P)" ]; then
          g rev-list --max-parents=0 --branches HEAD || fail 'This repository has no history to compare.'
        else
          empty_folder || fail 'That folder isn’t empty. Choose an empty folder or the root of a related Git repository.'
        fi
        """).split(separator: "\n").map(String.init)
      guard let path = info.first, validPath(path) else { throw RemoteError(message: "Invalid repository path on the device.") }
      let copy = RemoteCopy(location: RemoteLocation(deviceID: device.id, path: path))
      if info.count > 1 {
        let roots = try Git.checked(local(localRepo, ["rev-list", "--max-parents=0", "--branches", head]))
        guard !Set(roots.split(separator: "\n").map(String.init)).isDisjoint(with: info.dropFirst()) else {
          throw RemoteError(message: "This repository has unrelated history. Choose a copy with a common root commit.")
        }
        return copy
      }
      guard let full = Git.output(local(top, ["symbolic-ref", "--no-recurse", "HEAD"])),
        full.hasPrefix("refs/heads/"), Git.resolveCommit(top, ref: full) == head else {
        throw RemoteError(message: "Check out a local branch before creating a new copy.")
      }
      let branch = String(full.dropFirst("refs/heads/".count))
      try validate(branch)
      try supported(top, commit: head)
      let id = UUID().uuidString
      let ref = "refs/walrus/base/" + id
      _ = try run(device, """
        cd -- \(q(path))
        [ "$(pwd -P)" = \(q(path)) ] && empty_folder || fail 'The destination folder changed.'
        g init -q --template= -b walrus-init-\(id) .
        """)
      _ = try transfer(localRepo, copy, device, ref, push: head)
      let addOrigin = origin(localRepo).map { "g remote add origin " + q($0) } ?? ""
      _ = try run(device, """
        \(openCopy(copy))
        [ "$(g symbolic-ref HEAD)" = refs/heads/walrus-init-\(id) ] && [ "$(g rev-parse \(ref))" = \(head) ] ||
          fail 'The new repository changed during setup.'
        g checkout -q --no-overwrite-ignore -b \(q(branch)) \(head)
        g update-ref --no-deref -d \(ref) \(head)
        \(addOrigin)
        """)
      return copy
    }
  }

  /// `skills` has no default: a baseline with Walrus's own skill copies in it would be pushed
  /// to the device and come back with the work.
  package static func createWorktree(repo: String, copy: RemoteCopy, device: RemoteDevice, branch: String,
    commit: String = "HEAD", changes: WorktreeChangesMode = .none, skills: SkillStore?) -> Result<Worktree, RemoteError> {
    result {
      try check(device, copy)
      try validate(branch)
      guard let top = Git.topLevel(repo), let base = Git.resolveCommit(top, ref: commit) else {
        throw RemoteError(message: "Cannot resolve ‘\(commit)’ to a local commit.")
      }
      var start = base
      if changes != .none {
        let drivers = local(top, ["config", "--local", "--includes", "--get-regexp",
          #"^(filter\..*\.(clean|process)|merge\..*\.driver)$"#])
        guard drivers.status == 1 else {
          throw RemoteError(message: "Can’t safely carry edits with repository-local Git filters or merge drivers.")
        }
        guard let head = Git.resolveCommit(top) else { throw RemoteError(message: "The source has no HEAD.") }
        start = try Git.carryParentChanges(parentTopLevel: top, parentHeadSHA: head,
          baseSHA: base, mode: changes, skills: skills).get() ?? base
        guard Git.resolveCommit(top) == head, commit != "HEAD" || head == base else {
          throw RemoteError(message: "HEAD changed while carrying edits. Retry the checkout.")
        }
      }
      try supported(top, commit: start)
      let path = Git.worktreePath(repo: copy.location.path, branch: branch, root: "sibling")
      let wt = Worktree(copy: copy, path: path, branch: branch, baseSHA: base, baselineSHA: start)
      let preflight = """
        path=\(q(path))
        [ ! -L "$repo.worktrees" ] && [ ! -e "$path" ] && [ ! -L "$path" ] ||
          fail 'The device worktree folder already exists or its parent is a link.'
        if g show-ref --verify --quiet \(q("refs/heads/" + branch)); then fail 'The branch already exists on this device.'; fi
        """
      let roots = try run(device, openCopy(copy) + "\n" + preflight + "\ng rev-list --max-parents=0 --branches HEAD")
      let localRoots = try Git.checked(local(top, ["rev-list", "--max-parents=0", "--branches", base]))
      guard !Set(roots.split(separator: "\n")).isDisjoint(with: localRoots.split(separator: "\n")) else {
        throw RemoteError(message: "The device copy no longer shares history with this repository.")
      }
      let ref = "refs/walrus/base/" + UUID().uuidString
      _ = try transfer(top, copy, device, ref, push: start)
      _ = try run(device, """
        \(openCopy(copy))
        trap 'g update-ref --no-deref -d \(ref) \(start)' EXIT
        \(preflight)
        [ "$(g rev-parse \(ref))" = \(start) ] || fail 'The pushed commit is missing.'
        mkdir -p -- "$repo.worktrees"
        g worktree add -q --no-track -b \(q(branch)) -- "$path" \(start) >&2
        admin=$(g -C "$path" rev-parse --absolute-git-dir)
        printf '%s\\n' \(q(receipt(wt))) > "$admin/walrus-owner"
        """)
      return wt
    }
  }

  /// The marker lives in the registration, so replacing the worktree at the same path
  /// with a user's checkout (even of the same branch) loses the marker.
  private static func receipt(_ wt: Worktree) -> String {
    [wt.copy.id.uuidString, wt.path, wt.branch, wt.baselineSHA].joined(separator: "\n")
  }

  private static func openWorktree(_ wt: Worktree, _ device: RemoteDevice) throws -> String {
    try check(device, wt.copy)
    try validate(wt.branch)
    guard wt.path == Git.worktreePath(repo: wt.copy.location.path, branch: wt.branch, root: "sibling"),
      [40, 64].contains(wt.baselineSHA.count), wt.baselineSHA.allSatisfy(\.isHexDigit)
    else { throw RemoteError(message: "This isn’t the worktree Walrus created.") }
    return """
      \(openCopy(wt.copy))
      path=\(q(wt.path))
      ref=\(q("refs/heads/" + wt.branch))
      common=$(g rev-parse --path-format=absolute --git-common-dir)
      cd -- "$path" || fail 'The device worktree is missing.'
      admin=$(g rev-parse --absolute-git-dir)
      verify() {
        [ "$(pwd -P)" = "$path" ] && [ -f .git ] && [ ! -L .git ] &&
          [ "$(g rev-parse --show-toplevel)" = "$path" ] &&
          [ "$(g rev-parse --path-format=absolute --git-common-dir)" = "$common" ] &&
          [ "$(g rev-parse --absolute-git-dir)" = "$admin" ] && [ "$admin" != "$common" ] &&
          [ "$(cat "$admin/gitdir")" = "$path/.git" ] &&
          [ "$(cat "$admin/walrus-owner")" = \(q(receipt(wt))) ] &&
          [ "$(g symbolic-ref --no-recurse HEAD)" = "$ref" ] ||
          fail 'This is no longer the worktree and branch Walrus created.'
      }
      verify
      head=$(g rev-parse --verify HEAD)
      """
  }

  public static func status(of wt: Worktree, on device: RemoteDevice) -> Result<WorktreeInspection, RemoteError> {
    result {
      let separator = UUID().uuidString
      let raw = try run(device, """
        \(try openWorktree(wt, device))
        range=\(wt.baselineSHA)..$head
        printf '%s\(separator)' "$head"
        g --no-optional-locks status --porcelain=v2 -z -uall
        printf '\(separator)'
        g log --no-show-signature --format='%h%x1f%H%x1f%s' "$range"
        printf '\(separator)'
        g diff --no-ext-diff --no-textconv --name-status -z -M "$range"
        printf '\(separator)'
        g diff --no-ext-diff --no-textconv --stat "$range"
        """)
      let parts = raw.components(separatedBy: separator)
      guard parts.count == 5 else { throw RemoteError(message: "Incomplete worktree status.") }
      let commits = parts[2].split(separator: "\n").compactMap { line -> WorktreeCommit? in
        let fields = line.split(separator: "\u{1f}", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        return WorktreeCommit(sha: String(fields[0]), fullSHA: String(fields[1]), subject: String(fields[2]))
      }
      let files = Git.parseStatus(parts[1]).files
      guard parts[1].isEmpty || !files.isEmpty else { throw RemoteError(message: "Cannot read uncommitted changes.") }
      return WorktreeInspection(worktreePath: wt.path, worktreeExists: true, branch: wt.branch,
        baseSHA: wt.baseSHA, baselineSHA: wt.baselineSHA, headSHA: parts[0], commits: commits,
        changedFiles: Git.parseNameStatusZ(parts[3]), diffStat: parts[4], uncommitted: files)
    }
  }

  /// Fetch objects first. Check the actual advertised tip, then publish only that commit
  /// with an expected old value. No FETCH_HEAD, remote tracking ref, index or checkout.
  public static func fetch(branch: String, from device: RemoteDevice, copy: RemoteCopy, into repo: String,
    requiringClean wt: Worktree? = nil) -> Result<String, RemoteError> {
    result {
      try check(device, copy)
      try validate(branch)
      guard let top = Git.topLevel(repo) else { throw RemoteError(message: "The local checkout is missing.") }
      if let wt, wt.copy != copy || wt.branch != branch || Git.resolveCommit(top, ref: wt.baseSHA) != wt.baseSHA {
        throw RemoteError(message: "The checkout no longer matches the device worktree.")
      }
      let ref = "refs/heads/" + branch
      let reply = try transfer(repo, copy, device, ref)
      guard let sha = reply.split(separator: " ").first.map(String.init), reply == "\(sha) \(ref)",
        Git.resolveCommit(repo, ref: sha) == sha else {
        throw RemoteError(message: "The branch on the device changed or is missing. Inspect it again.")
      }
      // Check after the network transfer. No local ref moves if the agent made another
      // commit or left edits (including ones hidden by assume-unchanged or skip-worktree).
      if let wt {
        _ = try run(device, """
          \(try openWorktree(wt, device))
          [ "$head" = \(q(sha)) ] || fail 'The device branch moved during fetch. Inspect it again.'
          for op in \(Git.inProgressOperations.joined(separator: " ")); do
            [ ! -e "$admin/$op" ] || fail 'Finish the Git operation in the device worktree first.'
          done
          flags=$(g ls-files -v)
          if printf '%s\\n' "$flags" | grep -q '^[a-zS] '; then
            fail 'Clear assume-unchanged and skip-worktree flags on the device before merging.'
          fi
          edits=$(g --no-optional-locks status --porcelain -uall --ignore-submodules=none)
          [ -z "$edits" ] || fail 'The device worktree has uncommitted changes. Ask the subagent to commit them first.'
          """)
      }
      try supported(top, commit: sha)
      let old = Git.output(local(repo, ["rev-parse", "--verify", "--quiet", ref]))
      if let old, !local(repo, ["merge-base", "--is-ancestor", old, sha]).ok {
        throw RemoteError(message: "The local branch ‘\(branch)’ has diverged. Only a fast-forward is safe.")
      }
      let trees = try Git.checked(local(repo, ["worktree", "list", "--porcelain", "-z"]))
      guard !trees.split(separator: "\0").contains(where: { $0.lowercased() == "branch " + ref.lowercased() }),
        !local(repo, ["symbolic-ref", "-q", ref]).ok else {
        throw RemoteError(message: "‘\(branch)’ is checked out locally or is a symbolic branch. It was left alone.")
      }
      _ = try Git.checked(local(repo, ["update-ref", "--no-deref", ref, sha, old ?? ""]))
      return sha
    }
  }

  /// An abandoned spawn may drop its branch only while both the checkout and the
  /// branch are untouched. Ordinary removal always leaves the branch on the device.
  ///
  /// `threads` are the ones it goes with. Whether an agent still works in the folder is asked
  /// there, where it can be known: this Mac may have lost the connection before hearing that
  /// one ended. Theirs are ended first, and anyone else's keeps the folder.
  public static func removeWorktree(_ wt: Worktree, on device: RemoteDevice, endingAgentsOf threads: [UUID] = [])
    -> Result<String?, RemoteError> {
    remove(wt, device, discardUnused: false, endingAgentsOf: threads)
  }

  private static func endAgents(of threads: [UUID]) -> String {
    """
    # Alive, and a relay as far as can be told: a process id can be someone else's by now.
    lives() {
      kill -0 "$1" 2>/dev/null || return 1
      args=$(ps -o args= -p "$1" 2>/dev/null || tr '\\0' ' ' < "/proc/$1/cmdline" 2>/dev/null) || :
      case "$args" in ''|*relay-*) return 0 ;; esac
      return 1
    }
    for lock in "$HOME/.walrus/run"/*.lock; do
      [ -f "$lock" ] || continue
      pid= at=
      { IFS= read -r pid; IFS= read -r at; } < "$lock" || :
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      lives "$pid" || continue
      # Its folder as the relay resolved it, or one inside this. Not knowing is reason to stop.
      case "$at/" in "$path"/*|/) ;; *) continue ;; esac
      slot=${lock##*/}; slot=${slot%.*.lock}
      case " \(threads.map(\.uuidString).joined(separator: " ")) " in
        *" $slot "*) ;;
        *) fail 'Another chat’s agent is working in this folder on the device.' ;;
      esac
      kill "$pid" 2>/dev/null || :
      for i in 1 2 3 4 5 6; do lives "$pid" || break; sleep 1; done
      if lives "$pid"; then fail 'The agent on the device didn’t stop, so its folder was kept.'; fi
    done
    """
  }

  static func remove(_ wt: Worktree, _ device: RemoteDevice, discardUnused: Bool, endingAgentsOf threads: [UUID] = [])
    -> Result<String?, RemoteError> {
    result {
      let discard = discardUnused ? "yes" : "no"
      let saved = try run(device, """
        \(try openWorktree(wt, device))
        \(endAgents(of: threads))
        for op in modules locked \(Git.inProgressOperations.joined(separator: " ")); do
          [ ! -e "$admin/$op" ] || fail 'Worktree locked, has submodules or has an unfinished Git operation.'
        done
        [ "$(g config --type=bool --default=false --get core.sparseCheckout)" = false ] ||
          fail 'Disable sparse checkout before removing the worktree.'
        tmp=$(mktemp -d "$admin/walrus.XXXXXX")
        trap 'rm -f "$tmp/index" "$tmp/entries"; rmdir "$tmp"' EXIT
        snapshot() {
          nested=$(find . -path ./.git -prune -o -iname .git -print -quit) || return 1
          [ -z "$nested" ] || fail 'Move nested repositories out before removing this worktree.'
          g -c core.quotePath=true ls-files --stage > "$tmp/entries" || return 1
          export GIT_INDEX_FILE="$tmp/index"
          g read-tree "$head" && g update-index --index-info < "$tmp/entries" && g add -A &&
            g ls-files --stage > "$tmp/entries" || return 1
          if grep -q '^160000 ' "$tmp/entries"; then fail 'Back up submodules before removing the worktree.'; fi
          g write-tree
        }
        commit() {
          g -c user.name=Walrus -c user.email=walrus@local commit-tree "$1" -p "$2" -m "$3"
        }
        original=$(g rev-parse "$head^{tree}")
        staged=$(g write-tree)
        work=$(snapshot)
        force= saved=
        if [ "$original" != "$staged" ] || [ "$work" != "$staged" ]; then
          [ \(discard) = no ] || fail 'The abandoned checkout has edits. It was kept.'
          parent=$head
          if [ "$staged" != "$original" ] && [ "$staged" != "$work" ]; then
            parent=$(commit "$staged" "$head" 'WIP: staged work')
          fi
          recovery=$(commit "$work" "$parent" 'WIP: uncommitted work from a removed Walrus worktree')
          n=1
          while g show-ref --verify --quiet "refs/heads/walrus-wt-delete-$n"; do n=$((n+1)); done
          saved=walrus-wt-delete-$n
          g update-ref --no-deref "refs/heads/$saved" "$recovery" ''
          force=--force
        fi
        [ \(discard) = no ] || [ "$head" = \(wt.baselineSHA) ] || fail 'The abandoned branch moved. It was kept.'
        again=$(snapshot)
        [ "$work" = "$again" ] && [ "$staged" = "$(g write-tree)" ] && [ "$head" = "$(g rev-parse HEAD)" ] &&
          { [ -z "$saved" ] || [ "$(g rev-parse "refs/heads/$saved")" = "$recovery" ]; } ||
          fail 'Changes were made during removal. The checkout was kept.'
        verify
        rm -f "$tmp/index" "$tmp/entries"
        rmdir "$tmp"
        trap - EXIT
        cd -- "$repo"
        g -c status.showUntrackedFiles=all worktree remove $force -- "$path"
        if [ \(discard) = yes ]; then g update-ref --no-deref -d "$ref" "$head"; fi
        printf '%s' "$saved"
        """)
      return saved.isEmpty ? nil : saved
    }
  }
}
