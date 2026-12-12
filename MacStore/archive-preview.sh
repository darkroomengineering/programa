#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
version=${SHIP_VERSION:?Shipit must supply SHIP_VERSION}
build=${SHIP_BUILD_NUMBER:?Shipit must supply SHIP_BUILD_NUMBER}
output="$PWD/build/mac-store-preview"
archive="$output/ProgramaStorePreview.xcarchive"
app="$archive/Products/Applications/Programa Remote.app"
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
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" == com.darkroom.programa.store ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" == "$version" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" == "$build" ]]
binary="$app/Contents/MacOS/Programa Remote"
[[ -x "$binary" && "$(lipo -archs "$binary")" == arm64 ]]

# GhosttyKit includes an unused window blur helper that calls private CoreGraphics APIs.
imports="$(nm -u "$binary")"
if grep -Eq '(^|[[:space:]])_CGS(DefaultConnectionForThread|SetWindowBackgroundBlurRadius)([[:space:]]|$)' <<<"$imports"; then
    echo "The remote Store executable links private window blur APIs." >&2
    exit 1
fi

resources="$app/Contents/Resources"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconName' "$plist")" == AppIcon ]]
[[ -s "$resources/AppIcon.icns" && -s "$resources/Assets.car" ]]
plutil -lint "$resources/PrivacyInfo.xcprivacy" "$resources/en.lproj/Localizable.strings" "$resources/ja.lproj/Localizable.strings"

# Bundle the licenses and notices from the same revisions as the archive.
/usr/bin/python3 -X utf8 - "$packages/checkouts" "$resources/ThirdPartyNotices.txt" <<'PY'
import json
from pathlib import Path
import sys

checkouts = Path(sys.argv[1])
lock = Path("MacStore/ProgramaStorePreview.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
sections = [
    "Ghostty", Path("ghostty/LICENSE").read_text(),
    "libxev", Path("ghostty/vendor/libxev/LICENSE").read_text(),
    "simdutf", Path("ghostty/pkg/simdutf/vendor/LICENSE-MIT").read_text(),
    Path("ghostty/pkg/simdutf/vendor/LICENSE-APACHE").read_text(),
    "Nerd Fonts", Path("ghostty/vendor/nerd-fonts/LICENSE").read_text(),
    "JetBrains Mono", Path("windows/Programa/Fonts/OFL.txt").read_text(),
]
for pin in json.loads(lock.read_text())["pins"]:
    name = pin["identity"]
    if not name.startswith("swift-") or "/" in name:
        raise SystemExit(f"Review third-party notices for {name}")
    package = checkouts / name
    version = pin["state"].get("version") or pin["state"]["revision"]
    sections.extend([f"{name} {version}", (package / "LICENSE.txt").read_text()])
    notice = package / "NOTICE.txt"
    if notice.exists():
        sections.append(notice.read_text())
Path(sys.argv[2]).write_text("\n\n".join(sections))
PY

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
