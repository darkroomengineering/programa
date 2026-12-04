#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  printf 'Usage: %s <built Programa.app>\n' "$0" >&2
  exit 64
fi

fixture_dir="$(cd "$(dirname "$0")" && pwd)"
source_app="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
info="$source_app/Contents/Info.plist"
source_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")"
case "$source_id" in
  com.darkroom.programa|com.darkroom.programa.debug|com.darkroom.programa.debug.*) ;;
  *) printf 'Expected a built Programa bundle, found %s\n' "$source_id" >&2; exit 64 ;;
esac

scratch="$(mktemp -d /tmp/programa-mas-spike.XXXXXXXX)"
printf 'Fixture root: %s\n' "$scratch"
identity="${PROGRAMA_SANDBOX_SPIKE_SIGN_IDENTITY:--}"
options=runtime
if [[ "$identity" == "-" ]]; then
  # With no signing team, Hardened Runtime rejects this app's bundled
  # non-platform frameworks before App Sandbox can be measured.
  options=0
fi
sign=(/usr/bin/codesign --force --options "$options" --timestamp=none --sign "$identity")

prepare() {
  local label="$1" suffix="$2" sandbox="$3"
  local app="$scratch/$label.app"
  /usr/bin/ditto "$source_app" "$app"
  python3 - "$app" "$label" "$suffix" <<'PY'
import pathlib
import plistlib
import sys

app, label, suffix = sys.argv[1:]
contents = pathlib.Path(app, "Contents")
info = contents / "Info.plist"
if info.is_symlink() or contents.is_symlink():
    raise SystemExit("Expected Info.plist inside the copied app bundle")
with info.open("rb") as source:
    plist = plistlib.load(source)

plist["CFBundleIdentifier"] = f"com.darkroom.programa.debug.{suffix}"
plist["CFBundleName"] = label
plist["CFBundleDisplayName"] = label
plist["SUEnableAutomaticChecks"] = False
plist["SUAutomaticallyUpdate"] = False
for key in ("SUFeedURL", "CFBundleURLTypes", "CFBundleDocumentTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations"):
    plist.pop(key, None)

with info.open("wb") as output:
    plistlib.dump(plist, output)
(contents / "embedded.provisionprofile").unlink(missing_ok=True)

for name in ("programa", "programa-mcp"):
    if not (contents / "Resources" / "bin" / name).is_file():
        raise SystemExit(f"Missing bundled executable: {name}")
PY

  # Sign nested code before the image containing it.
  local sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
  local item
  for item in \
    "$sparkle/XPCServices/Downloader.xpc" \
    "$sparkle/XPCServices/Installer.xpc" \
    "$sparkle/Updater.app" \
    "$sparkle/Autoupdate" \
    "$app/Contents/Frameworks/Sparkle.framework" \
    "$app/Contents/Frameworks/Iroh.framework" \
    "$app/Contents/PlugIns/ProgramaDockTilePlugin.plugin"; do
    if [[ -e "$item" ]]; then "${sign[@]}" "$item"; fi
  done

  local app_flags=() helper_flags=()
  if [[ "$sandbox" == yes ]]; then
    app_flags=(--entitlements "$fixture_dir/app.entitlements")
    helper_flags=(--entitlements "$fixture_dir/helper.entitlements")
  fi
  "${sign[@]}" ${helper_flags[@]+"${helper_flags[@]}"} "$app/Contents/Resources/bin/programa"
  "${sign[@]}" ${helper_flags[@]+"${helper_flags[@]}"} "$app/Contents/Resources/bin/programa-mcp"
  "${sign[@]}" ${app_flags[@]+"${app_flags[@]}"} "$app"
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$app"

  local executable
  executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
  /usr/bin/shasum -a 256 "$source_app/Contents/MacOS/$executable" > "$scratch/$suffix-source.sha256"
  /usr/bin/codesign -d --entitlements :- "$app" > "$scratch/$suffix-app.entitlements" 2>/dev/null
  /usr/bin/codesign -d --entitlements :- "$app/Contents/Resources/bin/programa" > "$scratch/$suffix-cli.entitlements" 2>/dev/null
  /usr/bin/codesign -d --entitlements :- "$app/Contents/Resources/bin/programa-mcp" > "$scratch/$suffix-mcp.entitlements" 2>/dev/null
  if [[ "$sandbox" == yes ]]; then
    python3 - "$fixture_dir" "$scratch" "$suffix" <<'PY'
import pathlib
import plistlib
import sys

fixture, scratch, suffix = (pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3])
for target, expected in (("app", "app"), ("cli", "helper"), ("mcp", "helper")):
    expected_entitlements = plistlib.loads((fixture / f"{expected}.entitlements").read_bytes())
    actual_entitlements = plistlib.loads((scratch / f"{suffix}-{target}.entitlements").read_bytes())
    if actual_entitlements != expected_entitlements:
        raise SystemExit(f"Unexpected signed entitlements for {target}")
PY
  fi
}

prepare "Programa App Sandbox Spike" "store-spike" yes
prepare "Programa App Sandbox Control" "store-control" no
printf 'Sandbox fixture: %s/Programa App Sandbox Spike.app\n' "$scratch"
printf 'Unsandboxed control: %s/Programa App Sandbox Control.app\n' "$scratch"
