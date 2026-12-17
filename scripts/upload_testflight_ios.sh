#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
set -a
source "$HOME/.config/record/asc.env"
set +a

cd "$ROOT"
xcodegen generate

ARCHIVE_PATH="/tmp/ImagineRecordiOS.xcarchive"
EXPORT_PATH="/tmp/ImagineRecordiOSExport"
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

TEAM_ID="${TEAM_ID:-FV9PP8TR48}"

xcodebuild \
  -project Record.xcodeproj \
  -scheme RecordiOS \
  -configuration Release \
  -destination "generic/platform=iOS" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$ASC_KEY_PATH" \
  -authenticationKeyID "$ASC_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
  -archivePath "$ARCHIVE_PATH" \
  archive

xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$ROOT/Resources/ExportOptions.plist" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$ASC_KEY_PATH" \
  -authenticationKeyID "$ASC_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"
