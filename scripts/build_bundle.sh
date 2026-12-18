#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BUNDLE_ID="net.lesir.momus"
APP_NAME="Momus.app"
BUILD_DIR="${BUILD_DIR:-$REPO_ROOT/build}"
APP_BUNDLE="$BUILD_DIR/$APP_NAME"
ENTITLEMENTS_SRC="$REPO_ROOT/Resources/Momus.entitlements"
INFO_PLIST_SRC="$REPO_ROOT/Resources/Info.plist"
ICON_SRC="$REPO_ROOT/Resources/Momus.icon"
LAUNCH_AGENT_SRC="$REPO_ROOT/Resources/net.lesir.momus.plist"
WEB_SRC="$REPO_ROOT/Resources/web"
SKILL_SRC="$REPO_ROOT/SkillBundle/momus-review"

detect_identity() {
  local prefix="$1"
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  printf '%s\n' "$identities" | awk -v pat="\"$prefix" '
    index($0, pat) > 0 {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9A-Fa-f]{40}$/) {
          print $i
          exit
        }
      }
    }
  '
}

describe_identity() {
  local sha="$1"
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  printf '%s\n' "$identities" | awk -v h="$sha" '
    index($0, h) > 0 {
      sub(/^[[:space:]]*[0-9]+\)[[:space:]]+/, "")
      print
      exit
    }
  '
}

echo "==> Building release binaries via SwiftPM..."
cd "$REPO_ROOT"
swift build -c release --product MomusDaemon
swift build -c release --product MomusCapture
swift build -c release --product momus
BIN_DIR="$(swift build -c release --show-bin-path)"

DAEMON_BIN="$BIN_DIR/MomusDaemon"
CAPTURE_BIN="$BIN_DIR/MomusCapture"
CLI_BIN="$BIN_DIR/momus"

for bin_path in "$DAEMON_BIN" "$CAPTURE_BIN" "$CLI_BIN"; do
  if [[ ! -x "$bin_path" ]]; then
    echo "ERROR: Missing expected release binary at $bin_path" >&2
    exit 1
  fi
done

echo "==> Verifying MomusDaemon low-memory link hygiene..."
if otool -L "$DAEMON_BIN" | grep -Eq '(AppKit|SwiftUI|ScreenCaptureKit|CoreGraphics|ApplicationServices|WebKit)\.framework'; then
  echo "ERROR: MomusDaemon must NOT link heavy GUI/capture frameworks!" >&2
  otool -L "$DAEMON_BIN" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p \
  "$APP_BUNDLE/Contents/MacOS" \
  "$APP_BUNDLE/Contents/Resources/web" \
  "$APP_BUNDLE/Contents/Resources/SkillBundle/momus-review"

cp "$INFO_PLIST_SRC" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/MacOS/MomusDaemon"
cp "$CAPTURE_BIN" "$APP_BUNDLE/Contents/MacOS/MomusCapture"
cp "$CLI_BIN" "$APP_BUNDLE/Contents/MacOS/momus"
chmod 755 \
  "$APP_BUNDLE/Contents/MacOS/MomusDaemon" \
  "$APP_BUNDLE/Contents/MacOS/MomusCapture" \
  "$APP_BUNDLE/Contents/MacOS/momus"

if [[ -d "$WEB_SRC" ]]; then
  cp -R "$WEB_SRC/." "$APP_BUNDLE/Contents/Resources/web/"
else
  echo "WARNING: Web UI directory not found at $WEB_SRC; Contents/Resources/web will be empty." >&2
fi

cp "$SKILL_SRC/SKILL.md" "$APP_BUNDLE/Contents/Resources/SkillBundle/momus-review/SKILL.md"
cp "$LAUNCH_AGENT_SRC" "$APP_BUNDLE/Contents/Resources/net.lesir.momus.plist"
cp "$REPO_ROOT/scripts/install_local.sh" "$APP_BUNDLE/Contents/Resources/install_local.sh"
chmod 755 "$APP_BUNDLE/Contents/Resources/install_local.sh"

if [[ -d "$ICON_SRC" ]]; then
  if xcrun --find actool >/dev/null 2>&1; then
    echo "==> Compiling Apple Icon Composer bundle ($ICON_SRC)..."
    ICON_PLIST_TMP="$BUILD_DIR/.icon-partial-info.plist"
    xcrun actool "$ICON_SRC" \
      --compile "$APP_BUNDLE/Contents/Resources" \
      --output-format human-readable-text \
      --notices --warnings --errors \
      --output-partial-info-plist "$ICON_PLIST_TMP" \
      --app-icon Momus \
      --include-all-app-icons \
      --enable-on-demand-resources NO \
      --development-region zh_CN \
      --target-device mac \
      --minimum-deployment-target 14.0 \
      --platform macosx
    rm -f "$ICON_PLIST_TMP"
    if [[ ! -f "$APP_BUNDLE/Contents/Resources/Assets.car" || ! -f "$APP_BUNDLE/Contents/Resources/Momus.icns" ]]; then
      echo "ERROR: actool did not emit expected Assets.car and Momus.icns" >&2
      exit 1
    fi
  else
    echo "WARNING: xcrun actool not available; Momus.app icon catalog will be skipped." >&2
  fi
fi

if [[ -n "${PROVISIONING_PROFILE:-}" ]]; then
  if [[ ! -f "$PROVISIONING_PROFILE" ]]; then
    echo "ERROR: PROVISIONING_PROFILE not found: $PROVISIONING_PROFILE" >&2
    exit 1
  fi
  cp "$PROVISIONING_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
  echo "==> Embedded provisioning profile: $PROVISIONING_PROFILE"
fi

SIGN_ID="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(detect_identity "Developer ID Application:")"
  if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="$(detect_identity "Apple Development:")"
  fi
fi

if [[ -z "$SIGN_ID" || "$SIGN_ID" == "-" ]]; then
  SIGN_ID="-"
  echo "WARNING: No Developer ID Application or Apple Development signing identity found." >&2
  echo "WARNING: Falling back to ad-hoc code signing (--identifier $BUNDLE_ID)." >&2
  echo "WARNING: After rebuilding, macOS TCC permissions (Screen Recording & Accessibility) may need to be re-granted." >&2
else
  DESC="$(describe_identity "$SIGN_ID")"
  echo "==> Signing with identity: ${DESC:-$SIGN_ID}"
fi

echo "==> Signing embedded binaries (MomusCapture, momus)..."
if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - --identifier "${BUNDLE_ID}.capture" --entitlements "$ENTITLEMENTS_SRC" "$APP_BUNDLE/Contents/MacOS/MomusCapture"
  codesign --force --sign - --identifier "${BUNDLE_ID}.cli" "$APP_BUNDLE/Contents/MacOS/momus"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" --identifier "${BUNDLE_ID}.capture" --entitlements "$ENTITLEMENTS_SRC" "$APP_BUNDLE/Contents/MacOS/MomusCapture"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" --identifier "${BUNDLE_ID}.cli" "$APP_BUNDLE/Contents/MacOS/momus"
fi

echo "==> Signing app bundle ($APP_NAME)..."
if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS_SRC" "$APP_BUNDLE"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS_SRC" "$APP_BUNDLE"
fi

echo "==> Verifying bundle signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "==> Built and verified: $APP_BUNDLE"
