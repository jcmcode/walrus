#!/bin/bash
# Install (or reinstall) the latest Walrus release into /Applications.
#
#   curl -fsSL https://raw.githubusercontent.com/jcmcode/walrus/main/scripts/install.sh | bash
#
# Downloads Walrus.zip from the latest GitHub release. Files fetched with curl aren't
# quarantined, so there's no Gatekeeper prompt. After this, Walrus keeps itself up to date.
set -euo pipefail

REPO="jcmcode/walrus"
URL="https://github.com/$REPO/releases/latest/download/Walrus.zip"
DEST="/Applications/Walrus.app"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }

[ "$(uname -s)" = Darwin ] || { echo "Walrus is a macOS app." >&2; exit 1; }
[ "$(uname -m)" = arm64 ] || { echo "Walrus currently requires an Apple silicon Mac." >&2; exit 1; }
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 14 ] || { echo "Walrus requires macOS 14 or later." >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

say "Downloading the latest Walrus release"
curl -fL --progress-bar "$URL" -o "$tmp/Walrus.zip"
ditto -x -k "$tmp/Walrus.zip" "$tmp"
[ -d "$tmp/Walrus.app" ] || { echo "download didn't contain Walrus.app" >&2; exit 1; }

if pgrep -x Walrus >/dev/null; then
  say "Quitting the running Walrus"
  osascript -e 'quit app "Walrus"' >/dev/null 2>&1 || true
  for _ in $(seq 1 25); do pgrep -x Walrus >/dev/null || break; sleep 0.2; done
  pkill -x Walrus 2>/dev/null || true
fi

say "Installing to $DEST"
SUDO=""
[ -w /Applications ] || SUDO="sudo"
$SUDO rm -rf "$DEST"
$SUDO ditto "$tmp/Walrus.app" "$DEST"
$SUDO xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DEST/Contents/Info.plist")"
say "Installed Walrus $version"

command -v tmux >/dev/null || warn "tmux not found: terminals need it (brew install tmux)."
command -v node >/dev/null || warn "Node not found: the Claude and Codex chat adapters need it (brew install node)."

if [ "$EUID" -eq 0 ] && { [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = root ]; }; then
  say "Open Walrus in your user account to finish setup."
  exit 0
fi
as_installing_user() {
  if [ "$EUID" -eq 0 ]; then
    sudo -H -u "$SUDO_USER" -- "$@"
  else
    "$@"
  fi
}
# The installer on main can be newer than the published release.
if [ -f "$DEST/Contents/Resources/walrus-subagents/SKILL.md" ]; then
  as_installing_user "$DEST/Contents/MacOS/walrus-mcp" --sync-global-skill \
    || warn "Walrus will retry syncing the subagent skill on launch."
fi
as_installing_user open "$DEST"
