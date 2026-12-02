#!/bin/bash
# Builds Studio.app into ./build. Usage: ./build-app.sh [--open]
#   APP=path/Studio.app      where to build the bundle (default build/Studio.app)
#   VERSION=1.2.3            CFBundleShortVersionString (default 0.1); BUILD_NUMBER sets CFBundleVersion
#   SPARKLE_PUBLIC_KEY=…     turn on in-app updates: writes the update feed (SPARKLE_FEED_URL, default the
#                            appcast on the latest GitHub release) and this EdDSA public key into Info.plist
#   SIGN_IDENTITY="Developer ID Application: …"   sign for distribution (hardened runtime + timestamp),
#                            ready for scripts/notarize.sh; without it the app is signed ad hoc for local use.
set -euo pipefail
cd "$(dirname "$0")"
#   ARCH=arm64|x86_64        build for one architecture only, Sparkle thinned to match (release builds: one
#                            download per Mac type, about half the size of a universal app)
#   UNIVERSAL=1              build for Apple silicon and Intel in one app
if [[ -n "${ARCH:-}" ]]; then
  swift build -c release --arch "$ARCH"
  BIN=.build/$ARCH-apple-macosx/release
elif [[ -n "${UNIVERSAL:-}" ]]; then
  # One arch at a time (a combined multi-arch build trips over SwiftTerm's build plugin), then lipo.
  swift build -c release --arch arm64
  swift build -c release --arch x86_64
  BIN=.build/universal; mkdir -p "$BIN"
  for b in Studio studio-mcp studio-attach; do
    lipo -create .build/arm64-apple-macosx/release/$b .build/x86_64-apple-macosx/release/$b -output "$BIN/$b"
  done
else
  swift build -c release
  BIN=.build/release
fi
# studio-cloud (cloud/, Go): the working half of Studio Cloud (⌘I), bundled next to Studio's own binaries.
# Without Go the app still builds; ⌘I then says the client is missing.
if command -v go >/dev/null 2>&1; then
  cloud() { (cd cloud && CGO_ENABLED=0 GOOS=darwin GOARCH="$1" go build -trimpath -ldflags "-s -w" -o "../$2" .); }
  if [[ -n "${ARCH:-}" ]]; then
    cloud "$([[ "$ARCH" == x86_64 ]] && echo amd64 || echo arm64)" "$BIN/studio-cloud"
  elif [[ -n "${UNIVERSAL:-}" ]]; then
    cloud arm64 "$BIN/studio-cloud-arm64" && cloud amd64 "$BIN/studio-cloud-amd64"
    lipo -create "$BIN/studio-cloud-arm64" "$BIN/studio-cloud-amd64" -output "$BIN/studio-cloud"
  else
    cloud "$([[ "$(uname -m)" == x86_64 ]] && echo amd64 || echo arm64)" "$BIN/studio-cloud"
  fi
else
  echo "build-app.sh: go not found, building without studio-cloud (Studio Cloud's ⌘I won't work in this build)" >&2
  rm -f "$BIN/studio-cloud"
fi
APP="${APP:-build/Studio.app}"
VERSION="${VERSION:-0.1}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
# Update the bundle in place (never delete it): deleting a running app's bundle makes the Dock lose its tile.
# New files are written next to the old ones and renamed over them, so a running copy keeps its old binary.
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Studio" "$APP/Contents/MacOS/.Studio.new" && mv -f "$APP/Contents/MacOS/.Studio.new" "$APP/Contents/MacOS/Studio"
cp "$BIN/studio-mcp" "$APP/Contents/MacOS/.studio-mcp.new" && mv -f "$APP/Contents/MacOS/.studio-mcp.new" "$APP/Contents/MacOS/studio-mcp"
cp "$BIN/studio-attach" "$APP/Contents/MacOS/.studio-attach.new" && mv -f "$APP/Contents/MacOS/.studio-attach.new" "$APP/Contents/MacOS/studio-attach"
if [[ -f "$BIN/studio-cloud" ]]; then
  cp "$BIN/studio-cloud" "$APP/Contents/MacOS/.studio-cloud.new" && mv -f "$APP/Contents/MacOS/.studio-cloud.new" "$APP/Contents/MacOS/studio-cloud"
else
  rm -f "$APP/Contents/MacOS/studio-cloud"
fi
# Strip the symbol tables (half of Studio's binary). The debug info goes to Studio.dSYM next to the app first,
# so crash reports can still be symbolicated (atos -o Studio.dSYM/Contents/Resources/DWARF/Studio …).
DSYM="${APP%.app}.dSYM"
rm -rf "$DSYM" && dsymutil "$BIN/Studio" -o "$DSYM"
for b in Studio studio-mcp studio-attach; do strip -x "$APP/Contents/MacOS/$b" 2>/dev/null; done
# Studio's Claude plugin (skills), loaded into every session it starts with --plugin-dir
rm -rf "$APP/Contents/Resources/.StudioPlugin.new" && cp -R Resources/StudioPlugin "$APP/Contents/Resources/.StudioPlugin.new" \
  && rm -rf "$APP/Contents/Resources/StudioPlugin" && mv "$APP/Contents/Resources/.StudioPlugin.new" "$APP/Contents/Resources/StudioPlugin"
# Sparkle (in-app updates): the universal framework from the package's binary artifact, symlinks intact
SPARKLE=.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework
[[ -d "$SPARKLE" ]] || { echo "build-app.sh: no Sparkle.framework at $SPARKLE (swift package resolve)" >&2; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
# (a one-architecture build keeps only that architecture's slice: ditto --arch thins every binary it copies)
rm -rf "$APP/Contents/Frameworks/.Sparkle.new" && ditto ${ARCH:+--arch "$ARCH"} "$SPARKLE" "$APP/Contents/Frameworks/.Sparkle.new" \
  && rm -rf "$APP/Contents/Frameworks/Sparkle.framework" && mv "$APP/Contents/Frameworks/.Sparkle.new" "$APP/Contents/Frameworks/Sparkle.framework"
# Only builds given the update feed's public key update themselves (the release workflow sets it);
# a local build has no feed, so it is never replaced by a release.
UPDATE_KEYS=""
if [[ -n "${SPARKLE_PUBLIC_KEY:-}" ]]; then
  UPDATE_KEYS="
  <key>SUFeedURL</key><string>${SPARKLE_FEED_URL:-https://github.com/fiberevm/studio/releases/latest/download/appcast.xml}</string>
  <key>SUPublicEDKey</key><string>$SPARKLE_PUBLIC_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>"
fi
# The Markdown preview's renderer (marked, MIT)
rm -rf "$APP/Contents/Resources/.Preview.new" && cp -R Resources/Preview "$APP/Contents/Resources/.Preview.new" \
  && rm -rf "$APP/Contents/Resources/Preview" && mv "$APP/Contents/Resources/.Preview.new" "$APP/Contents/Resources/Preview"
cp Resources/AppIcon.icns "$APP/Contents/Resources/.AppIcon.new" && mv -f "$APP/Contents/Resources/.AppIcon.new" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/.Info.plist.new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Studio</string>
  <key>CFBundleDisplayName</key><string>Studio</string>
  <key>CFBundleIdentifier</key><string>dev.local.studio</string>
  <key>CFBundleExecutable</key><string>Studio</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>$UPDATE_KEYS
</dict></plist>
PLIST
mv -f "$APP/Contents/.Info.plist.new" "$APP/Contents/Info.plist"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  # Inside out: Sparkle's helpers and framework, the bundled MCP server, then the app. Hardened runtime and a
  # secure timestamp are what notarization requires.
  SP="$APP/Contents/Frameworks/Sparkle.framework"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$SP/Versions/B/XPCServices/Installer.xpc"
  codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$SP/Versions/B/XPCServices/Downloader.xpc"
  for bin in "$SP/Versions/B/Autoupdate" "$SP/Versions/B/Updater.app" "$SP" \
             "$APP/Contents/MacOS/studio-mcp" "$APP/Contents/MacOS/studio-attach" "$APP/Contents/MacOS/studio-cloud" "$APP"; do
    [[ -e "$bin" ]] || continue   # studio-cloud is absent from a build made without Go
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$bin"
  done
  codesign --verify --strict --deep "$APP"
else
  # --deep: a thinned Sparkle.framework lost its own signature
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "Built $APP"
[[ "${1:-}" == "--open" ]] && open "$APP"
exit 0
