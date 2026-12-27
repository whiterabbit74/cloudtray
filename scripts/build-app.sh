#!/usr/bin/env bash
# Builds Cloudtray.app (release, signed with an Apple Development certificate) into ./dist
# and installs it to /Applications.
#
#   scripts/build-app.sh                 # build dist/Cloudtray.app for this Mac's architecture
#   scripts/build-app.sh --universal     # Apple silicon + Intel
#   scripts/build-app.sh --open          # build, install and launch
#   scripts/build-app.sh --no-install    # leave /Applications alone (releases, CI)
#   CLOUDTRAY_VERSION=1.2.3 scripts/build-app.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Cloudtray"
BUNDLE_ID="com.rabbitmade.cloudtray"
VERSION="${CLOUDTRAY_VERSION:-1.5.0}"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
ICON="$ROOT/Resources/AppIcon.icns"
# A stable certificate, never ad-hoc: Keychain items trust the app by its signature, and an ad-hoc one
# changes with every build, so macOS would ask for the login keychain password again.
SIGN_IDENTITY="${CLOUDTRAY_SIGN_IDENTITY:-0FFA372448202DD74C68472287CA64547C632E24}"

ARCH_ARGS=()
OPEN_AFTER=false
INSTALL=true
for argument in "$@"; do
  case "$argument" in
    --universal) ARCH_ARGS=(--arch arm64 --arch x86_64) ;;
    --open) OPEN_AFTER=true ;;
    --no-install) INSTALL=false ;;
    *) echo "unknown option: $argument" >&2; exit 1 ;;
  esac
done

cd "$ROOT"
# Xcode's own compiler: another toolchain first in PATH (swiftly) may be older than the SDK and fail on Foundation.
swift() { xcrun swift "$@"; }
swift build -c release --product "$APP_NAME" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
BIN_DIR="$(swift build -c release --show-bin-path ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"})"

if [[ ! -f "$ICON" ]]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  swift "$ROOT/scripts/make-icon.swift" "$ICONSET"
  mkdir -p "$ROOT/Resources"
  iconutil -c icns "$ICONSET" -o "$ICON"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>UTExportedTypeDeclarations</key>
  <array><dict>
    <key>UTTypeIdentifier</key><string>com.rabbitmade.cloudtray.items</string>
    <key>UTTypeDescription</key><string>Cloudtray items</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  </dict></array>
  <key>NSHumanReadableCopyright</key><string>© 2026 rabbitmade. Based on CcinnBucket by whiteCcinn. MIT License.</string>
</dict>
</plist>
PLIST

# CLOUDTRAY_NOTARIZE: what Apple requires for notarization (hardened runtime and a trusted timestamp).
codesign --force ${CLOUDTRAY_NOTARIZE:+--options runtime --timestamp} --sign "$SIGN_IDENTITY" "$APP"
echo "Built $APP"

if [[ "$INSTALL" == true ]]; then
  INSTALLED="/Applications/$APP_NAME.app"
  # Never quit a running copy here: it may be transferring files.
  if pgrep -f "^$INSTALLED/Contents/MacOS/$APP_NAME" >/dev/null; then
    echo "error: $INSTALLED is running; quit it and build again" >&2
    exit 1
  fi
  # Copy first, then swap, so a failed copy leaves the old version in place.
  rm -rf "$INSTALLED.new"
  ditto "$APP" "$INSTALLED.new"
  rm -rf "$INSTALLED"
  mv "$INSTALLED.new" "$INSTALLED"
  APP="$INSTALLED"
  echo "Installed $APP"
fi

if [[ "$OPEN_AFTER" == true ]]; then
  open "$APP"
fi
