import Foundation

/// Builds the `ssh` call for a device, and the scripts it runs there.
package enum RemoteCommand {
  /// The user's `ssh` as their shell finds it: a Homebrew one can use security keys that
  /// Apple's can't.
  static func executable() -> String {
    testExecutable ?? ProcessInfo.processInfo.environment["WALRUS_SSH_BIN"] ?? Shell.which("ssh") ?? "/usr/bin/ssh"
  }
  /// Tests: a stand-in for `ssh`. (`WALRUS_SSH_BIN` reaches the session host, another process.)
  nonisolated(unsafe) package static var testExecutable: String?

  /// `ssh` arguments that run `script` on `device`. Nothing here can stop to ask a question
  /// nobody would see (`BatchMode`). A dead link is noticed in about a minute, long enough to
  /// ride out a slow one. Walrus never becomes a multiplexing master, whose background process
  /// would hold our pipes open, but it does share one the user already has, which is how
  /// password and two-factor hosts work.
  package static func arguments(_ device: RemoteDevice, script: String) -> [String] {
    arguments(device, options: ["BatchMode=yes"], command: wrap(script))
  }

  static func arguments(_ device: RemoteDevice, options: [String], command: String) -> [String] {
    var args = ["-T"]
    for option in options + [
      "ConnectTimeout=15", "ServerAliveInterval=15", "ServerAliveCountMax=4", "ControlMaster=no",
      // An alias may set these for interactive use; they would refuse or hijack our command.
      "ClearAllForwardings=yes", "RemoteCommand=none", "RequestTTY=no", "StdinNull=no",
      "ForkAfterAuthentication=no", "SessionType=default",
      "PermitLocalCommand=no",
    ] { args += ["-o", option] }
    if let port = device.port { args += ["-p", String(port)] }
    if let key = device.identityFile, !key.isEmpty {
      // Without IdentitiesOnly a loaded agent offers its own keys first, and a server gives
      // up after a few.
      args += ["-i", Paths.expand(key), "-o", "IdentitiesOnly=yes"]
    }
    return args + ["--", device.destination, command]
  }

  /// `script` (POSIX sh) as one command any login shell passes on unchanged: base64 has no
  /// character that sh, fish or csh would touch.
  ///
  /// It gets the environment of the user's interactive login shell, because that is where
  /// people set up nvm, `~/.local/bin` and API keys: `ssh host command` alone has none of
  /// them. That shell only prints its environment, between marks. It never holds our stdin or
  /// stdout: startup files read and print what they like, and bash on macOS closes any other
  /// descriptor it is handed. If the marks don't come back (a startup file that execs
  /// something else), the script runs with what SSH gave us.
  package static func wrap(_ script: String) -> String {
    // Fresh each time, so nothing a startup file prints can pass for the marks.
    let mark = "walrus-env-" + UUID().uuidString
    let bootstrap = """
      WALRUS_DUMP='unset WALRUS_DUMP; echo; echo \(mark)-begin; export -p | grep -v -e "^export SHELLOPTS" -e "^export BASHOPTS"; echo \(mark)-end'
      export WALRUS_DUMP
      case "${SHELL##*/}" in
        bash|zsh|ksh|fish) e=$("$SHELL" -lic 'exec /bin/sh -c "$WALRUS_DUMP"' </dev/null 2>/dev/null) ;;
        *) e=$(/bin/sh -lc 'exec /bin/sh -c "$WALRUS_DUMP"' </dev/null 2>/dev/null) ;;
      esac
      unset WALRUS_DUMP
      case "$e" in *\(mark)-begin*\(mark)-end*)
        e=${e#*\(mark)-begin}
        eval "${e%\(mark)-end*}" ;;
      esac
      unset e CLAUDECODE
      \(script)
      """
    let encoded = Data(bootstrap.utf8).base64EncodedString()
    let missing = errorMark + "This device has no base64 command, which Walrus needs."
    return "exec /bin/sh -c 's=$(echo \(encoded) | base64 -d) || { echo \"\(missing)\" >&2; exit 90; }; eval \"$s\"'"
  }

  /// Always quoted, unlike `Shell.quote`, whose allowed characters include every letter
  /// Unicode knows.
  package static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

  /// Scripts report on stderr with these, so real program output is never mistaken for them.
  static let errorMark = "walrus-error: "
  static let installingMark = "walrus-status: installing"

  private static let prelude = """
    fail() { printf '%s\\n' "\(errorMark)$1" >&2; exit 90; }

    """

  /// Node.js, which the relay and the npm adapters need. A new server often has none, or an old
  /// one, so Walrus gets its own copy, checked against the published checksum, and leaves the
  /// system's alone.
  ///
  /// `~/.walrus` holds programs that run as the user, so on a shared server nobody else may
  /// write there, whatever the account's umask. The umask itself is left for the agent's work.
  private static func ensureNode(_ device: String) -> String {
    let major = AdapterInstaller.minimumNodeMajor
    return """
      (umask 077; mkdir -p "$HOME/.walrus") && [ -O "$HOME/.walrus" ] && chmod 700 "$HOME/.walrus" ||
        fail "Can’t use $HOME/.walrus on "\(quote(device))"."
      node_ok() { [ "$("$1" -p 'process.versions.node.split(".")[0]' 2>/dev/null | tail -n 1)" -ge \(major) ] 2>/dev/null; }
      own_node() { [ -f "$HOME/.walrus/node.path" ] && IFS= read -r node < "$HOME/.walrus/node.path" && node_ok "$node/bin/node"; }
      if ! node_ok node; then
        if ! own_node; then
          echo "\(installingMark)" >&2
          need="Agents on "\(quote(device))" need Node.js \(major) or newer"
          case "$(uname -s)-$(uname -m)" in
            Linux-x86_64) n=linux-x64 ;; Linux-aarch64|Linux-arm64) n=linux-arm64 ;;
            Darwin-arm64) n=darwin-arm64 ;; Darwin-x86_64) n=darwin-x64 ;;
            *) fail "$need. Install it there, then try again." ;;
          esac
          if ls /lib/ld-musl-* >/dev/null 2>&1; then fail "$need. Install it there (apk add nodejs npm), then try again."; fi
          get() { if command -v curl >/dev/null 2>&1; then curl -fsSL --proto '=https' --proto-redir '=https' "$1"; else wget -qO- "$1"; fi; }
          from=https://nodejs.org/dist/latest-v24.x
          t=$(mktemp -d "$HOME/.walrus/node.XXXXXX") || fail "Can’t write to $HOME/.walrus on "\(quote(device))"."
          get "$from/SHASUMS256.txt" > "$t/sums" && f=$(sed -n "s/^[0-9a-f]\\{64\\}  \\(node-v[0-9.]*-$n\\.tar\\.gz\\)$/\\1/p" "$t/sums" | head -n 1) &&
            [ -n "$f" ] && get "$from/$f" > "$t/$f" &&
            (cd "$t" && grep -F "  $f" sums > sum && { sha256sum -c sum || shasum -a 256 -c sum; } >/dev/null 2>&1) &&
            tar -xzf "$t/$f" -C "$t" ||
            { rm -rf "${t:?}"; fail "$need, and it couldn’t be downloaded. Install it there, then try again."; }
          rm -f "${t:?}/${f:?}"
          node_ok "$t/${f%.tar.gz}/bin/node" || rm -rf "${t:?}"
          if own_node; then rm -rf "${t:?}"
          elif [ -d "$t" ]; then printf '%s\\n' "$t/${f%.tar.gz}" > "$t/path" && mv "$t/path" "$HOME/.walrus/node.path"; fi
          own_node || fail "$need, and the downloaded one doesn’t run there. Install it, then try again."
        fi
        PATH="$node/bin:$PATH"; export PATH
      fi

      """
  }

  /// Connects to the agent of the conversation `slot` in `path`, starting it if it isn't
  /// running (`RemoteRelay`), after installing what it needs and this device doesn't have. Two
  /// threads can do so at once, so each installs into a folder of its own, and a file replaced
  /// in one step says which to use. Neither ever touches the other's, which may be running.
  ///
  /// `spec.env` stays here. It describes this Mac (PATH, CLI locations), and any key in it
  /// would show in the server's process list. Agents there use the server's own login.
  package static func launch(_ spec: AgentSpec, path: String, device: String, slot: String) throws -> String {
    guard let first = spec.command.first else { throw ACPAgent.LaunchError.noCommand }
    let args = spec.command.dropFirst().map(quote).joined(separator: " ")
    var script = prelude + """
      cd -- \(quote(path)) 2>/dev/null || fail \(quote("The folder \(path) can’t be opened on \(device)."))

      """ + ensureNode(device)
    let command: String
    if let package = spec.npmPackage {
      let prefix = "$ADAPTERS/"
      guard first.hasPrefix(prefix) else {
        throw RemoteError(message: "\(spec.name) has a custom command, which can’t be used on another device.")
      }
      let key = String(package.unicodeScalars.map {
        $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "@.-".unicodeScalars.contains($0)) ? Character($0) : "_"
      })
      script += """
        home="$HOME/.walrus/adapters"
        current="$home"/\(quote(key + ".path")) bin=
        find_adapter() {
          root=
          [ -f "$current" ] && IFS= read -r root < "$current"
          bin="$root"/\(quote(String(first.dropFirst(prefix.count))))
          [ -n "$root" ] && [ -x "$bin" ]
        }
        if ! find_adapter; then
          echo "\(installingMark)" >&2
          command -v npm >/dev/null 2>&1 || fail \(quote("npm wasn’t found on \(device), so \(spec.name)’s adapter can’t be installed."))
          mkdir -p "$home" && tmp=$(mktemp -d "$home"/\(quote(key + ".XXXXXX"))) || fail "Can’t write to $home."
          (cd "$tmp" && echo '{"private":true}' > package.json &&
            npm i --save-exact --no-fund --no-audit --no-update-notifier \(quote(package)) </dev/null >&2) ||
            { rm -rf "${tmp:?}"; fail \(quote("Couldn’t install \(package) on \(device).")); }
          if find_adapter; then rm -rf "${tmp:?}"
          else printf '%s\\n' "$tmp" > "$tmp/path" && mv "$tmp/path" "$current"; fi
          find_adapter || fail \(quote("\(spec.name)’s adapter is missing after installing it on \(device)."))
        fi

        """
      if spec.id == "codex" {
        // As on this Mac: the bundled CLI lags behind the installed one's models.
        script += "[ -n \"${CODEX_PATH+x}\" ] || { c=$(command -v codex 2>/dev/null) && export CODEX_PATH=\"$c\"; }\n"
      }
      command = "\"$bin\""
    } else {
      guard !first.contains("$ADAPTERS") else {
        throw RemoteError(message: "\(spec.name) has a custom command, which can’t be used on another device.")
      }
      command = first.hasPrefix("~/") ? "\"$HOME\"/" + quote(String(first.dropFirst(2))) : quote(first)
      script += "command -v \(command) >/dev/null 2>&1 || fail \(quote("\(spec.name) isn’t installed on \(device) (\(first) wasn’t found)."))\n"
    }
    return script + """
      relay="$HOME/.walrus/"\(quote(RemoteRelay.fileName))
      if [ ! -f "$relay" ]; then
        printf '%s' \(quote(RemoteRelay.source)) > "$relay.$$" && mv "$relay.$$" "$relay" ||
          fail "Can’t write to $HOME/.walrus on "\(quote(device))"."
      fi
      exec node "$relay" attach \(quote(slot)) \(quote(spec.id)) "$PWD" \(command) \(args)

      """
  }

  /// The program that says an agent is on a device, as `AgentSpec.isInstalled` has it here:
  /// for npm adapters the agent's own CLI, which is also how the user signs in there.
  static func marker(_ spec: AgentSpec) -> String? {
    spec.npmPackage != nil ? CommandLine.split(spec.tuiCommand ?? spec.id).first : spec.command.first
  }

  static func probe(_ agents: [AgentSpec]) -> String {
    var script = prelude + """
      echo "walrus:os=$(uname -s)"
      printf 'walrus:home=%s\\n' "$HOME"
      echo "walrus:node=$(node --version 2>/dev/null)"
      command -v npm >/dev/null 2>&1 && echo "walrus:npm=1"

      """
    for spec in agents {
      guard let marker = marker(spec), !marker.contains("$ADAPTERS") else { continue }
      let command = marker.hasPrefix("~/") ? "\"$HOME\"/" + quote(String(marker.dropFirst(2))) : quote(marker)
      script += "command -v \(command) >/dev/null 2>&1 && echo \(quote("walrus:agent=" + spec.id))\n"
    }
    return script + "echo walrus:done=1\n"
  }

  /// The folder's real path and the folders in it. `~` is the device's home.
  static func list(_ path: String) -> String {
    let target =
      path.isEmpty || path == "~" ? "\"$HOME\""
      : path.hasPrefix("~/") ? "\"$HOME\"/" + quote(String(path.dropFirst(2))) : quote(path)
    // One entry per line, so a folder with a newline in its name is left out.
    return prelude + """
      cd -- \(target) 2>/dev/null || fail \(quote("There is no folder \(path) on this device, or it can’t be opened."))
      cr=$(printf '\\r')
      nl="
      "
      # The x keeps a line break at the very end, which $(…) would drop.
      p=$(pwd -P; printf x); p=${p%x}; p=${p%"$nl"}
      case "$p" in *"$nl"*|*"$cr"*) fail "Folders with a line break in their name can’t be used." ;; esac
      printf 'walrus:path=%s\\n' "$p"
      [ -e .git ] && echo "walrus:git=1"
      n=0
      for d in */; do
        [ -d "$d" ] || continue
        case "$d" in *"$nl"*|*"$cr"*) continue ;; esac
        printf 'walrus:dir=%s\\n' "${d%/}"
        n=$((n+1)); [ "$n" -ge 500 ] && break
      done
      echo walrus:done=1

      """
  }
}
