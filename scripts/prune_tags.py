"""Temporary artifacts of reload.sh and reloads.sh, under the build cache lock."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import stat
import time


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="prune-tags.sh", allow_abbrev=False,
                                     description="Preview inactive tagged builds in /tmp.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--yes", action="store_true", help="delete after preview")
    mode.add_argument("--dry-run", action="store_true", help="preview only (default)")
    parser.add_argument("--older-than-hours", type=int, default=24, help="default 24, 0 includes recent tags")
    parser.add_argument("--tmp-dir", type=Path, default=Path("/tmp"))
    args = parser.parse_args(argv)
    if args.older_than_hours < 0:
        parser.error("hours must be non-negative")
    return args


def owners(path, mode):
    """A name can belong to multiple tags, e.g. foo's background log and foo-bg's log."""
    name = path.name
    slug = r"([a-z0-9]+(?:-[a-z0-9]+)*)"
    if name == "programa-debug-bg.log":
        return  # Untagged debug background log.
    if stat.S_ISREG(mode):
        match = re.fullmatch(r"programa-(debug|xcodebuild)-" + slug + r"\.log", name)
        if match:
            kind, tag = match.groups()
            yield tag
            if kind == "debug" and tag.endswith("-bg"):
                yield tag[:-3]
    elif stat.S_ISSOCK(mode):
        match = re.fullmatch("programa-" + slug + r"\.sock", name)
        if match:
            tag = match[1]
            yield tag
            if tag.startswith("debug-"):
                yield tag[6:]
    elif stat.S_ISDIR(mode) or stat.S_ISLNK(mode):
        match = re.fullmatch("programa-" + slug, name)
        if not match or name.startswith("programa-last-") or match[1] in ("cli", "shared"):
            return
        tag = match[1]
        if stat.S_ISLNK(mode):
            target = Path(os.readlink(path))
            if target.name not in (name, "programa-shared") and not any(
                (path / "Build/Products" / config).is_dir() for config in ("Debug", "Release")
            ):
                return
        elif shutil.rmtree.avoids_symlink_attacks:
            for config in ("Debug", "Release"):
                products = path / "Build/Products" / config
                if products.is_dir() and products.resolve() == products:
                    break
            else:
                return
        else:
            return
        yield tag
        if tag.startswith("staging-"):
            yield tag[8:]


def listening(path):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(0.25)
        try:
            client.connect(str(path))
        except ConnectionRefusedError:
            return False
        except OSError:
            # A timeout, permission failure or full backlog cannot prove inactivity.
            return True
        return True


@contextmanager
def regular_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise PermissionError(path)
        yield stream


def cli_paths(root):
    link = root / "programa-cli"
    if link.is_symlink():
        yield link.parent / os.readlink(link)
    pointer = root / "programa-last-cli-path"
    if pointer.is_file() and not pointer.is_symlink():
        with regular_file(pointer) as stream:
            yield Path(os.fsdecode(stream.read(4096)).strip())


def running_tags(commands):
    for raw in re.findall(r"/Programa (?:DEV|STAGING) ([^/\n]+?)\.app/", commands):
        yield re.sub("[^a-z0-9]+", "-", raw.lower()).strip("-") or "agent"
    # --name can hide the tag. Both launchers embed the socket in Info.plist.
    for app in re.findall(r"^(/[^\n]+?\.app)/Contents/MacOS/", commands, re.M):
        if Path(app).parent.name not in ("Debug", "Release"):
            continue
        try:
            with regular_file(Path(app) / "Contents/Info.plist") as stream:
                info = plistlib.load(stream)
        except FileNotFoundError:
            continue
        env = info.get("LSEnvironment") if isinstance(info, dict) else None
        if isinstance(env, dict) and isinstance(env.get("PROGRAMA_SOCKET_PATH"), str):
            yield from owners(Path(env["PROGRAMA_SOCKET_PATH"]), stat.S_IFSOCK)


def candidates(root, cutoff, commands, selected=None):
    active = set(running_tags(commands))
    for cli in cli_paths(root):
        if cli.is_file():
            commands += f"\n{cli}\n{cli.resolve()}"
    files = {}
    for path in root.glob("programa-*"):
        try:
            info = path.lstat()
            tags = set(owners(path, info.st_mode))
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(info.st_mode) and path.name.endswith(".sock"):
            active.update(owners(path, stat.S_IFSOCK))
        if not tags or (selected and tags.isdisjoint(selected)):
            continue
        if (info.st_uid != os.getuid() or info.st_mtime > cutoff
                or f"{path}/" in commands or f"/tmp/{path.name}/" in commands
                or (stat.S_ISSOCK(info.st_mode) and listening(path))):
            active.update(tags)
        # Untagged and per-user sockets can coincide with a staging slug.
        if not re.fullmatch(r"programa-(debug|staging|[0-9]+)\.sock", path.name):
            files[path] = (tags, info)
    return {path: (tags, info) for path, (tags, info) in files.items() if tags.isdisjoint(active)}


def prune_tags(args, process_commands):
    root = args.tmp_dir.resolve(strict=True)
    if not root.is_dir():
        raise NotADirectoryError(root)
    cutoff = time.time() - args.older_than_hours * 3600
    preview = candidates(root, cutoff, process_commands())
    if not preview:
        print("No inactive tagged artifacts eligible for cleanup.")
        return
    for path in sorted(preview):
        print(f"Would remove {path}", flush=True)
    if not args.yes:
        print("Dry run. Pass --yes to delete.")
        return
    # A large DerivedData tree can take time. Recheck before each group and
    # after every recursive removal, including apps launched outside reload.
    while preview:
        selected, _ = next(iter(preview.values()))
        current = candidates(root, cutoff, process_commands(), selected)
        for path, (tags, info) in list(preview.items()):
            if tags != selected:
                continue
            del preview[path]
            try:
                if current.get(path) != (tags, info) or path.lstat() != info:
                    continue
            except FileNotFoundError:
                continue
            if stat.S_ISDIR(info.st_mode):
                shutil.rmtree(path)
                print(f"Removed {path}")
                break
            path.unlink()
            print(f"Removed {path}")
