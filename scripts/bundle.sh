#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${APP_DEST:-/Applications/Imagine Recall.app}"

cd "$ROOT"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
SHADER_BUNDLE="$BIN_DIR/cohere-metal_CohereMetal.bundle"

if [ ! -d "$SHADER_BUNDLE" ]; then
    echo "error: missing required Metal shader bundle at $SHADER_BUNDLE" >&2
    exit 1
fi

# Auto-select Developer ID Application (for Gatekeeper/Notarization), then Apple Development (persistent TCC), else ad-hoc.
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:.*FV9PP8TR48/{print $2; exit}' || true)"
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:/{print $2; exit}' || true)"
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development:/{print $2; exit}' || true)"
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Imagine Recall Local Dev/{print $2; exit}' || true)"
fi
SIGN_ID="${CODESIGN_IDENTITY:--}"

case "$APP" in
    *.app) ;;
    *) echo "error: APP_DEST must end in .app (got: $APP)" >&2; exit 1 ;;
esac

if [ -d "$APP" ]; then
    EXISTING_BID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$EXISTING_BID" != "ai.imagine.record" ]; then
        echo "error: refusing to overwrite unrelated app at $APP (CFBundleIdentifier='$EXISTING_BID')" >&2
        exit 1
    fi
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/$(basename "$APP")"

mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$BIN_DIR/Record" "$STAGE_APP/Contents/MacOS/Record"
sed -e 's/\$(PRODUCT_BUNDLE_IDENTIFIER)/ai.imagine.record/g' -e 's/\$(EXECUTABLE_NAME)/Record/g' "$ROOT/Resources/Info.plist" > "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/CatMark.png" "$STAGE_APP/Contents/Resources/CatMark.png"
[ -f "$ROOT/Resources/PrivacyInfo.xcprivacy" ] && cp "$ROOT/Resources/PrivacyInfo.xcprivacy" "$STAGE_APP/Contents/Resources/PrivacyInfo.xcprivacy"
[ -f "$ROOT/LICENSE" ] && cp "$ROOT/LICENSE" "$STAGE_APP/Contents/Resources/LICENSE"
cp -R "$SHADER_BUNDLE" "$STAGE_APP/Contents/Resources/"

if [ "$SIGN_ID" = "-" ]; then
    codesign --force --deep --sign - --identifier ai.imagine.record "$STAGE_APP"
else
    codesign --force --deep --options runtime --timestamp --entitlements "$ROOT/Resources/RecordDirect.entitlements" --sign "$SIGN_ID" --identifier ai.imagine.record "$STAGE_APP"
fi

mkdir -p "$(dirname "$APP")"
rm -rf "$APP" "$ROOT/dist/Record.app"
mv "$STAGE_APP" "$APP"
echo "Built: $APP (signed with: $SIGN_ID)"
