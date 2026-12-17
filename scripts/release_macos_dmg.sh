#!/usr/bin/env bash
set -euo pipefail

# Build, Developer ID sign (local cert OR Xcode cloud-managed Developer ID),
# Apple-notarize, staple, verify Gatekeeper, package (.dmg + .zip),
# upload to GitHub Release, and publish/update Homebrew Cask (anusheel/homebrew-tap).
#
# Required:
#   1. Either a local "Developer ID Application" cert in Keychain OR an Xcode-signed-in
#      Account Holder session for team FV9PP8TR48 (cloud-managed Developer ID signing).
#   2. App Store Connect API key env file at ~/.config/record/asc.env
#      defining ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH.
#   3. Authenticated `gh` CLI with repo scope (unless SKIP_PUBLISH=1).

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")}"
RELEASE_TAG="${RELEASE_TAG:-v${VERSION}}"
GITHUB_REPO="${GITHUB_REPO:-anusheel/record}"
TAP_REPO="${TAP_REPO:-anusheel/homebrew-tap}"
TEAM_ID="${TEAM_ID:-FV9PP8TR48}"
ASC_ENV="${ASC_ENV:-$HOME/.config/record/asc.env}"
OUT_DIR="${OUT_DIR:-$ROOT/dist}"
SKIP_PUBLISH="${SKIP_PUBLISH:-0}"

if [ ! -f "$ASC_ENV" ]; then
    echo "error: missing ASC credentials file at $ASC_ENV" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$ASC_ENV"
: "${ASC_KEY_ID:?missing ASC_KEY_ID}"
: "${ASC_ISSUER_ID:?missing ASC_ISSUER_ID}"
: "${ASC_KEY_PATH:?missing ASC_KEY_PATH}"

if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' "/Developer ID Application:.*${TEAM_ID}/{print \$2; exit}" || true)"
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:/{print $2; exit}' || true)"
fi

WORK_DIR="$(mktemp -d)"
MOUNT_DIR=""
cleanup() {
    if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

APP_PATH="$WORK_DIR/Imagine Recall.app"
DMG_STAGE="$WORK_DIR/dmg-stage"
DMG_PATH="$OUT_DIR/Imagine-Recall-macOS.dmg"
ZIP_PATH="$OUT_DIR/Imagine-Recall-macOS.zip"

mkdir -p "$OUT_DIR" "$DMG_STAGE"

if [ -n "$CODESIGN_IDENTITY" ]; then
    echo "==> 1/7 Building and signing Imagine Recall.app locally ($CODESIGN_IDENTITY)"
    CODESIGN_IDENTITY="$CODESIGN_IDENTITY" APP_DEST="$APP_PATH" "$ROOT/scripts/bundle.sh"
else
    echo "==> 1/7 Archiving and signing unsandboxed Direct Imagine Recall.app via Xcode Cloud-Managed Developer ID ($TEAM_ID)"
    cat > "$WORK_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>destination</key>
    <string>export</string>
</dict>
</plist>
PLIST
    xcodebuild -project "$ROOT/Record.xcodeproj" -scheme Record -destination 'generic/platform=macOS' \
        -configuration Release ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
        DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic \
        CODE_SIGN_ENTITLEMENTS=Resources/RecordDirect.entitlements \
        SWIFT_ACTIVE_COMPILATION_CONDITIONS="" \
        -archivePath "$WORK_DIR/RecordDirect.xcarchive" \
        -allowProvisioningUpdates archive | tail -n 10
    xcodebuild -exportArchive \
        -archivePath "$WORK_DIR/RecordDirect.xcarchive" \
        -exportOptionsPlist "$WORK_DIR/ExportOptions.plist" \
        -exportPath "$WORK_DIR/export" \
        -allowProvisioningUpdates | tail -n 10
    ditto "$WORK_DIR/export/Imagine Recall.app" "$APP_PATH"
fi

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
if ! codesign -dv "$APP_PATH" 2>&1 | grep -q "Authority=Developer ID Application:"; then
    echo "error: expected Developer ID Application signature on $APP_PATH" >&2
    exit 1
fi
if codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
    echo "error: Direct build must NOT have com.apple.security.app-sandbox entitlement" >&2
    exit 1
fi

echo "==> 2/7 Creating ZIP and notarizing/stapling Imagine Recall.app"
rm -f "$DMG_PATH" "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
xcrun notarytool submit "$ZIP_PATH" \
    --key "$ASC_KEY_PATH" \
    --key-id "$ASC_KEY_ID" \
    --issuer "$ASC_ISSUER_ID" \
    --wait
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> 3/7 Packaging styled drag-to-Applications DMG from stapled app ($DMG_PATH)"
hdiutil detach "/Volumes/Imagine Recall" -quiet 2>/dev/null || true
mkdir -p "$DMG_STAGE/.background"
ditto "$APP_PATH" "$DMG_STAGE/Imagine Recall.app"
ln -s /Applications "$DMG_STAGE/Applications"
swift "$ROOT/scripts/render_dmg_background.swift" "$WORK_DIR"
tiffutil -cathidpicheck "$WORK_DIR/bg@1x.png" "$WORK_DIR/bg@2x.png" -out "$DMG_STAGE/.background/background.tiff"
cp "$ROOT/Resources/AppIcon.icns" "$DMG_STAGE/.VolumeIcon.icns"

RW_DMG="$WORK_DIR/Imagine-Recall-rw.dmg"
hdiutil create \
    -volname "Imagine Recall" \
    -srcfolder "$DMG_STAGE" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size 40m \
    "$RW_DMG"
MOUNT_DIR="/Volumes/Imagine Recall"
hdiutil attach "$RW_DMG" -mountpoint "$MOUNT_DIR" -readwrite -noverify -noautoopen -quiet
SetFile -a C "$MOUNT_DIR"
SetFile -a V "$MOUNT_DIR/.background"
SetFile -a V "$MOUNT_DIR/.VolumeIcon.icns"
osascript <<'APPLESCRIPT'
tell application "Finder"
    tell disk "Imagine Recall"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {220, 140, 860, 608}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 104
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.tiff"
        set position of item "Imagine Recall.app" of container window to {180, 196}
        set position of item "Applications" of container window to {460, 196}
        update without registering applications
        delay 2
        close
        open
        delay 1
        close
    end tell
end tell
APPLESCRIPT
sync
chmod -Rf go-w "$MOUNT_DIR" 2>/dev/null || true
hdiutil detach "$MOUNT_DIR" -quiet
MOUNT_DIR=""
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH"
if [ -n "$CODESIGN_IDENTITY" ]; then
    codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$DMG_PATH"
fi

echo "==> 4/7 Submitting DMG to Apple Notary Service and stapling"
xcrun notarytool submit "$DMG_PATH" \
    --key "$ASC_KEY_PATH" \
    --key-id "$ASC_KEY_ID" \
    --issuer "$ASC_ISSUER_ID" \
    --wait
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "==> 5/7 Verifying Gatekeeper (spctl) and offline stapler ticket on mounted DMG"
MOUNT_DIR="$WORK_DIR/mount"
mkdir -p "$MOUNT_DIR"
hdiutil attach "$DMG_PATH" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -quiet
xcrun stapler validate "$MOUNT_DIR/Imagine Recall.app"
spctl --assess --type execute -vv "$MOUNT_DIR/Imagine Recall.app"
hdiutil detach "$MOUNT_DIR" -quiet
MOUNT_DIR=""

echo "==> 6/7 Computing checksums"

DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
ZIP_SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
echo "DMG SHA-256: $DMG_SHA256"
echo "ZIP SHA-256: $ZIP_SHA256"

if [ "$SKIP_PUBLISH" = "1" ]; then
    echo "SKIP_PUBLISH=1 set; artifacts ready in $OUT_DIR"
    exit 0
fi

echo "==> 7/7 Uploading assets to GitHub Release $RELEASE_TAG and updating Homebrew Cask ($TAP_REPO)"
if ! gh release view "$RELEASE_TAG" --repo "$GITHUB_REPO" >/dev/null 2>&1; then
    gh release create "$RELEASE_TAG" \
        --repo "$GITHUB_REPO" \
        --title "Imagine Recall ${RELEASE_TAG} (macOS Notarized)" \
        --notes "Notarized macOS Apple Silicon release (Developer ID signed, Hardened Runtime)."
fi
gh release upload "$RELEASE_TAG" "$DMG_PATH" "$ZIP_PATH" --repo "$GITHUB_REPO" --clobber

TAP_DIR="$WORK_DIR/homebrew-tap"
if ! gh repo view "$TAP_REPO" >/dev/null 2>&1; then
    gh repo create "$TAP_REPO" --public --description "Homebrew Cask tap for Imagine Recall"
fi
git clone "git@github.com:${TAP_REPO}.git" "$TAP_DIR" 2>/dev/null || {
    mkdir -p "$TAP_DIR"
    git -C "$TAP_DIR" init -b main
    git -C "$TAP_DIR" remote add origin "git@github.com:${TAP_REPO}.git"
}
mkdir -p "$TAP_DIR/Casks"
cat > "$TAP_DIR/Casks/imagine-recall.rb" <<RUBY
cask "imagine-recall" do
  version "${VERSION}"
  sha256 "${DMG_SHA256}"

  url "https://github.com/${GITHUB_REPO}/releases/download/v#{version}/Imagine-Recall-macOS.dmg"
  name "Imagine Recall"
  desc "100% on-device voice and screen recorder with live transcription and local AI"
  homepage "https://github.com/${GITHUB_REPO}"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Imagine Recall.app"

  zap trash: [
    "~/Library/Application Support/Imagine Recall",
    "~/Library/Caches/ai.imagine.record",
    "~/Library/Preferences/ai.imagine.record.plist",
  ]
end
RUBY

git -C "$TAP_DIR" add Casks/imagine-recall.rb
if ! git -C "$TAP_DIR" diff --cached --quiet; then
    git -C "$TAP_DIR" commit -m "imagine-recall ${VERSION} (notarized)"
    git -C "$TAP_DIR" push -u origin HEAD:main
fi

echo "DONE:"
echo "  Notarized DMG: https://github.com/${GITHUB_REPO}/releases/download/${RELEASE_TAG}/Imagine-Recall-macOS.dmg"
echo "  Homebrew Cask: brew install --cask anusheel/tap/imagine-recall"
