#!/usr/bin/env bash
set -euo pipefail

fixture_dir=$(cd "$(dirname "$0")" && pwd)
bundles=$(mktemp -d /private/tmp/programa-boundary-bundles.XXXXXXXX)
outside=$(mktemp -d "$PWD/.programa-boundary.XXXXXXXX")
trap 'rm -f "$outside/sentinel" "$outside/tool"; rmdir "$outside"' EXIT
printf '%s\n' synthetic > "$outside/sentinel"
printf '%s\n' 'int main(void) { return 0; }' | clang -x c - -o "$outside/tool"
clang -Wall -Wextra -Werror "$fixture_dir/boundary.c" -o "$bundles/boundary"

for variant in control sandboxed; do
  bundle="$bundles/$variant.app"
  mkdir -p "$bundle/Contents/MacOS"
  cp "$bundles/boundary" "$bundle/Contents/MacOS/boundary"
  python3 - "$bundle/Contents/Info.plist" "com.darkroom.programa.boundary-lab.$variant" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as output:
    plistlib.dump({
        "CFBundleIdentifier": sys.argv[2],
        "CFBundleExecutable": "boundary",
        "CFBundlePackageType": "APPL",
        "LSBackgroundOnly": True,
    }, output)
PY
  signing=(--force --sign -)
  if [[ "$variant" == sandboxed ]]; then
    signing+=(--entitlements "$fixture_dir/app.entitlements")
  fi
  codesign "${signing[@]}" "$bundle"
  codesign --verify --deep --strict "$bundle"
  printf '%s\n' "$variant"
  "$bundle/Contents/MacOS/boundary" "$outside/sentinel" "$outside/tool" || printf 'fixture_exit=%s\n' "$?"
done
printf 'Fixtures at %s\n' "$bundles"
