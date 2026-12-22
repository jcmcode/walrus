#!/bin/bash
# Install (or update) Walrus and any missing system prerequisites on macOS.
#
#   curl -fsSL https://raw.githubusercontent.com/jcmcode/walrus/main/scripts/install.sh | bash
#
# Assesses the system (Apple silicon, macOS 14+, git, tmux, Node.js >= 22 + npm, gh),
# installs anything outstanding via Homebrew (installing Homebrew first if needed),
# optionally helps install coding agent CLIs (Claude Code / Codex) when none are found,
# then downloads Walrus.zip from the latest GitHub release into /Applications/Walrus.app.
# Without an administrator account there is no Homebrew: Node.js then comes from
# nodejs.org into ~/.local, and Walrus goes to ~/Applications.
# Files fetched with curl aren't quarantined, so there's no Gatekeeper prompt.
# After this, Walrus keeps itself up to date.
#
# Options (pass via `bash -s -- <flags>`):
#   --check, --dry-run   Assess the system and print what would be installed, then exit.
#   --skip-deps          Install/update Walrus.app without installing system dependencies.
#   --deps-only          Install missing dependencies only; leave Walrus.app alone
#                        (what Walrus's own "Install Missing Tools" runs).
#   --skip-agents        Do not prompt to install coding agent CLIs when none are found.
#   -y, --yes            Install missing dependencies without asking first.
#   --no-open            Do not launch Walrus after installing.
#   -h, --help           Show this help message.
set -euo pipefail

main() {
  local REPO="jcmcode/walrus"
  local URL="https://github.com/$REPO/releases/latest/download/Walrus.zip"
  local DEST="/Applications/Walrus.app"
  local MIN_MACOS_MAJOR=14
  local MIN_NODE_MAJOR=22
  # Release line fetched from nodejs.org when Homebrew can't provide Node.js.
  local NODE_FALLBACK_LINE=24

  local CHECK_ONLY=0
  local SKIP_DEPS="${WALRUS_SKIP_DEPS:-0}"
  local DEPS_ONLY=0
  local SKIP_AGENTS="${WALRUS_SKIP_AGENTS:-0}"
  local NO_OPEN="${WALRUS_NO_OPEN:-0}"
  local ASSUME_YES="${WALRUS_YES:-0}"

  usage() {
    cat <<'EOF'
Usage: install.sh [--check | --dry-run] [--skip-deps | --deps-only] [--skip-agents] [-y | --yes] [--no-open] [-h | --help]

Assesses your Mac for Walrus's requirements (git, tmux, Node.js >= 22 + npm,
GitHub CLI), lists what is missing and asks before installing it via Homebrew
(--yes skips the question), optionally offers
to install Claude Code or Codex if no agent CLIs are found, and installs the
latest Walrus release into /Applications/Walrus.app.

Without an administrator account, Homebrew can't be installed: Node.js is then
installed from nodejs.org into ~/.local and Walrus into ~/Applications.
EOF
  }

  while [ $# -gt 0 ]; do
    case "$1" in
      --check|--dry-run) CHECK_ONLY=1 ;;
      --skip-deps) SKIP_DEPS=1 ;;
      --deps-only) DEPS_ONLY=1 ;;
      --skip-agents) SKIP_AGENTS=1 ;;
      --no-open) NO_OPEN=1 ;;
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  if [ "$SKIP_DEPS" = 1 ] && [ "$DEPS_ONLY" = 1 ]; then
    echo "--skip-deps and --deps-only can't be combined." >&2
    exit 2
  fi

  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
    C_DIM=$'\033[2m'
    C_RESET=$'\033[0m'
  else
    C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_DIM="" C_RESET=""
  fi

  say()  { printf '%s==>%s %s\n' "$C_BOLD" "$C_RESET" "$*"; }
  ok()   { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
  miss() { printf '  %s✗%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
  info() { printf '  %s·%s %s\n' "$C_DIM" "$C_RESET" "$*"; }
  warn() { printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
  die()  { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

  # Actually test opening /dev/tty: `[ -r /dev/tty ]` can succeed on macOS even without a controlling TTY.
  has_tty() {
    ( exec </dev/tty ) 2>/dev/null
  }

  tmp=""
  stage_app=""
  SUDO_KEEPALIVE_PID=""
  cleanup() {
    if [ -n "${SUDO_KEEPALIVE_PID:-}" ]; then
      kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [ -n "${stage_app:-}" ] && [ -e "$stage_app" ]; then
      /bin/rm -rf "$stage_app" 2>/dev/null || true
    fi
    if [ -n "${tmp:-}" ]; then
      /bin/rm -rf "$tmp" 2>/dev/null || true
    fi
  }
  trap cleanup EXIT

  # ---------------------------------------------------------------------------
  # 1. Hardware & OS preflight
  # ---------------------------------------------------------------------------

  [ "$(uname -s)" = Darwin ] || die "Walrus is a macOS app."

  local arch
  arch="$(uname -m)"
  if [ "$arch" != arm64 ]; then
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
      die "This terminal is running under Rosetta ($arch) on Apple silicon. Re-run in a native shell:
  /usr/bin/arch -arm64 /bin/bash -c 'curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | /bin/bash'"
    fi
    die "Walrus currently requires an Apple silicon Mac."
  fi

  local macos_ver macos_major
  macos_ver="$(sw_vers -productVersion)"
  macos_major="${macos_ver%%.*}"
  [ "$macos_major" -ge "$MIN_MACOS_MAJOR" ] \
    || die "Walrus requires macOS $MIN_MACOS_MAJOR or later (found macOS $macos_ver)."

  # ---------------------------------------------------------------------------
  # 2. User context & existing tool paths (mirrors WalrusCore/Shell.swift)
  # ---------------------------------------------------------------------------

  local RUNNING_AS_PURE_ROOT=0
  if [ "$EUID" -eq 0 ] && { [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = root ]; }; then
    RUNNING_AS_PURE_ROOT=1
  fi

  as_installing_user() {
    if [ "$EUID" -eq 0 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
      /usr/bin/sudo -H -u "$SUDO_USER" -- "$@"
    else
      "$@"
    fi
  }

  local TARGET_HOME TARGET_SHELL
  if [ "$EUID" -eq 0 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
    TARGET_HOME="$(dscl . -read "/Users/$SUDO_USER" NFSHomeDirectory 2>/dev/null | sed 's/^NFSHomeDirectory: //' || true)"
    TARGET_HOME="${TARGET_HOME:-/Users/$SUDO_USER}"
    TARGET_SHELL="$(dscl . -read "/Users/$SUDO_USER" UserShell 2>/dev/null | sed 's/^UserShell: //' || true)"
    TARGET_SHELL="${TARGET_SHELL:-/bin/zsh}"
  else
    TARGET_HOME="$HOME"
    TARGET_SHELL="${SHELL:-/bin/zsh}"
  fi

  # Homebrew's installer, the Command Line Tools and /Applications all need an administrator.
  local IS_ADMIN=0
  if [ "$EUID" -eq 0 ]; then
    IS_ADMIN=1
  elif /usr/bin/id -Gn 2>/dev/null | /usr/bin/tr ' ' '\n' | /usr/bin/grep -qx admin; then
    IS_ADMIN=1
  fi
  # The PATH the user's shell really has, before this script adds to it.
  local ORIG_PATH="$PATH"

  # Prefer native Apple silicon Homebrew (/opt/homebrew/bin/brew); ignore migrated Intel /usr/local/bin/brew.
  local BREW_BIN=""
  local BREW_FOUND_OFF_PATH=0
  discover_native_brew() {
    if [ -x /opt/homebrew/bin/brew ]; then
      BREW_BIN="/opt/homebrew/bin/brew"
      case ":$PATH:" in
        *":/opt/homebrew/bin:"*) ;;
        *) BREW_FOUND_OFF_PATH=1 ;;
      esac
      return 0
    fi
    local candidate prefix
    candidate="$(command -v brew 2>/dev/null || true)"
    if [ -n "$candidate" ]; then
      prefix="$(as_installing_user "$candidate" --prefix </dev/null 2>/dev/null || true)"
      if [ -n "$prefix" ] && [ "$prefix" != "/usr/local" ]; then
        BREW_BIN="$candidate"
        return 0
      fi
    fi
    BREW_BIN=""
    return 1
  }

  load_brew_shellenv() {
    [ -n "$BREW_BIN" ] || return 1
    local env_out
    env_out="$(as_installing_user "$BREW_BIN" shellenv bash </dev/null 2>/dev/null || true)"
    [ -n "$env_out" ] || return 1
    eval "$env_out"
  }

  if discover_native_brew; then
    load_brew_shellenv || true
  fi

  append_path_if_dir() {
    [ -d "$1" ] || return 0
    case ":$PATH:" in
      *":$1:"*) ;;
      *) PATH="$PATH:$1" ;;
    esac
  }
  append_path_if_dir "$TARGET_HOME/.local/bin"
  append_path_if_dir "/usr/local/bin"
  export PATH

  # Run user-environment probe commands as the target user with stdin closed so a child
  # never reads from the installer pipe or runs user-owned binaries as root.
  user_probe() {
    as_installing_user /usr/bin/env PATH="$PATH" "$@" </dev/null
  }

  # ---------------------------------------------------------------------------
  # 3. Helper predicates
  # ---------------------------------------------------------------------------

  is_xcrun_git_shim() {
    local p="$1"
    [ "$p" = "/usr/bin/git" ] && return 0
    local real
    real="$(readlink "$p" 2>/dev/null || true)"
    [ "$real" = "/usr/bin/git" ] && return 0
    return 1
  }

  has_working_git() {
    local git_bin resolved
    git_bin="$(command -v git 2>/dev/null || true)"
    [ -n "$git_bin" ] || return 1
    # /usr/bin/git is an xcrun shim on fresh macOS: check xcode-select + xcrun --find first
    # so we never pop up the GUI Command Line Tools install dialog.
    if is_xcrun_git_shim "$git_bin"; then
      xcode-select -p </dev/null >/dev/null 2>&1 || return 1
      resolved="$(xcrun --find git </dev/null 2>/dev/null || true)"
      [ -n "$resolved" ] && [ -x "$resolved" ] || return 1
      user_probe "$resolved" --version >/dev/null 2>&1
      return $?
    fi
    user_probe "$git_bin" --version >/dev/null 2>&1
  }

  git_version() {
    user_probe git --version 2>/dev/null | sed 's/^git version //' || true
  }

  node_version() {
    user_probe node -v 2>/dev/null || true
  }

  node_major() {
    local v
    v="$(node_version)"
    v="${v#v}"
    v="${v%%.*}"
    case "$v" in
      ''|*[!0-9]*) echo 0 ;;
      *) echo "$v" ;;
    esac
  }

  has_working_npm() {
    command -v npm >/dev/null 2>&1 || return 1
    user_probe npm --version >/dev/null 2>&1
  }

  is_homebrew_path() {
    local p="$1"
    case "$p" in
      /opt/homebrew/*|/usr/local/Cellar/*) return 0 ;;
    esac
    if [ -n "$BREW_BIN" ]; then
      local prefix
      prefix="$(as_installing_user "$BREW_BIN" --prefix </dev/null 2>/dev/null || true)"
      if [ -n "$prefix" ]; then
        case "$p" in
          "$prefix"/*) return 0 ;;
        esac
      fi
    fi
    return 1
  }

  ensure_sudo() {
    if [ "$EUID" -eq 0 ]; then
      return 0
    fi
    if ! /usr/bin/sudo -n true 2>/dev/null; then
      if has_tty; then
        say "Administrator password may be required"
        /usr/bin/sudo -v </dev/tty \
          || die "Could not get administrator privileges. Re-run from an administrator account, or pass --skip-deps to install only Walrus.app."
      else
        die "Administrator privileges are required, but no interactive terminal is available."
      fi
    fi
    if [ -z "$SUDO_KEEPALIVE_PID" ]; then
      (
        sleep_pid=""
        trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
        while kill -0 "$$" 2>/dev/null; do
          /usr/bin/sudo -n true 2>/dev/null || exit 0
          sleep 50 &
          sleep_pid=$!
          wait "$sleep_pid" 2>/dev/null || exit 0
          sleep_pid=""
        done
      ) </dev/null >/dev/null 2>&1 &
      SUDO_KEEPALIVE_PID=$!
    fi
  }

  local ADDED_BREW_SHELLENV=0
  configure_brew_shellenv() {
    [ -n "$BREW_BIN" ] && [ -x "$BREW_BIN" ] || return 0
    local shell_name profile line
    shell_name="$(basename "$TARGET_SHELL")"
    case "$shell_name" in
      zsh)
        profile="${ZDOTDIR:-$TARGET_HOME}/.zprofile"
        line="eval \"\$($BREW_BIN shellenv)\""
        ;;
      bash)
        # Preserve Bash login startup precedence so creating .bash_profile doesn't shadow .bash_login / .profile.
        if [ -f "$TARGET_HOME/.bash_profile" ]; then
          profile="$TARGET_HOME/.bash_profile"
        elif [ -f "$TARGET_HOME/.bash_login" ]; then
          profile="$TARGET_HOME/.bash_login"
        elif [ -f "$TARGET_HOME/.profile" ]; then
          profile="$TARGET_HOME/.profile"
        else
          profile="$TARGET_HOME/.bash_profile"
        fi
        line="eval \"\$($BREW_BIN shellenv)\""
        ;;
      fish)
        profile="${XDG_CONFIG_HOME:-$TARGET_HOME/.config}/fish/config.fish"
        line="eval ($BREW_BIN shellenv)"
        as_installing_user /bin/mkdir -p "$(dirname "$profile")" </dev/null
        ;;
      *)
        return 0
        ;;
    esac
    if [ ! -f "$profile" ] || ! grep -Eq '^[[:space:]]*[^#]*brew shellenv' "$profile"; then
      say "Adding Homebrew to $profile"
      if as_installing_user /bin/sh -c 'printf "\n# Added by Walrus installer\n%s\n" "$1" >> "$2"' -- "$line" "$profile" </dev/null; then
        ADDED_BREW_SHELLENV=1
      else
        warn "Could not update $profile automatically; add this line to your shell profile: $line"
      fi
    fi
  }

  install_homebrew() {
    say "Installing Homebrew (and macOS Command Line Tools if needed)"
    local hb_script
    hb_script="$(/usr/bin/curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh </dev/null)" \
      || die "Could not download the Homebrew installer. Check your internet connection and re-run."
    if [ "$EUID" -eq 0 ]; then
      if has_tty; then
        as_installing_user /bin/bash -c "$hb_script" </dev/tty
      else
        die "Homebrew cannot be bootstrapped non-interactively under sudo without a terminal. Re-run as your normal user account."
      fi
    elif has_tty; then
      ensure_sudo
      # Pass /dev/tty on stdin so Homebrew keeps its interactive CLT fallback if softwareupdate fails.
      NONINTERACTIVE=1 /bin/bash -c "$hb_script" </dev/tty
    else
      ensure_sudo
      NONINTERACTIVE=1 /bin/bash -c "$hb_script" </dev/null || die "Homebrew install failed headlessly. Run 'xcode-select --install' first, then re-run this installer."
    fi
    if discover_native_brew && load_brew_shellenv; then
      configure_brew_shellenv
    else
      die "Homebrew installation finished, but native 'brew' was not found on PATH."
    fi
  }

  node_ready() {
    command -v node >/dev/null 2>&1 && has_working_npm && [ "$(node_major)" -ge "$MIN_NODE_MAJOR" ]
  }

  # Node.js without Homebrew or an administrator: the official nodejs.org build, checked
  # against its published SHA-256 and unpacked into ~/.local (bin/node, bin/npm, lib/…).
  # npm's global prefix is then ~/.local too, so `npm install -g` needs no sudo.
  install_node_tarball() {
    local base="https://nodejs.org/dist/latest-v${NODE_FALLBACK_LINE}.x"
    local sums file expected actual dl top
    sums="$(/usr/bin/curl -fsSL "$base/SHASUMS256.txt" </dev/null)" || return 1
    file="$(printf '%s\n' "$sums" | /usr/bin/awk '$2 ~ /^node-v[0-9.]+-darwin-arm64\.tar\.gz$/ {print $2; exit}')"
    expected="$(printf '%s\n' "$sums" | /usr/bin/awk '$2 ~ /^node-v[0-9.]+-darwin-arm64\.tar\.gz$/ {print $1; exit}')"
    [ -n "$file" ] && [ -n "$expected" ] || return 1
    top="${file%.tar.gz}"
    say "Installing Node.js (${top#node-}) from nodejs.org into $TARGET_HOME/.local"
    dl="$(/usr/bin/mktemp -d)" || return 1
    /bin/chmod 755 "$dl"
    if ! /usr/bin/curl -fL --progress-bar "$base/$file" -o "$dl/$file" </dev/null; then
      /bin/rm -rf "$dl"
      return 1
    fi
    actual="$(/usr/bin/shasum -a 256 "$dl/$file" | /usr/bin/awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
      /bin/rm -rf "$dl"
      warn "The Node.js download did not match its published checksum; not installing it."
      return 1
    fi
    local status=0
    as_installing_user /bin/mkdir -p "$TARGET_HOME/.local" </dev/null \
      && as_installing_user /usr/bin/tar -xzf "$dl/$file" -C "$TARGET_HOME/.local" --strip-components=1 \
        --exclude "$top/CHANGELOG.md" --exclude "$top/LICENSE" --exclude "$top/README.md" </dev/null \
      || status=1
    /bin/rm -rf "$dl"
    [ "$status" = 0 ] || return 1
    # Ahead of an older Node elsewhere on PATH.
    PATH="$TARGET_HOME/.local/bin:$PATH"
    export PATH
    hash -r 2>/dev/null || true
    INSTALLED_TO_LOCAL_BIN=1
  }

  # ~/.local/bin isn't on a fresh Mac's PATH, so `claude` or `node` installed there would be
  # "command not found" in Terminal. Walrus itself always looks there.
  local INSTALLED_TO_LOCAL_BIN=0
  local ADDED_LOCAL_BIN=0
  configure_local_bin_path() {
    case ":$ORIG_PATH:" in
      *":$TARGET_HOME/.local/bin:"*) return 0 ;;
    esac
    local profile line
    case "$(basename "$TARGET_SHELL")" in
      zsh)
        profile="${ZDOTDIR:-$TARGET_HOME}/.zprofile"
        line='export PATH="$HOME/.local/bin:$PATH"'
        ;;
      bash)
        if [ -f "$TARGET_HOME/.bash_profile" ]; then
          profile="$TARGET_HOME/.bash_profile"
        elif [ -f "$TARGET_HOME/.bash_login" ]; then
          profile="$TARGET_HOME/.bash_login"
        elif [ -f "$TARGET_HOME/.profile" ]; then
          profile="$TARGET_HOME/.profile"
        else
          profile="$TARGET_HOME/.bash_profile"
        fi
        line='export PATH="$HOME/.local/bin:$PATH"'
        ;;
      fish)
        profile="${XDG_CONFIG_HOME:-$TARGET_HOME/.config}/fish/config.fish"
        line='fish_add_path $HOME/.local/bin'
        as_installing_user /bin/mkdir -p "$(dirname "$profile")" </dev/null
        ;;
      *)
        return 0
        ;;
    esac
    if [ -f "$profile" ] && grep -Eq '^[[:space:]]*[^#]*\.local/bin' "$profile"; then
      return 0
    fi
    say "Adding ~/.local/bin to PATH in $profile"
    if as_installing_user /bin/sh -c 'printf "\n# Added by Walrus installer\n%s\n" "$1" >> "$2"' -- "$line" "$profile" </dev/null; then
      ADDED_LOCAL_BIN=1
    else
      warn "Could not update $profile automatically; add this line to your shell profile: $line"
    fi
  }

  # ---------------------------------------------------------------------------
  # 4. Assess system requirements
  # ---------------------------------------------------------------------------

  say "Assessing system requirements (macOS $macos_ver, Apple silicon)"

  local NEED_GIT=0
  local NEED_NODE_UPGRADE=0
  local NODE_MANAGER_OUTDATED=0
  local NODE_OUTDATED_BIN=""
  local NODE_OUTDATED_VER=""
  local BREW_REQUIRED=()
  local BREW_OPTIONAL=()

  # git
  if has_working_git; then
    ok "git ($(git_version))"
  else
    miss "git — needed for diffs, worktrees and file search"
    NEED_GIT=1
  fi

  # tmux
  if command -v tmux >/dev/null 2>&1; then
    ok "tmux ($(user_probe tmux -V 2>/dev/null || echo installed))"
  else
    miss "tmux — needed for persistent terminals, Terminal UI mode and usage tracking"
    BREW_REQUIRED+=("tmux")
  fi

  # Node.js (>= 22) + npm
  if command -v node >/dev/null 2>&1 && has_working_npm; then
    local n_ver n_maj n_bin
    n_ver="$(node_version)"
    n_maj="$(node_major)"
    n_bin="$(command -v node)"
    if [ "$n_maj" -ge "$MIN_NODE_MAJOR" ]; then
      ok "Node.js ($n_ver) + npm"
    elif is_homebrew_path "$n_bin"; then
      miss "Node.js ($n_ver) — Claude's chat adapter requires Node $MIN_NODE_MAJOR+ (will upgrade via Homebrew)"
      if [ -n "$BREW_BIN" ] && as_installing_user "$BREW_BIN" list --formula node </dev/null >/dev/null 2>&1; then
        NEED_NODE_UPGRADE=1
      else
        BREW_REQUIRED+=("node")
      fi
    elif [ "$n_bin" = "/usr/local/bin/node" ]; then
      miss "Node.js ($n_ver at $n_bin) — Claude's chat adapter requires Node $MIN_NODE_MAJOR+ (will install via Homebrew)"
      BREW_REQUIRED+=("node")
    else
      miss "Node.js ($n_ver at $n_bin) — Claude's chat adapter requires Node $MIN_NODE_MAJOR+"
      NODE_MANAGER_OUTDATED=1
      NODE_OUTDATED_BIN="$n_bin"
      NODE_OUTDATED_VER="$n_ver"
    fi
  else
    if command -v node >/dev/null 2>&1; then
      miss "npm — needed to install the Claude and Codex chat adapters"
    else
      miss "Node.js >= $MIN_NODE_MAJOR + npm — needed for the Claude and Codex chat adapters"
    fi
    BREW_REQUIRED+=("node")
  fi

  # GitHub CLI (gh) — optional feature dependency (issues, PRs, CI badges)
  if command -v gh >/dev/null 2>&1; then
    local gh_ver
    gh_ver="$(user_probe gh --version 2>/dev/null | awk 'NR==1 {print $3}' || true)"
    ok "GitHub CLI (gh ${gh_ver:-installed})"
  else
    miss "GitHub CLI (gh) — optional, for PRs, issues and CI badges"
    BREW_OPTIONAL+=("gh")
  fi

  # Agent CLIs
  local FOUND_AGENTS=()
  local agent
  for agent in claude codex agy cursor-agent grok; do
    if command -v "$agent" >/dev/null 2>&1; then
      FOUND_AGENTS+=("$agent")
    fi
  done
  if [ "${#FOUND_AGENTS[@]}" -gt 0 ]; then
    ok "Agent CLIs: ${FOUND_AGENTS[*]}"
  else
    info "Agent CLIs: none found yet (claude, codex, agy, cursor-agent, grok)"
  fi

  local NEEDS_INSTALL=0
  if [ "$NEED_GIT" = 1 ] || [ "$NEED_NODE_UPGRADE" = 1 ] \
    || [ "${#BREW_REQUIRED[@]}" -gt 0 ] || [ "${#BREW_OPTIONAL[@]}" -gt 0 ]; then
    NEEDS_INSTALL=1
  fi

  # Homebrew is usable when it is already here or an administrator can install it.
  local CAN_BREW=0
  if [ "$RUNNING_AS_PURE_ROOT" = 0 ] && { [ -n "$BREW_BIN" ] || [ "$IS_ADMIN" = 1 ]; }; then
    CAN_BREW=1
  fi
  # --deps-only leaves the app alone, so the plan doesn't mention it.
  local AND_APP=" and Walrus.app" THEN_APP="; would install/update Walrus.app"
  if [ "$DEPS_ONLY" = 1 ]; then
    AND_APP=""
    THEN_APP=""
  fi

  # What only an administrator can add, for accounts that can't use Homebrew.
  admin_only_tools() {
    local out=""
    if ! has_working_git; then out="$out git (xcode-select --install),"; fi
    if ! command -v tmux >/dev/null 2>&1; then out="$out tmux (brew install tmux),"; fi
    if ! command -v gh >/dev/null 2>&1; then out="$out gh (optional; brew install gh),"; fi
    out="${out%,}"
    printf '%s' "${out# }"
  }

  if [ "$CHECK_ONLY" = 1 ]; then
    if [ "$SKIP_DEPS" = 1 ]; then
      say "Dry run (--skip-deps): skipping system dependencies; would install/update Walrus.app"
    elif [ "$NEEDS_INSTALL" = 1 ] && [ "$CAN_BREW" = 0 ]; then
      say "Dry run: this account can't install Homebrew (it needs an administrator)"
      if ! node_ready && [ "$NODE_MANAGER_OUTDATED" = 0 ]; then
        info "Would install Node.js from nodejs.org into $TARGET_HOME/.local"
      fi
      local left
      left="$(admin_only_tools)"
      [ -z "$left" ] || info "An administrator would need to install: $left"
      [ "$DEPS_ONLY" = 1 ] || info "Would install Walrus.app"
    elif [ "$NEEDS_INSTALL" = 1 ]; then
      local plan=()
      if [ -z "$BREW_BIN" ]; then
        plan+=("Homebrew")
      fi
      if [ "$NEED_GIT" = 1 ]; then
        plan+=("git")
      fi
      if [ "${#BREW_REQUIRED[@]}" -gt 0 ]; then
        plan+=("${BREW_REQUIRED[@]}")
      fi
      if [ "$NEED_NODE_UPGRADE" = 1 ]; then
        plan+=("node (upgrade)")
      fi
      if [ "${#BREW_OPTIONAL[@]}" -gt 0 ]; then
        plan+=("${BREW_OPTIONAL[@]}")
      fi
      say "Dry run: would install ${plan[*]}$AND_APP"
    elif [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
      say "Dry run: no Homebrew installs needed (see Node.js warning below)$THEN_APP"
    else
      say "Dry run: all system requirements are satisfied$THEN_APP"
    fi
    if [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
      warn "Node.js $NODE_OUTDATED_VER at $NODE_OUTDATED_BIN is managed outside Homebrew; upgrade it to Node $MIN_NODE_MAJOR+ in your version manager."
    fi
    exit 0
  fi

  # ---------------------------------------------------------------------------
  # 5. Install any outstanding dependencies
  # ---------------------------------------------------------------------------

  # Nothing outside Walrus.app is installed without a yes: say exactly what would be added
  # and wait for an answer. Declining still installs the app, which lists what is missing.
  local DEPS_DECLINED=0
  if [ "$NEEDS_INSTALL" = 1 ] && [ "$SKIP_DEPS" != 1 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ] \
    && { [ "$CAN_BREW" = 1 ] || { [ "$NODE_MANAGER_OUTDATED" = 0 ] && ! node_ready; }; }; then
    say "Walrus uses a few tools that aren't on this Mac yet. This would install:"
    if [ "$CAN_BREW" = 1 ]; then
      if [ -z "$BREW_BIN" ]; then
        info "Homebrew — the package manager that installs the rest (asks for your Mac password)"
      fi
      if [ "$NEED_GIT" = 1 ]; then
        info "git — Apple's Command Line Tools, for diffs and worktrees"
      fi
      local dep
      if [ "${#BREW_REQUIRED[@]}" -gt 0 ]; then
        for dep in "${BREW_REQUIRED[@]}"; do
          case "$dep" in
            tmux) info "tmux — terminals that survive restarts, Terminal UI mode, usage limits" ;;
            node) info "Node.js — runs the Claude and Codex chat adapters" ;;
            *) info "$dep" ;;
          esac
        done
      fi
      if [ "$NEED_NODE_UPGRADE" = 1 ]; then
        info "Node.js — upgrade to $MIN_NODE_MAJOR or later for the Claude and Codex chat adapters"
      fi
      if [ "${#BREW_OPTIONAL[@]}" -gt 0 ]; then
        info "GitHub CLI (gh) — optional, for pull requests, issues and CI status"
      fi
    else
      info "Node.js — from nodejs.org into $TARGET_HOME/.local, for the Claude and Codex chat adapters"
    fi
    if [ "$ASSUME_YES" = 1 ]; then
      info "Installing (--yes)."
    elif has_tty; then
      local answer=""
      printf '  Install these now? [Y/n]: '
      read -r answer </dev/tty || answer="n"
      case "$answer" in
        ''|[Yy]|[Yy][Ee][Ss]) ;;
        *) DEPS_DECLINED=1 ;;
      esac
    else
      DEPS_DECLINED=1
      warn "No terminal to ask in, so nothing was installed. Re-run with --yes to install these."
    fi
    if [ "$DEPS_DECLINED" = 1 ]; then
      SKIP_DEPS=1
      info "Skipped. Walrus shows what is missing under Set Up Walrus, and you can re-run this installer any time."
    fi
  fi

  if [ "$NEEDS_INSTALL" = 1 ]; then
    if [ "$DEPS_DECLINED" = 1 ]; then
      :
    elif [ "$SKIP_DEPS" = 1 ]; then
      warn "Skipping missing system dependencies (--skip-deps)."
    elif [ "$RUNNING_AS_PURE_ROOT" = 1 ]; then
      warn "Running as root without a user account; skipping Homebrew dependency install. Re-run as your normal user account to install missing dependencies automatically."
    elif [ "$CAN_BREW" = 0 ]; then
      say "This account isn't an administrator, so Homebrew can't be installed here"
      info "Continuing with what doesn't need one."
    else
      if [ -z "$BREW_BIN" ]; then
        install_homebrew
      elif [ "$BREW_FOUND_OFF_PATH" = 1 ]; then
        configure_brew_shellenv
      fi

      # Installing Homebrew also installs Xcode Command Line Tools (which provides working /usr/bin/git).
      if [ "$NEED_GIT" = 1 ] && ! has_working_git; then
        BREW_REQUIRED+=("git")
      fi

      if [ "${#BREW_REQUIRED[@]}" -gt 0 ]; then
        say "Installing required dependencies via Homebrew: ${BREW_REQUIRED[*]}"
        if ! as_installing_user /usr/bin/env HOMEBREW_NO_ENV_HINTS=1 "$BREW_BIN" install "${BREW_REQUIRED[@]}" </dev/null; then
          # Retry one-by-one so one failing formula (e.g. node on older macOS) doesn't block tmux/git.
          local pkg
          for pkg in "${BREW_REQUIRED[@]}"; do
            if ! as_installing_user /usr/bin/env HOMEBREW_NO_ENV_HINTS=1 "$BREW_BIN" list --formula "$pkg" </dev/null >/dev/null 2>&1; then
              as_installing_user /usr/bin/env HOMEBREW_NO_ENV_HINTS=1 "$BREW_BIN" install "$pkg" </dev/null \
                || warn "Failed to install '$pkg' via Homebrew."
            fi
          done
        fi
      fi

      if [ "$NEED_NODE_UPGRADE" = 1 ]; then
        say "Upgrading Node.js via Homebrew"
        as_installing_user /usr/bin/env HOMEBREW_NO_ENV_HINTS=1 "$BREW_BIN" upgrade node </dev/null \
          || warn "Failed to upgrade Node.js via Homebrew."
      fi

      if [ "${#BREW_OPTIONAL[@]}" -gt 0 ]; then
        say "Installing optional dependencies via Homebrew: ${BREW_OPTIONAL[*]}"
        as_installing_user /usr/bin/env HOMEBREW_NO_ENV_HINTS=1 "$BREW_BIN" install "${BREW_OPTIONAL[@]}" </dev/null \
          || warn "Could not install optional tool (${BREW_OPTIONAL[*]}); you can install it later with 'brew install ${BREW_OPTIONAL[*]}'."
      fi

      hash -r 2>/dev/null || true
    fi

    if [ "$SKIP_DEPS" != 1 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
      # Homebrew couldn't provide Node.js (no administrator, or no bottle for this macOS).
      if [ "$NODE_MANAGER_OUTDATED" = 0 ] && ! node_ready; then
        install_node_tarball \
          || warn "Could not install Node.js from nodejs.org."
      fi

      # Verify required tools are now usable.
      local admin_hint=""
      [ "$CAN_BREW" = 1 ] || admin_hint=" Ask an administrator of this Mac to install it."
      if ! has_working_git; then
        warn "git is not ready; run 'xcode-select --install' or 'brew install git' for diffs and worktrees.$admin_hint"
      fi
      if ! command -v tmux >/dev/null 2>&1; then
        warn "tmux was not found; chats work without it, but persistent terminals, Terminal UI mode and usage tracking need it (brew install tmux).$admin_hint"
      fi
      if ! command -v node >/dev/null 2>&1 || ! has_working_npm; then
        warn "Node.js / npm still not ready on PATH; install Node.js $MIN_NODE_MAJOR+ from https://nodejs.org for the Claude and Codex chat adapters."
      elif [ "$NODE_MANAGER_OUTDATED" = 0 ] && [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
        warn "Node.js $(node_version) at $(command -v node) is still older than v$MIN_NODE_MAJOR (another Node on PATH is taking precedence)."
      fi
    fi
  fi

  if [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
    warn "Node.js $NODE_OUTDATED_VER at $NODE_OUTDATED_BIN is older than v$MIN_NODE_MAJOR. Claude's chat adapter requires Node $MIN_NODE_MAJOR+ — upgrade it in your Node version manager (nvm, fnm, volta, mise, or asdf)."
  fi

  # ---------------------------------------------------------------------------
  # 6. Optional interactive agent CLI setup (only when zero CLIs are found)
  # ---------------------------------------------------------------------------

  local JUST_INSTALLED_AGENTS=0
  if [ "${#FOUND_AGENTS[@]}" -eq 0 ] && [ "$SKIP_DEPS" != 1 ] && [ "$SKIP_AGENTS" != 1 ] \
    && [ "$RUNNING_AS_PURE_ROOT" = 0 ] && has_tty; then
    say "No coding agent CLIs found yet"
    info "Walrus works with Claude Code, Codex, and Antigravity (agy)."
    printf '  Install any now?\n'
    printf '    1) Claude Code\n'
    printf '    2) Codex\n'
    printf '    3) Both Claude Code and Codex\n'
    printf '    4) Skip for now\n'
    local choice=""
    printf '  Choice [4]: '
    read -r choice </dev/tty || choice="4"
    case "${choice:-4}" in
      1|3)
        say "Installing Claude Code"
        local claude_script
        if claude_script="$(/usr/bin/curl -fsSL https://claude.ai/install.sh </dev/null)"; then
          as_installing_user /bin/bash -c "$claude_script" </dev/null \
            || warn "Claude Code install failed; install later via https://code.claude.com/docs/en/setup"
        else
          warn "Could not download Claude Code installer; see https://code.claude.com/docs/en/setup"
        fi
        append_path_if_dir "$TARGET_HOME/.local/bin"
        export PATH
        hash -r 2>/dev/null || true
        if command -v claude >/dev/null 2>&1; then
          FOUND_AGENTS+=("claude")
          JUST_INSTALLED_AGENTS=1
          [ ! -x "$TARGET_HOME/.local/bin/claude" ] || INSTALLED_TO_LOCAL_BIN=1
          ok "Installed Claude Code"
        fi
        ;;
    esac
    case "${choice:-4}" in
      2|3)
        if has_working_npm; then
          say "Installing Codex CLI"
          if user_probe npm install -g @openai/codex; then
            hash -r 2>/dev/null || true
            if command -v codex >/dev/null 2>&1; then
              FOUND_AGENTS+=("codex")
              JUST_INSTALLED_AGENTS=1
              ok "Installed Codex CLI"
            fi
          else
            warn "Codex CLI install failed; install later with 'npm install -g @openai/codex'"
          fi
        else
          warn "Skipping Codex CLI install because npm is not available yet."
        fi
        ;;
    esac
  fi

  if [ "$INSTALLED_TO_LOCAL_BIN" = 1 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
    configure_local_bin_path
  fi

  print_next_steps() {
    if [ "$ADDED_BREW_SHELLENV" = 1 ] || [ "$ADDED_LOCAL_BIN" = 1 ]; then
      info "Open a new Terminal window to use the newly installed tools there."
    fi

    if command -v gh >/dev/null 2>&1 && ! as_installing_user gh auth status </dev/null >/dev/null 2>&1; then
      info "Optional: run 'gh auth login' to enable GitHub issues, PRs and CI badges."
    fi

    if [ "${#FOUND_AGENTS[@]}" -eq 0 ]; then
      say "Next step: install and sign into at least one coding agent"
      info "Claude Code:  curl -fsSL https://claude.ai/install.sh | bash   (https://code.claude.com/docs/en/setup)"
      info "Codex:        npm install -g @openai/codex                      (https://github.com/openai/codex#quickstart)"
      info "Antigravity:  https://antigravity.google/docs/getting-started?tab=cli"
      info "Walrus automatically installs the Claude/Codex chat adapters on first use."
    elif [ "$JUST_INSTALLED_AGENTS" = 1 ]; then
      say "Next step: sign in to your coding agent"
      info "Open a new Terminal window and run 'claude' (Claude Code) or 'codex login' (Codex), then follow the prompts."
      info "After that, add a project in Walrus and start an agent session."
    else
      info "Detected agents: ${FOUND_AGENTS[*]} — make sure you're signed in (e.g. 'claude', 'codex login', or 'agy'), then add a project in Walrus."
    fi
  }

  if [ "$DEPS_ONLY" = 1 ]; then
    print_next_steps
    say "Done. Return to Walrus: it picks up the new tools when you switch back to it."
    exit 0
  fi

  # ---------------------------------------------------------------------------
  # 7. Download, validate & install Walrus.app
  # ---------------------------------------------------------------------------

  # /Applications takes an administrator. Without one Walrus goes to ~/Applications, which
  # Launchpad and Spotlight list too. A copy already installed in either place is updated
  # where it is, so there are never two.
  local USER_DEST="$TARGET_HOME/Applications/Walrus.app"
  if [ ! -e "$DEST" ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
    if [ -e "$USER_DEST" ]; then
      DEST="$USER_DEST"
    elif [ ! -w /Applications ] && [ "$IS_ADMIN" = 0 ]; then
      as_installing_user /bin/mkdir -p "$TARGET_HOME/Applications" </dev/null
      DEST="$USER_DEST"
    fi
  elif [ -e "$DEST" ] && [ "$IS_ADMIN" = 0 ] && { [ ! -w "$DEST" ] || [ ! -O "$DEST" ]; }; then
    die "Walrus is already installed at $DEST by another account. Ask an administrator of this Mac to update it there (or to remove it, then re-run this installer)."
  fi
  local DEST_DIR
  DEST_DIR="$(dirname "$DEST")"

  tmp="$(/usr/bin/mktemp -d)"

  say "Downloading the latest Walrus release"
  /usr/bin/curl -fL --progress-bar "$URL" -o "$tmp/Walrus.zip" </dev/null \
    || die "Could not download Walrus. Check your internet connection and re-run."
  /usr/bin/ditto -x -k "$tmp/Walrus.zip" "$tmp" </dev/null
  [ -d "$tmp/Walrus.app" ] || die "Download didn't contain Walrus.app."

  # Validate the downloaded bundle before touching any existing installation.
  local bid exe_name version
  bid="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$tmp/Walrus.app/Contents/Info.plist" 2>/dev/null || true)"
  [ "$bid" = "dev.jcmcode.walrus" ] || die "Downloaded bundle has unexpected identifier: ${bid:-<missing>}"
  exe_name="$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$tmp/Walrus.app/Contents/Info.plist" 2>/dev/null || true)"
  [ -n "$exe_name" ] && [ -x "$tmp/Walrus.app/Contents/MacOS/$exe_name" ] \
    || die "Downloaded Walrus.app is missing its executable."
  version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$tmp/Walrus.app/Contents/Info.plist" 2>/dev/null || true)"
  [ -n "$version" ] || die "Downloaded Walrus.app is missing its version."
  /usr/bin/codesign --verify --deep --strict "$tmp/Walrus.app" </dev/null 2>/dev/null \
    || die "Downloaded Walrus.app failed code signature verification."

  # The installer on main may be newer than the published release.
  supports_handoff() {
    /usr/libexec/PlistBuddy -c 'Print WalrusSessionHostVersion' "$1/Contents/Info.plist" >/dev/null 2>&1
  }
  if [ -e "$DEST" ] && /usr/bin/pgrep -f "^$DEST/Contents/MacOS/Walrus" >/dev/null 2>&1; then
    if ! supports_handoff "$DEST" || ! supports_handoff "$tmp/Walrus.app"; then
      die "This update crosses a version without session handoff. Let active Chat turns finish, quit Walrus, and retry."
    fi
    as_installing_user "$DEST/Contents/MacOS/walrus-mcp" --prepare-update "$DEST" </dev/null \
      || die "Walrus could not prepare for replacement. Let current turns finish, quit Walrus, and retry."
  fi

  say "Installing Walrus $version to $DEST"
  local SUDO=""
  if [ ! -w "$DEST_DIR" ] || { [ -e "$DEST" ] && { [ ! -w "$DEST" ] || [ ! -O "$DEST" ]; }; }; then
    ensure_sudo
    SUDO="/usr/bin/sudo"
  fi
  if supports_handoff "$tmp/Walrus.app"; then
    $SUDO "$tmp/Walrus.app/Contents/MacOS/walrus-mcp" --replace-app "$tmp/Walrus.app" "$DEST" </dev/null
  else
    # Pre-handoff fallback: same-volume stage and atomic swap with rollback.
    stage_app="$DEST_DIR/.Walrus.app.new.$$"
    local backup_app="$DEST_DIR/.Walrus.app.old.$$"
    $SUDO /bin/rm -rf "$stage_app" "$backup_app"
    $SUDO /usr/bin/ditto "$tmp/Walrus.app" "$stage_app" </dev/null
    $SUDO /usr/bin/xattr -dr com.apple.quarantine "$stage_app" 2>/dev/null || true
    if [ -e "$DEST" ]; then
      $SUDO /bin/mv "$DEST" "$backup_app"
    fi
    if ! $SUDO /bin/mv "$stage_app" "$DEST"; then
      [ -e "$backup_app" ] && $SUDO /bin/mv "$backup_app" "$DEST" || true
      die "Failed to move Walrus.app into place."
    fi
    stage_app=""
    [ -e "$backup_app" ] && $SUDO /bin/rm -rf "$backup_app" || true
  fi
  $SUDO /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

  say "Installed Walrus $version"

  # ---------------------------------------------------------------------------
  # 8. Skill sync, next steps & launch
  # ---------------------------------------------------------------------------

  if [ "$RUNNING_AS_PURE_ROOT" = 1 ]; then
    say "Open Walrus in your user account to finish setup."
    exit 0
  fi

  # The installer on main can be newer than the published release.
  if [ -f "$DEST/Contents/Resources/walrus-subagents/SKILL.md" ]; then
    as_installing_user "$DEST/Contents/MacOS/walrus-mcp" --sync-global-skill </dev/null \
      || warn "Walrus will retry syncing the subagent skill on launch."
  fi

  print_next_steps

  if [ "$NO_OPEN" != 1 ]; then
    as_installing_user /usr/bin/open "$DEST" </dev/null \
      || warn "Installed at $DEST — open Walrus from Applications."
  fi
}

main "$@"
