#!/usr/bin/env bash
set -euo pipefail

# Archives the iPhone app and uploads it to TestFlight for internal testers.
#
# Signing is automatic through the App Store Connect API key, the same way
# shipit's xcodegen lane signs: xcodebuild fetches or creates the distribution
# certificate and profile itself, so no .p12 or .mobileprovision secrets exist.
#
# Required environment:
#   ASC_KEY_ID, ASC_ISSUER_ID  App Store Connect API key id and issuer id
#   ASC_KEY_PATH               path to the key's .p8 file
#   IOS_BUILD_NUMBER           CFBundleVersion; must increase on every upload
# Optional:
#   IOS_UPLOAD=1               upload to TestFlight; anything else only exports
#   IOS_TEAM_ID                defaults to ZNHHMX2RP6
#   IOS_WORK_DIR               defaults to <repo>/.ios-build

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"
WORK_DIR="${IOS_WORK_DIR:-$ROOT_DIR/.ios-build}"
TEAM_ID="${IOS_TEAM_ID:-ZNHHMX2RP6}"
SCHEME="Programa"

for name in ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH IOS_BUILD_NUMBER; do
  [[ -n "${!name:-}" ]] || { echo "::error::missing $name" >&2; exit 1; }
done
[[ -f "$ASC_KEY_PATH" ]] || { echo "::error::ASC_KEY_PATH does not point at a file" >&2; exit 1; }
[[ "$IOS_BUILD_NUMBER" =~ ^[0-9]+$ ]] || { echo "::error::IOS_BUILD_NUMBER must be digits" >&2; exit 1; }

DESTINATION="export"
[[ "${IOS_UPLOAD:-0}" == "1" ]] && DESTINATION="upload"

case "$(cd "$(dirname "$WORK_DIR")" 2>/dev/null && pwd)/$(basename "$WORK_DIR")" in
  "$ROOT_DIR"|"$HOME"|/|//) echo "::error::IOS_WORK_DIR must be a dedicated build directory" >&2; exit 1 ;;
esac
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
ARCHIVE="$WORK_DIR/$SCHEME.xcarchive"
OPTIONS="$WORK_DIR/export-options.plist"
AUTH=(
  -authenticationKeyPath "$ASC_KEY_PATH"
  -authenticationKeyID "$ASC_KEY_ID"
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"
)

echo "== xcodegen generate"
(cd "$IOS_DIR" && xcodegen generate)

echo "== archive build $IOS_BUILD_NUMBER"
# SwiftTerm runs a build plugin, and nobody is here to approve it. Its package is pinned by revision, so
# -skipPackagePluginValidation lets through the plugin that was read.
xcodebuild \
  -project "$IOS_DIR/Programa.xcodeproj" \
  -scheme "$SCHEME" \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE" \
  -skipPackagePluginValidation \
  -onlyUsePackageVersionsFromResolvedFile \
  CURRENT_PROJECT_VERSION="$IOS_BUILD_NUMBER" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  -allowProvisioningUpdates "${AUTH[@]}" \
  archive

# testFlightInternalTestingOnly is off so a build can go to the external group behind
# the public TestFlight link once Beta App Review approves it. Internal testers still
# get each build without review.
cat > "$OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>testFlightInternalTestingOnly</key><false/>
</dict></plist>
EOF

echo "== $DESTINATION"
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$OPTIONS" \
  -exportPath "$WORK_DIR/export" \
  -allowProvisioningUpdates "${AUTH[@]}"

echo "SwiftTerm's build plugin wrote:"
find "$HOME/Library/Developer/Xcode/DerivedData" -name SwiftTermBuildInfo.swift -print0 | xargs -0 cat | grep "static let" || true
echo "App: $(du -sk "$ARCHIVE/Products/Applications/Programa.app" | cut -f1) KB unpacked."
echo "Build $IOS_BUILD_NUMBER: $DESTINATION finished."
