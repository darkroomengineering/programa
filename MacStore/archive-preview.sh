#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
version=${SHIP_VERSION:?Shipit must supply SHIP_VERSION}
build=${SHIP_BUILD_NUMBER:?Shipit must supply SHIP_BUILD_NUMBER}
output="$PWD/build/mac-store-preview"
archive="$output/ProgramaStorePreview.xcarchive"
app="$archive/Products/Applications/Programa Remote Preview.app"
entitlements=MacStore/ProgramaStorePreview.entitlements

[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ && "$build" =~ ^[0-9]+$ ]] || {
    echo "Expected a numeric Store version and build number." >&2
    exit 1
}

/usr/bin/python3 - "$entitlements" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as source:
    entitlements = plistlib.load(source)
required = {"com.apple.security.app-sandbox", "com.apple.security.network.client"}
allowed = required | {"com.apple.security.files.user-selected.read-only"}
if not required <= entitlements.keys() <= allowed or any(value is not True for value in entitlements.values()):
    raise SystemExit("The remote Store target has unexpected entitlements.")
PY

packages=${PROGRAMA_STORE_PREVIEW_SOURCE_PACKAGES:-"$output/SourcePackages"}
xcodebuild -project MacStore/ProgramaStorePreview.xcodeproj -scheme ProgramaStorePreview \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$output/DerivedData" -archivePath "$archive" \
    -clonedSourcePackagesDirPath "$packages" -scmProvider system -onlyUsePackageVersionsFromResolvedFile \
    COMPILER_INDEX_STORE_ENABLE=NO MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO archive

plist="$app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" == com.darkroom.programa.remote-store-preview ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" == "$version" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" == "$build" ]]
binary="$app/Contents/MacOS/Programa Remote Preview"
[[ -x "$binary" && "$(lipo -archs "$binary")" == arm64 ]]

linked="$(otool -L "$binary")"
swift_compatibility="$app/Contents/Frameworks/libswiftCompatibilitySpan.dylib"
frameworks=("$app"/Contents/Frameworks/*)
if [[ ${#frameworks[@]} != 1 || "${frameworks[0]}" != "$swift_compatibility" ||
      ! -f "$swift_compatibility" || -L "$swift_compatibility" ]]; then
    echo "The remote Store bundle must contain only the pinned Xcode Swift compatibility library." >&2
    exit 1
fi
if grep -E 'Sparkle\.framework|Iroh\.framework' <<<"$linked" ||
    [[ -e "$app/Contents/XPCServices" ||
       -e "$app/Contents/Library" || -e "$app/Contents/Helpers" || -e "$app/Contents/PlugIns" ||
       -e "$app/Contents/Resources/bin" ]]; then
    echo "The remote Store bundle contains a desktop framework, helper or updater." >&2
    exit 1
fi
printf 'Verified unsigned remote Store archive: %s\n' "$archive"
