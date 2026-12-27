#!/usr/bin/env bash
# Builds a universal Cloudtray.app, signs it with a Developer ID, has Apple notarize it and packages it
# for a GitHub release.
#
#   scripts/package-release.sh 1.5.0
#
# Needs a "Developer ID Application" certificate and a notarytool profile in the Keychain
# (CLOUDTRAY_SIGN_IDENTITY and CLOUDTRAY_NOTARY_PROFILE name others than the maintainer's).
#
# Produces in ./dist:
#   Cloudtray-<version>.dmg            drag-to-Applications disk image
#   Cloudtray-<version>-macOS.zip      zipped app bundle
#   SHA256SUMS.txt                      checksums of the above (the app checks its updates with it)
set -euo pipefail

VERSION="${1:?usage: scripts/package-release.sh <version>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP_NAME="Cloudtray"
DMG="$APP_NAME-$VERSION.dmg"
ZIP="$APP_NAME-$VERSION-macOS.zip"
export CLOUDTRAY_SIGN_IDENTITY="${CLOUDTRAY_SIGN_IDENTITY:-9DF192A6AB2F32AAC40809FAFDA35C2ADFC19D2F}"
PROFILE="${CLOUDTRAY_NOTARY_PROFILE:-rabbitmade-notary}"

CLOUDTRAY_VERSION="$VERSION" CLOUDTRAY_NOTARIZE=1 "$ROOT/scripts/build-app.sh" --universal --no-install

cd "$DIST"
rm -f "$DMG" "$ZIP" SHA256SUMS.txt
codesign --verify --strict --deep "$APP_NAME.app"

STAGING="$(mktemp -d)/$APP_NAME"
mkdir -p "$STAGING"
ditto "$APP_NAME.app" "$STAGING/$APP_NAME.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$(dirname "$STAGING")"
codesign --force --timestamp --sign "$CLOUDTRAY_SIGN_IDENTITY" "$DMG"

# The ticket covers the disk image and the app in it, so the app for the zip can be stapled too.
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler staple "$APP_NAME.app"
ditto -c -k --sequesterRsrc --keepParent "$APP_NAME.app" "$ZIP"

shasum -a 256 "$DMG" "$ZIP" > SHA256SUMS.txt
echo "Release artifacts in $DIST:"
cat SHA256SUMS.txt
