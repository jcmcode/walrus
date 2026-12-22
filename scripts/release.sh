#!/bin/bash
# Publish a Walrus release that installed copies pick up through Sparkle.
#
#   scripts/release.sh                  # auto version: <VERSION file>.<commits since it changed>, e.g. 0.1.3
#   scripts/release.sh 0.2.0            # notes = commit subjects since the previous tag
#   scripts/release.sh 0.2.0 --notes "Fixed X, added Y"
#   scripts/release.sh 0.2.0 --dry-run  # build, sign and write build/release/ only
#
# Builds Walrus.app, zips it, signs the zip with the Sparkle EdDSA key in your login
# keychain (created once with Sparkle's generate_keys), writes appcast.xml, tags vX.Y.Z and
# creates the GitHub release with both files. CI (.github/workflows/release.yml) runs this on
# every push to main, signing with the SPARKLE_PRIVATE_KEY secret via SPARKLE_KEY_FILE. Apps check
# https://github.com/jcmcode/walrus/releases/latest/download/appcast.xml, so the newest
# release's appcast is always the one served.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="jcmcode/walrus"
VERSION=""
if [ $# -gt 0 ] && [[ "$1" != --* ]]; then VERSION="$1"; shift; fi
# No explicit version: MAJOR.MINOR from the VERSION file, patch = commits since VERSION last
# changed (so editing VERSION to 0.2 restarts at 0.2.0). Uncommitted VERSION counts as patch 0.
if [ -z "$VERSION" ]; then
  since="$(git log -1 --format=%H -- VERSION)"
  patch=0
  [ -n "$since" ] && patch="$(git rev-list --count "$since..HEAD")"
  VERSION="$(tr -d '[:space:]' < VERSION).$patch"
fi
NOTES=""
DRY=0
while [ $# -gt 0 ]; do
  case $1 in
    --notes) NOTES="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: scripts/release.sh [X.Y.Z] [--notes \"...\"] [--dry-run]" >&2
  exit 2
fi
TAG="v$VERSION"

if [ "$DRY" = 0 ]; then
  [ "$(git branch --show-current)" = main ] || { echo "release from main" >&2; exit 1; }
  [ -z "$(git status --porcelain)" ] || { echo "working tree not clean" >&2; exit 1; }
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && { echo "$TAG already exists" >&2; exit 1; }
  if [ -z "${CI:-}" ]; then
    git fetch -q origin main
    [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
      || { echo "push main first (HEAD differs from origin/main)" >&2; exit 1; }
  fi
  command -v gh >/dev/null || { echo "gh CLI required" >&2; exit 1; }
fi

WALRUS_VERSION="$VERSION" scripts/bundle.sh
# The bundle build resolves Sparkle, including on a clean checkout.
SIGN_UPDATE="$(find .build/artifacts -path '*/Sparkle/bin/sign_update' -type f -print -quit)"
[ -x "$SIGN_UPDATE" ] || { echo "Sparkle sign_update not found" >&2; exit 1; }

APP="build/Walrus.app"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$APP/Contents/Info.plist")"

OUT="build/release"
rm -rf "$OUT"
mkdir -p "$OUT"
# Fixed asset names so releases/latest/download/Walrus.dmg (and .zip) are permanent links.
ZIP="Walrus.zip"
DMG="Walrus.dmg"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/$ZIP"
# Drag-to-install disk image: Walrus.app next to an Applications shortcut.
STAGE="$(mktemp -d)"
ditto "$APP" "$STAGE/Walrus.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Walrus $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$OUT/$DMG"
rm -rf "$STAGE"
# Prints: sparkle:edSignature="..." length="..."
# Key: SPARKLE_KEY_FILE (CI) or the login keychain (local).
SIG_ATTRS="$("$SIGN_UPDATE" ${SPARKLE_KEY_FILE:+--ed-key-file "$SPARKLE_KEY_FILE"} "$OUT/$ZIP")"
[[ "$SIG_ATTRS" == *edSignature* ]] || { echo "signing failed: $SIG_ATTRS" >&2; exit 1; }

if [ -z "$NOTES" ]; then
  PREV="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
  RANGE="${PREV:+$PREV..}HEAD"
  NOTES="$(git log --no-merges -n 40 --format='- %s' "$RANGE")"
fi
# 0.x releases are betas until 1.0.
if [ "${VERSION%%.*}" = 0 ]; then TITLE="Walrus $VERSION (Beta)"; else TITLE="Walrus $VERSION"; fi
esc() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
NOTES_HTML="<ul>$(printf '%s\n' "$NOTES" | sed -n 's/^- //p' | esc | sed 's|.*|<li>&</li>|' | tr -d '\n')</ul>"
[ "$NOTES_HTML" = "<ul></ul>" ] && NOTES_HTML="<p>$(printf '%s' "$NOTES" | esc)</p>"

cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Walrus</title>
    <link>https://github.com/$REPO</link>
    <item>
      <title>$TITLE</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES_HTML]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/$TAG/$ZIP" type="application/octet-stream" $SIG_ATTRS />
    </item>
  </channel>
</rss>
XML
echo "wrote $OUT/$DMG, $OUT/$ZIP and $OUT/appcast.xml (build $BUILD)"

if [ "$DRY" = 1 ]; then
  echo "dry run: not tagging or publishing"
  exit 0
fi

git tag -a "$TAG" -m "Walrus $VERSION"
git push -q origin "$TAG"
BODY="$NOTES

### Install
\`\`\`sh
curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | bash
\`\`\`
Or download **Walrus.dmg** below and drag Walrus to Applications. The first time you open it, macOS
may say it can't verify the developer: open **System Settings › Privacy & Security** and click
**Open Anyway** (once). After that, Walrus updates itself (Walrus › Check for Updates…).

Apple silicon, macOS 14+. The one-line installer checks your system, installs missing
prerequisites via Homebrew (git, tmux, Node.js 22+, optional gh), and can help install Claude Code
or Codex if no agent CLIs are found (use \`--skip-deps\` to install Walrus.app only). After a disk
image install, Walrus lists what is missing on first launch and can install it for you."
gh release create "$TAG" "$OUT/$DMG" "$OUT/$ZIP" "$OUT/appcast.xml" -R "$REPO" \
  --title "$TITLE" --notes "$BODY"
echo "published $TAG"
