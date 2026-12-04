#!/usr/bin/env python3
"""Copy the canonical Windows App Link resolver and catalog into its consuming app projects."""

import argparse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = [
    ROOT / "windows/Programa/CompanionDiscovery.cs",
    ROOT / "windows/Programa/WindowsCompanionPlatform.cs",
    ROOT / "windows/Programa/WindowsCompanionTrust.cs",
    ROOT / "contracts/link/v1/windows-apps.json",
]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Report stale generated copies without writing.")
    parser.add_argument("projects", nargs="+", type=Path, help="Windows project directories that embed App Link.")
    args = parser.parse_args()
    stale = []
    for project in args.projects:
        if not project.is_dir() or not any(project.glob("*.csproj")):
            parser.error(f"{project} is not a Windows project directory")
        destination = project / "AppLink"
        if not args.check:
            destination.mkdir(exist_ok=True)
        for source in SOURCES:
            target = destination / source.name
            expected = source.read_bytes()
            if target.exists() and target.read_bytes() == expected:
                continue
            if args.check:
                stale.append(target)
            else:
                target.write_bytes(expected)
    if stale:
        parser.exit(1, "Stale Windows App Link copies:\n" + "\n".join(map(str, stale)) + "\n")


if __name__ == "__main__":
    main()
