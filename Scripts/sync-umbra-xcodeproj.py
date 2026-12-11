#!/usr/bin/env python3
"""Rewrites the file exclusions of Umbra/Umbra.xcodeproj from what is on disk.

The project compiles Umbra/Sources/Umbra through a file-system-synchronized group, so new Swift files
need no entry. What Xcode cannot do is exclude a *folder* from the target (membershipExceptions
takes files only): without an entry per file it copies the debug adapter's .class and .java files
into the app's Resources. Run this after the adapter is rebuilt (Tools/JavaDebugAdapter/build.sh) or
when Package.swift's `exclude:` list for the Umbra target changes. It is idempotent.

    Scripts/sync-umbra-xcodeproj.py            # rewrite the project
    Scripts/sync-umbra-xcodeproj.py --check    # exit 1 if the project is out of date
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Umbra" / "Sources" / "Umbra"
PROJECT = ROOT / "Umbra" / "Umbra.xcodeproj" / "project.pbxproj"

# Mirrors `exclude:` of the Umbra target in Package.swift (paths relative to Umbra/Sources/Umbra); a
# folder stands for every file under it. The jar is excluded too, because the project copies it
# into Resources through an explicit reference (a synchronized group skips file types it does not
# know, so it would never be copied on its own).
EXCLUDED = [
    "SplitView/LICENSE",
    "SplitView/README.md",
    "Tools/JavaDebugAdapter/build.sh",
    "Tools/JavaDebugAdapter/build/java-debug-adapter.jar",
    "Tools/JavaDebugAdapter/build/classes",
    "Tools/JavaDebugAdapter/build/test-classes",
    "Tools/JavaDebugAdapter/build/test-sources.txt",
    "Tools/JavaDebugAdapter/build/sources.txt",
    "Tools/JavaDebugAdapter/src",
    "Tools/JavaAnalysisServer/build.sh",
    "Tools/JavaAnalysisServer/build/java-analysis-server.jar",
    "Tools/JavaAnalysisServer/build/classes",
    "Tools/JavaAnalysisServer/build/sources.txt",
    "Tools/JavaAnalysisServer/src",
    # The JaCoCo jars are fetched, not committed, and copied through explicit references as well.
    "Tools/JaCoCo/fetch.sh",
    "Tools/JaCoCo/build/jacocoagent.jar",
    "Tools/JaCoCo/build/jacococli.jar",
]


def excluded_files():
    # Every folder's CLAUDE.md is agent guidance, not an app resource (Package.swift lists them one by one).
    files = {p.relative_to(SOURCES).as_posix() for p in SOURCES.rglob("CLAUDE.md")}
    for entry in EXCLUDED:
        path = SOURCES / entry
        if path.is_dir():
            files.update(p.relative_to(SOURCES).as_posix() for p in path.rglob("*") if p.is_file() and p.name != ".DS_Store")
        elif path.is_file():
            files.add(entry)
    return sorted(files)


def versioned_files():
    """Tracked files and new ones git would add, relative to SOURCES; build outputs are ignored files."""
    names = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=SOURCES, text=True)
    return set(names.split("\0"))


def main():
    text = PROJECT.read_text()
    pattern = re.compile(r"(membershipExceptions = \(\n)(.*?)(\t\t\t\);)", re.S)
    if not pattern.search(text):
        sys.exit("membershipExceptions block not found in the project")
    def literal(path):
        # Old-style plist: bare words may hold these characters; anything else needs quotes.
        return path if re.fullmatch(r"[A-Za-z0-9_$/.:-]+", path) else '"' + path.replace("\\", "\\\\").replace('"', '\\"') + '"'

    block = "".join(f"\t\t\t\t{literal(f)},\n" for f in excluded_files())
    updated = pattern.sub(lambda m: m.group(1) + block + m.group(3), text, count=1)
    if "--check" in sys.argv:
        # The list also names local build outputs, which a fresh checkout does not have, so only
        # files git knows about are compared.
        versioned = versioned_files()
        listed = {line.strip().rstrip(",").strip('"') for line in pattern.search(text).group(2).splitlines()}
        if listed & versioned != set(excluded_files()) & versioned:
            sys.exit("Umbra/Umbra.xcodeproj is out of date: run Scripts/sync-umbra-xcodeproj.py")
        return
    if updated != text:
        PROJECT.write_text(updated)
        print(f"updated {PROJECT.relative_to(ROOT)}: {len(excluded_files())} excluded files")
    else:
        print("already up to date")


if __name__ == "__main__":
    main()
