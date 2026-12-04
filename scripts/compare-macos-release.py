#!/usr/bin/env python3
"""Compare signed same-commit Programa macOS payloads before switching the publisher."""

import argparse
import plistlib
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
FEED = "https://github.com/darkroomengineering/programa/releases/latest/download/appcast.xml"
RELEASE = "https://github.com/darkroomengineering/programa/releases/download/rolling"
PROPERTIES = (
    "CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion",
    "SUFeedURL", "SUPublicEDKey", "SURequireSignedFeed",
)


def run(*command):
    return subprocess.check_output(command, cwd=ROOT, stderr=subprocess.STDOUT, text=True).strip()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_feed(directory, version, build, archive):
    xml = (directory / "appcast.xml").read_bytes()
    require(b"<!-- sparkle-signatures:" in xml, f"{directory}: missing appcast signature")
    matches = []
    for item in ET.fromstring(xml).findall("./channel/item"):
        for enclosure in item.findall("enclosure"):
            if enclosure.get("url") == f"{RELEASE}/{archive.name}":
                matches.append((item, enclosure))
    require(len(matches) == 1, f"{directory}: expected one archive at its immutable rolling URL")
    item, enclosure = matches[0]
    for name, value in (("version", build), ("shortVersionString", version)):
        key = f"{{{SPARKLE}}}{name}"
        require((item.findtext(key) or enclosure.get(key)) == value, f"{directory}: unexpected Sparkle {name}")
    require(enclosure.get("length") == str(archive.stat().st_size), f"{directory}: enclosure length is wrong")
    require(bool(enclosure.get(f"{{{SPARKLE}}}edSignature")), f"{directory}: enclosure is unsigned")


def payload(directory, version, build):
    archive = directory / f"programa-macos-{build}.dmg"
    alias = directory / "programa-macos.dmg"
    run("cmp", archive, alias)
    verify_feed(directory, version, build, archive)
    run("xcrun", "stapler", "validate", archive)
    with tempfile.TemporaryDirectory(prefix="programa-release-") as temporary:
        mount = Path(temporary) / "mount"
        mount.mkdir()
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, archive)
        try:
            app = mount / "Programa.app"
            contents = app / "Contents"
            properties = plistlib.loads((contents / "Info.plist").read_bytes())
            expected = {
                "CFBundleIdentifier": "com.darkroom.programa", "CFBundleShortVersionString": version,
                "CFBundleVersion": build, "SUFeedURL": FEED, "SURequireSignedFeed": True,
                "SUPublicEDKey": (ROOT / "scripts/sparkle-public-ed-key.txt").read_text().strip(),
            }
            for key, value in expected.items():
                require(properties.get(key) == value, f"{directory}: unexpected {key}")

            cli = contents / "Resources/bin/programa"
            mcp = contents / "Resources/bin/programa-mcp"
            main = contents / "MacOS" / properties["CFBundleExecutable"]
            sparkle = contents / "Frameworks/Sparkle.framework/Versions/Current/Resources/Info.plist"
            sparkle_version = plistlib.loads(sparkle.read_bytes())["CFBundleShortVersionString"]
            run("scripts/verify_sparkle_artifact.sh", app, sparkle_version)
            run("scripts/verify-release-entitlements.sh", app, cli, mcp)
            run("scripts/verify-release-architectures.sh", main, cli, mcp)
            run("scripts/verify-provision-profile.sh", app)
            signing = run("codesign", "--display", "--verbose=4", app).splitlines()
            signer = [line for line in signing if line.startswith(("TeamIdentifier=", "Authority=Developer ID Application:"))]
            require(len(signer) == 2, f"{directory}: missing Developer ID signer or team")

            symbols = directory / f"programa-dSYMs-{build}.zip"
            uuid = run("dwarfdump", "--uuid", main).split()[1]
            unzip_to = Path(temporary) / "symbols"
            run("ditto", "-x", "-k", symbols, unzip_to)
            symbol_bundles = list(unzip_to.rglob("*.dSYM"))
            require(any(uuid in run("dwarfdump", "--uuid", item) for item in symbol_bundles),
                    f"{directory}: dSYMs do not include the app’s UUID")
            return ([properties.get(key) for key in PROPERTIES], signer, sparkle_version)
        finally:
            run("hdiutil", "detach", mount)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("legacy", type=Path)
    parser.add_argument("shipit", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+", args.build):
        parser.error("--build must be a numeric CFBundleVersion")
    try:
        legacy = payload(args.legacy.resolve(), args.version, args.build)
        candidate = payload(args.shipit.resolve(), args.version, args.build)
        require(legacy == candidate, "App metadata, signer, or embedded Sparkle version do not match")
    except (OSError, KeyError, ValueError, ET.ParseError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Release parity check failed: {getattr(exc, 'output', str(exc))}\n")
    print(f"Signed macOS release payloads match for {args.version} ({args.build})")


if __name__ == "__main__":
    main()
