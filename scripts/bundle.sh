#!/bin/bash
# Build Walrus.app. Usage: scripts/bundle.sh [--install] [--debug]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=release
INSTALL=0
for a in "$@"; do
  case $a in
    --install) INSTALL=1 ;;
    --debug) CONFIG=debug ;;
  esac
done
# SwiftPM embeds its build directory in resource lookup. Swift also embeds source
# paths in runtime diagnostics, even after stripping debug symbols.
SCRATCH="$(mktemp -d /tmp/walrus-bundle.XXXXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/source/Tests"
cp -R Package.swift Package.resolved Sources "$SCRATCH/source/"
cp -R Tests/WalrusTests "$SCRATCH/source/Tests/"
BUILD_FLAGS=(--package-path "$SCRATCH/source" --scratch-path "$SCRATCH/build" -c "$CONFIG")
swift build "${BUILD_FLAGS[@]}" --product Walrus
swift build "${BUILD_FLAGS[@]}" --product walrus-mcp
BIN="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
APP="build/Walrus.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/walrus-subagents"
cp "$BIN/Walrus" "$APP/Contents/MacOS/Walrus"
cp "$BIN/walrus-mcp" "$APP/Contents/MacOS/walrus-mcp"
xcrun strip -S "$APP/Contents/MacOS/Walrus" "$APP/Contents/MacOS/walrus-mcp"
if LC_ALL=C grep -aFq -e "$HOME/" -e "$(pwd -P)/" "$APP/Contents/MacOS/"*; then
  echo "The bundled executables contain a builder home or checkout path." >&2
  exit 1
fi
"$BIN/walrus-mcp" --print-global-skill > "$APP/Contents/Resources/walrus-subagents/SKILL.md"
# SwiftPM resource bundles (libghostty resources etc.)
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# The installer, for Set Up Walrus › Install Missing Tools (`install.sh --deps-only` in Terminal):
# a disk image install never ran it, and the bundled copy always matches this build.
cp scripts/install.sh "$APP/Contents/Resources/install.sh"
# Sparkle (auto-updates). The executable's rpath includes @executable_path/../Frameworks.
mkdir -p "$APP/Contents/Frameworks"
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
if [ -n "${WALRUS_SIGN_TOOL_OUTPUT:-}" ]; then
  sign_tool="$(find "$SCRATCH/build/artifacts" -path '*/Sparkle/bin/sign_update' -type f -print -quit)"
  cp "$sign_tool" "$WALRUS_SIGN_TOOL_OUTPUT"
fi
# Marketing version: WALRUS_VERSION (set by scripts/release.sh), else the latest vX.Y.Z tag.
# Build number: UTC timestamp of the build. Sparkle orders releases by it, so it must only ever
# grow; a timestamp keeps doing that even if git history is rewritten.
VERSION="${WALRUS_VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.1.0}"
BUILD="${WALRUS_BUILD:-$(date -u +%Y%m%d%H%M)}"
FEED_URL="${WALRUS_FEED_URL:-https://github.com/jcmcode/walrus/releases/latest/download/appcast.xml}"
SPARKLE_PUBLIC_KEY="iDCHWYwWiMeB14tQlY9OA/iB/AZSoVeCj6ZKSMpC7T4="
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Walrus</string>
  <key>CFBundleDisplayName</key><string>Walrus</string>
  <key>CFBundleIdentifier</key><string>dev.jcmcode.walrus</string>
  <key>CFBundleExecutable</key><string>Walrus</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>WalrusSessionHostVersion</key><integer>1</integer>
  <key>SUFeedURL</key><string>${FEED_URL}</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_KEY}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppTransportSecurity</key><dict>
    <!-- The built-in browser loads plain-http dev servers (app.localhost) and, when the user
         allows other sites, http pages. Walrus's own policy decides what it may open. -->
    <key>NSAllowsArbitraryLoadsInWebContent</key><true/>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>dev.jcmcode.walrus.session</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    <key>UTTypeDescription</key><string>Walrus session</string>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>dev.jcmcode.walrus.thread-group</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    <key>UTTypeDescription</key><string>Walrus thread group</string>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>dev.jcmcode.walrus.editor-tab</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    <key>UTTypeDescription</key><string>Walrus editor tab</string>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>dev.jcmcode.walrus.file</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    <key>UTTypeDescription</key><string>Walrus file</string>
  </dict></array>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict></plist>
PLIST
if ! codesign --force --deep --sign - "$APP" >/dev/null 2>&1 \
  || ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
  echo "codesign failed or verification failed for $APP" >&2
  [ "$INSTALL" = 1 ] && exit 1
fi
echo "built $APP"
if [ "$INSTALL" = 1 ]; then
  "$APP/Contents/MacOS/walrus-mcp" --prepare-update /Applications/Walrus.app
  "$APP/Contents/MacOS/walrus-mcp" --replace-app "$APP" /Applications/Walrus.app
  echo "installed /Applications/Walrus.app"
  helper="/Applications/Walrus.app/Contents/MacOS/walrus-mcp"
  if [ "$EUID" -ne 0 ]; then
    "$helper" --sync-global-skill
  elif [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    sudo -H -u "$SUDO_USER" -- "$helper" --sync-global-skill
  else
    echo "Walrus will set up the subagent skill when a user opens the app."
  fi || echo "warning: Walrus will retry syncing the subagent skill on launch." >&2
fi
