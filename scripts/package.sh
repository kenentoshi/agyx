#!/usr/bin/env bash
# Builds release binaries and assembles dist/Agyx.app (menu bar app + agyx CLI +
# Sparkle.framework + icon + agy skill), signing everything with the given identity
# ("-" = ad-hoc).
#
#   scripts/package.sh [--identity "Developer ID Application: ..."] [--output dist] [--universal]
# Env: AGYX_SIGN_IDENTITY, SPARKLE_PUBLIC_KEY (default: assets/sparkle-public-key.txt),
#      AGYX_FEED_URL (default: the GitHub releases appcast).
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="${AGYX_SIGN_IDENTITY:--}"
OUT="dist"
FEED_URL="${AGYX_FEED_URL:-https://github.com/missuo/agyx/releases/latest/download/appcast.xml}"
UNIVERSAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --identity) IDENTITY="$2"; shift 2 ;;
    --output) OUT="$2"; shift 2 ;;
    --universal) UNIVERSAL=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
PUBKEY="${SPARKLE_PUBLIC_KEY:-$(cat assets/sparkle-public-key.txt 2>/dev/null || true)}"
VERSION=$(sed -n 's/.*static let string = "\(.*\)".*/\1/p' Sources/AgyxCore/Version.swift)
BUILD=$(sed -n 's/.*static let build = "\(.*\)".*/\1/p' Sources/AgyxCore/Version.swift)

echo "building release ($VERSION build $BUILD)…"
if [ "$UNIVERSAL" = 1 ]; then
  xcrun swift build -c release --arch arm64 --arch x86_64 2>&1 | tail -1
  PRODUCTS=$(xcrun swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
else
  xcrun swift build -c release --arch arm64 2>&1 | tail -1
  PRODUCTS=$(xcrun swift build -c release --arch arm64 --show-bin-path)
fi

APP="$OUT/Agyx.app"
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$PRODUCTS/AgyxApp" "$APP/Contents/MacOS/AgyxApp"
# The CLI lives next to the app so a Homebrew cask (or a symlink) can expose it.
cp "$PRODUCTS/agyx" "$APP/Contents/MacOS/agyx"
echo "architectures: $(lipo -archs "$APP/Contents/MacOS/AgyxApp")"
[ -f Resources/AppIcon.icns ] || xcrun swift scripts/make-icon.swift Resources/AppIcon.icns
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
mkdir -p "$APP/Contents/Resources/skills"
cp -R skills/agyx "$APP/Contents/Resources/skills/agyx"

SPARKLE_FW=$(find .build/artifacts -type d -name "Sparkle.framework" -path "*macos*" | head -1)
if [ -z "$SPARKLE_FW" ]; then echo "Sparkle.framework not found in .build/artifacts" >&2; exit 1; fi
cp -R "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>sb.moe.agyx</string>
  <key>CFBundleName</key><string>Agyx</string>
  <key>CFBundleDisplayName</key><string>Agyx</string>
  <key>CFBundleExecutable</key><string>AgyxApp</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MOE AI LLC</string>
  <key>SUFeedURL</key><string>$FEED_URL</string>
  <key>SUPublicEDKey</key><string>$PUBKEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
</dict></plist>
PLIST

# Code signing, inside-out as Sparkle documents for Developer ID distribution.
SIGN=(codesign --force --sign "$IDENTITY")
if [ "$IDENTITY" != "-" ]; then SIGN+=(--options runtime --timestamp); fi
FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for xpc in "$FW"/XPCServices/*.xpc; do "${SIGN[@]}" --preserve-metadata=entitlements "$xpc"; done
"${SIGN[@]}" "$FW/Autoupdate"
"${SIGN[@]}" "$FW/Updater.app"
"${SIGN[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
"${SIGN[@]}" --identifier sb.moe.agyx.cli "$APP/Contents/MacOS/agyx"
"${SIGN[@]}" --identifier sb.moe.agyx "$APP/Contents/MacOS/AgyxApp"
"${SIGN[@]}" --identifier sb.moe.agyx "$APP"
codesign --verify --deep --strict "$APP"
echo "packaged $APP (signed with: $IDENTITY)"
