#!/bin/bash
# Install (or update) Walrus and any missing system prerequisites on macOS.
#
#   curl -fsSL https://raw.githubusercontent.com/jcmcode/walrus/main/scripts/install.sh | bash
#
# Assesses the system (Apple silicon, macOS 14+, git, tmux, Node.js >= 22 + npm, gh),
# installs anything outstanding via Homebrew (installing Homebrew first if needed),
# then downloads Walrus.zip from the latest GitHub release into /Applications/Walrus.app.
# Files fetched with curl aren't quarantined, so there's no Gatekeeper prompt.
# After this, Walrus keeps itself up to date.
#
# Options (pass via `bash -s -- <flags>`):
#   --check, --dry-run   Assess the system and print what would be installed, then exit.
#   --skip-deps          Install/update Walrus.app without installing system dependencies.
#   --no-open            Do not launch Walrus after installing.
#   -h, --help           Show this help message.
set -euo pipefail

REPO="jcmcode/walrus"
URL="https://github.com/$REPO/releases/latest/download/Walrus.zip"
DEST="/Applications/Walrus.app"
MIN_MACOS_MAJOR=14
MIN_NODE_MAJOR=22

CHECK_ONLY=0
SKIP_DEPS="${WALRUS_SKIP_DEPS:-0}"
NO_OPEN="${WALRUS_NO_OPEN:-0}"

usage() {
  cat <<'EOF'
Usage: install.sh [--check | --dry-run] [--skip-deps] [--no-open] [-h | --help]

Assesses your Mac for Walrus's requirements (git, tmux, Node.js >= 22 + npm,
GitHub CLI), installs any missing dependencies via Homebrew, and installs the
latest Walrus release into /Applications/Walrus.app.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check|--dry-run) CHECK_ONLY=1 ;;
    --skip-deps) SKIP_DEPS=1 ;;
    --no-open) NO_OPEN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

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

tmp=""
SUDO_KEEPALIVE_PID=""
cleanup() {
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  fi
  if [ -n "$tmp" ]; then
    rm -rf "$tmp"
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Hardware & OS preflight
# ---------------------------------------------------------------------------

[ "$(uname -s)" = Darwin ] || die "Walrus is a macOS app."

arch="$(uname -m)"
if [ "$arch" != arm64 ]; then
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
    die "This terminal is running under Rosetta ($arch) on Apple silicon. Re-run in a native shell:
  arch -arm64 bash -c 'curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | bash'"
  fi
  die "Walrus currently requires an Apple silicon Mac."
fi

macos_ver="$(sw_vers -productVersion)"
macos_major="${macos_ver%%.*}"
[ "$macos_major" -ge "$MIN_MACOS_MAJOR" ] \
  || die "Walrus requires macOS $MIN_MACOS_MAJOR or later (found macOS $macos_ver)."

# ---------------------------------------------------------------------------
# 2. User context & existing tool paths (mirrors WalrusCore/Shell.swift)
# ---------------------------------------------------------------------------

RUNNING_AS_PURE_ROOT=0
if [ "$EUID" -eq 0 ] && { [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = root ]; }; then
  RUNNING_AS_PURE_ROOT=1
fi

as_installing_user() {
  if [ "$EUID" -eq 0 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
    sudo -H -u "$SUDO_USER" -- "$@"
  else
    "$@"
  fi
}

if [ "$EUID" -eq 0 ] && [ "$RUNNING_AS_PURE_ROOT" = 0 ]; then
  TARGET_HOME="$(dscl . -read "/Users/$SUDO_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
  TARGET_HOME="${TARGET_HOME:-/Users/$SUDO_USER}"
  TARGET_SHELL="$(dscl . -read "/Users/$SUDO_USER" UserShell 2>/dev/null | awk '{print $2}' || true)"
  TARGET_SHELL="${TARGET_SHELL:-/bin/zsh}"
else
  TARGET_HOME="$HOME"
  TARGET_SHELL="${SHELL:-/bin/zsh}"
fi

BREW_FOUND_OFF_PATH=0
if ! command -v brew >/dev/null 2>&1 && [ -x /opt/homebrew/bin/brew ]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
  BREW_FOUND_OFF_PATH=1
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

# ---------------------------------------------------------------------------
# 3. Helper predicates
# ---------------------------------------------------------------------------

has_working_git() {
  local git_bin
  git_bin="$(command -v git 2>/dev/null || true)"
  [ -n "$git_bin" ] || return 1
  # /usr/bin/git is an xcrun shim on fresh macOS: invoking it without Command Line Tools
  # opens a GUI install prompt instead of returning cleanly.
  if [ "$git_bin" = "/usr/bin/git" ]; then
    xcode-select -p >/dev/null 2>&1 || return 1
  fi
  "$git_bin" --version >/dev/null 2>&1
}

git_version() {
  git --version 2>/dev/null | sed 's/^git version //' || true
}

node_version() {
  node -v 2>/dev/null || true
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

is_homebrew_path() {
  local p="$1"
  case "$p" in
    /opt/homebrew/*|/usr/local/Cellar/*) return 0 ;;
  esac
  if command -v brew >/dev/null 2>&1; then
    local prefix
    prefix="$(brew --prefix 2>/dev/null || true)"
    if [ -n "$prefix" ]; then
      case "$p" in
        "$prefix"/*) return 0 ;;
      esac
    fi
  fi
  return 1
}

ensure_sudo() {
  if ! sudo -n true 2>/dev/null; then
    if [ -r /dev/tty ]; then
      say "Administrator password may be required"
      sudo -v </dev/tty
    else
      die "Administrator privileges are required, but no interactive terminal is available."
    fi
  fi
  if [ -z "$SUDO_KEEPALIVE_PID" ]; then
    (
      sleep_pid=""
      trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
      while kill -0 "$$" 2>/dev/null; do
        sudo -n true 2>/dev/null || exit 0
        sleep 50 &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || exit 0
        sleep_pid=""
      done
    ) </dev/null >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
  fi
}

ADDED_BREW_SHELLENV=0
configure_brew_shellenv() {
  [ -x /opt/homebrew/bin/brew ] || return 0
  local shell_name profile line
  shell_name="$(basename "$TARGET_SHELL")"
  case "$shell_name" in
    zsh)
      profile="$TARGET_HOME/.zprofile"
      line='eval "$(/opt/homebrew/bin/brew shellenv)"'
      ;;
    bash)
      profile="$TARGET_HOME/.bash_profile"
      line='eval "$(/opt/homebrew/bin/brew shellenv)"'
      ;;
    fish)
      profile="$TARGET_HOME/.config/fish/config.fish"
      line='eval (/opt/homebrew/bin/brew shellenv)'
      as_installing_user mkdir -p "$(dirname "$profile")"
      ;;
    *)
      return 0
      ;;
  esac
  if [ ! -f "$profile" ] || ! grep -Fq '/opt/homebrew/bin/brew shellenv' "$profile"; then
    say "Adding Homebrew to $profile"
    as_installing_user /bin/sh -c 'printf "\n# Added by Walrus installer\n%s\n" "$1" >> "$2"' -- "$line" "$profile"
    ADDED_BREW_SHELLENV=1
  fi
}

install_homebrew() {
  say "Installing Homebrew (and macOS Command Line Tools if needed)"
  ensure_sudo
  local hb_script
  hb_script="$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  as_installing_user env NONINTERACTIVE=1 /bin/bash -c "$hb_script"
  if [ -x /opt/homebrew/bin/brew ]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
    configure_brew_shellenv
  elif command -v brew >/dev/null 2>&1; then
    eval "$(brew shellenv)"
  else
    die "Homebrew installation finished, but 'brew' was not found on PATH."
  fi
}

# ---------------------------------------------------------------------------
# 4. Assess system requirements
# ---------------------------------------------------------------------------

say "Assessing system requirements (macOS $macos_ver, Apple silicon)"

NEED_GIT=0
NEED_NODE_UPGRADE=0
NODE_MANAGER_OUTDATED=0
NODE_OUTDATED_BIN=""
NODE_OUTDATED_VER=""
BREW_INSTALL=()

# git
if has_working_git; then
  ok "git ($(git_version))"
else
  miss "git — needed for diffs, worktrees and file search"
  NEED_GIT=1
fi

# tmux
if command -v tmux >/dev/null 2>&1; then
  ok "tmux ($(tmux -V 2>/dev/null || echo installed))"
else
  miss "tmux — needed for persistent terminals, Terminal UI mode and usage tracking"
  BREW_INSTALL+=("tmux")
fi

# Node.js (>= 22) + npm
if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
  n_ver="$(node_version)"
  n_maj="$(node_major)"
  n_bin="$(command -v node)"
  if [ "$n_maj" -ge "$MIN_NODE_MAJOR" ]; then
    ok "Node.js ($n_ver) + npm"
  elif is_homebrew_path "$n_bin"; then
    miss "Node.js ($n_ver) — Claude's chat adapter requires Node $MIN_NODE_MAJOR+ (will upgrade via Homebrew)"
    if command -v brew >/dev/null 2>&1 && brew list --formula node >/dev/null 2>&1; then
      NEED_NODE_UPGRADE=1
    else
      BREW_INSTALL+=("node")
    fi
  elif [ "$n_bin" = "/usr/local/bin/node" ]; then
    miss "Node.js ($n_ver at $n_bin) — Claude's chat adapter requires Node $MIN_NODE_MAJOR+ (will install via Homebrew)"
    BREW_INSTALL+=("node")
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
  BREW_INSTALL+=("node")
fi

# GitHub CLI (gh)
if command -v gh >/dev/null 2>&1; then
  gh_ver="$(gh --version 2>/dev/null | awk 'NR==1 {print $3}' || true)"
  ok "GitHub CLI (gh ${gh_ver:-installed})"
else
  miss "GitHub CLI (gh) — needed for PRs, issues and CI badges"
  BREW_INSTALL+=("gh")
fi

# Agent CLIs (informational — users pick and sign into the agents they use)
FOUND_AGENTS=()
for agent in claude codex agy; do
  if command -v "$agent" >/dev/null 2>&1; then
    FOUND_AGENTS+=("$agent")
  fi
done
if [ "${#FOUND_AGENTS[@]}" -gt 0 ]; then
  ok "Agent CLIs: ${FOUND_AGENTS[*]}"
else
  info "Agent CLIs: none found yet (claude, codex, agy)"
fi

NEEDS_INSTALL=0
if [ "$NEED_GIT" = 1 ] || [ "$NEED_NODE_UPGRADE" = 1 ] || [ "${#BREW_INSTALL[@]}" -gt 0 ]; then
  NEEDS_INSTALL=1
fi

if [ "$CHECK_ONLY" = 1 ]; then
  if [ "$NEEDS_INSTALL" = 1 ]; then
    plan=()
    if ! command -v brew >/dev/null 2>&1; then
      plan+=("Homebrew")
    fi
    if [ "$NEED_GIT" = 1 ]; then
      plan+=("git")
    fi
    if [ "${#BREW_INSTALL[@]}" -gt 0 ]; then
      plan+=("${BREW_INSTALL[@]}")
    fi
    if [ "$NEED_NODE_UPGRADE" = 1 ]; then
      plan+=("node (upgrade)")
    fi
    say "Dry run: would install ${plan[*]} and Walrus.app"
  elif [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
    say "Dry run: no Homebrew installs needed (see Node.js warning below); would install/update Walrus.app"
  else
    say "Dry run: all system requirements are satisfied; would install/update Walrus.app"
  fi
  if [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
    warn "Node.js $NODE_OUTDATED_VER at $NODE_OUTDATED_BIN is managed outside Homebrew; upgrade it to Node $MIN_NODE_MAJOR+ in your version manager."
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# 5. Install any outstanding dependencies
# ---------------------------------------------------------------------------

if [ "$NEEDS_INSTALL" = 1 ]; then
  if [ "$SKIP_DEPS" = 1 ]; then
    warn "Skipping missing system dependencies (--skip-deps)."
  elif [ "$RUNNING_AS_PURE_ROOT" = 1 ]; then
    warn "Running as root without a user account; skipping Homebrew dependency install. Re-run as your normal user account to install missing dependencies automatically."
  else
    if ! command -v brew >/dev/null 2>&1; then
      install_homebrew
    elif [ "$BREW_FOUND_OFF_PATH" = 1 ]; then
      configure_brew_shellenv
    fi

    # Installing Homebrew also installs Xcode Command Line Tools (which provides working /usr/bin/git).
    if [ "$NEED_GIT" = 1 ] && ! has_working_git; then
      BREW_INSTALL+=("git")
    fi

    if [ "${#BREW_INSTALL[@]}" -gt 0 ]; then
      say "Installing missing dependencies via Homebrew: ${BREW_INSTALL[*]}"
      as_installing_user env HOMEBREW_NO_ENV_HINTS=1 brew install "${BREW_INSTALL[@]}"
    fi

    if [ "$NEED_NODE_UPGRADE" = 1 ]; then
      say "Upgrading Node.js via Homebrew"
      as_installing_user env HOMEBREW_NO_ENV_HINTS=1 brew upgrade node
    fi

    hash -r 2>/dev/null || true

    # Verify required tools are now usable.
    if ! has_working_git; then
      warn "git still does not appear ready; git diffs and worktrees may not work until git is installed."
    fi
    if ! command -v tmux >/dev/null 2>&1; then
      warn "tmux still not found on PATH; embedded terminals and Terminal UI mode need it."
    fi
    if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
      warn "Node.js / npm still not found on PATH; Claude and Codex chat adapters need them."
    elif [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
      warn "Node.js $(node_version) at $(command -v node) is still older than v$MIN_NODE_MAJOR (another Node on PATH may be taking precedence)."
    fi
  fi
fi

if [ "$NODE_MANAGER_OUTDATED" = 1 ]; then
  warn "Node.js $NODE_OUTDATED_VER at $NODE_OUTDATED_BIN is older than v$MIN_NODE_MAJOR. Claude's ACP adapter requires Node $MIN_NODE_MAJOR+ — upgrade it in your Node version manager (e.g. 'nvm install $MIN_NODE_MAJOR && nvm alias default $MIN_NODE_MAJOR')."
fi

# ---------------------------------------------------------------------------
# 6. Download & install Walrus.app
# ---------------------------------------------------------------------------

tmp="$(mktemp -d)"

say "Downloading the latest Walrus release"
curl -fL --progress-bar "$URL" -o "$tmp/Walrus.zip"
ditto -x -k "$tmp/Walrus.zip" "$tmp"
[ -d "$tmp/Walrus.app" ] || die "Download didn't contain Walrus.app."

# The installer on main may be newer than the published release.
supports_handoff() {
  /usr/libexec/PlistBuddy -c 'Print WalrusSessionHostVersion' "$1/Contents/Info.plist" >/dev/null 2>&1
}
if [ -e "$DEST" ] && pgrep -x Walrus >/dev/null; then
  if ! supports_handoff "$DEST" || ! supports_handoff "$tmp/Walrus.app"; then
    die "This update crosses a version without session handoff. Let active Chat turns finish, quit Walrus, and retry."
  fi
  as_installing_user "$DEST/Contents/MacOS/walrus-mcp" --prepare-update "$DEST" \
    || die "Walrus could not prepare for replacement. Let current turns finish, quit Walrus, and retry."
fi

say "Installing to $DEST"
SUDO=""
if [ ! -w /Applications ]; then
  ensure_sudo
  SUDO="sudo"
fi
if supports_handoff "$tmp/Walrus.app"; then
  $SUDO "$tmp/Walrus.app/Contents/MacOS/walrus-mcp" --replace-app "$tmp/Walrus.app" "$DEST"
else
  # A pre-handoff release can still be installed when Walrus is closed.
  $SUDO rm -rf "$DEST"
  $SUDO ditto "$tmp/Walrus.app" "$DEST"
fi
$SUDO xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DEST/Contents/Info.plist")"
say "Installed Walrus $version"

# ---------------------------------------------------------------------------
# 7. Skill sync, next steps & launch
# ---------------------------------------------------------------------------

if [ "$RUNNING_AS_PURE_ROOT" = 1 ]; then
  say "Open Walrus in your user account to finish setup."
  exit 0
fi

# The installer on main can be newer than the published release.
if [ -f "$DEST/Contents/Resources/walrus-subagents/SKILL.md" ]; then
  as_installing_user "$DEST/Contents/MacOS/walrus-mcp" --sync-global-skill \
    || warn "Walrus will retry syncing the subagent skill on launch."
fi

if [ "$ADDED_BREW_SHELLENV" = 1 ]; then
  info "Open a new terminal (or run 'eval \"\$(/opt/homebrew/bin/brew shellenv)\"') to use newly installed tools in this shell."
fi

if command -v gh >/dev/null 2>&1 && ! as_installing_user gh auth status >/dev/null 2>&1; then
  info "Optional: run 'gh auth login' to enable GitHub issues, PRs and CI badges."
fi

if [ "${#FOUND_AGENTS[@]}" -eq 0 ]; then
  say "Next step: install and sign into at least one coding agent CLI"
  info "Claude Code:  curl -fsSL https://claude.ai/install.sh | bash  (then run 'claude')"
  info "Codex:        npm install -g @openai/codex                     (then run 'codex')"
  info "Antigravity:  install 'agy' and sign in"
  info "Walrus automatically installs the Claude/Codex chat adapters on first use."
fi

if [ "$NO_OPEN" != 1 ]; then
  as_installing_user open "$DEST"
fi
