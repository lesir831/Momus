#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$REPO_ROOT/build}"
APP_BUNDLE="$BUILD_DIR/Momus.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-Appchivist-notary}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$REPO_ROOT/Resources/Info.plist")"
ARCH="$(uname -m)"
DMG_NAME="${DMG_NAME:-Momus-${VERSION}-${ARCH}.dmg}"
DMG_PATH="$BUILD_DIR/$DMG_NAME"
APP_ZIP="$BUILD_DIR/Momus-${VERSION}-app.zip"
STAGING_DIR=""

cleanup() {
  if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
    rm -rf "$STAGING_DIR"
  fi
  rm -f "$APP_ZIP"
}
trap cleanup EXIT

detect_developer_id() {
  security find-identity -v -p codesigning 2>/dev/null | awk '
    index($0, "\"Developer ID Application:") > 0 {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9A-Fa-f]{40}$/) {
          print $i
          exit
        }
      }
    }
  '
}

SIGN_ID="${SIGN_IDENTITY:-$(detect_developer_id)}"
if [[ -z "$SIGN_ID" ]]; then
  echo "ERROR: No 'Developer ID Application' certificate found for notarized release build." >&2
  exit 1
fi

echo "==> Building & Developer ID signing Momus.app v${VERSION}..."
SIGN_IDENTITY="$SIGN_ID" BUILD_DIR="$BUILD_DIR" "$SCRIPT_DIR/build_bundle.sh"

echo "==> Packaging Momus.app for Apple notarization..."
rm -f "$APP_ZIP"
ditto -c -k --keepParent "$APP_BUNDLE" "$APP_ZIP"

echo "==> Submitting Momus.app to Apple Notary Service (profile: $NOTARY_PROFILE)..."
xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Stapling & validating notarization ticket on Momus.app..."
xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"
spctl -a -t exec -vvv "$APP_BUNDLE"

echo "==> Creating DMG: $DMG_PATH..."
STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/momus-dmg-stage.XXXXXX")"
ditto "$APP_BUNDLE" "$STAGING_DIR/Momus.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$DMG_PATH"
hdiutil create \
  -volname "Momus ${VERSION}" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

echo "==> Signing DMG with Developer ID..."
codesign --force --timestamp --sign "$SIGN_ID" "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH"

echo "==> Submitting DMG to Apple Notary Service..."
xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Stapling & validating notarization ticket on DMG..."
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"
spctl -a -t open --context context:primary-signature -vvv "$DMG_PATH"

echo "==> SHA-256:"
shasum -a 256 "$DMG_PATH"
echo "==> Notarized release DMG ready: $DMG_PATH"
