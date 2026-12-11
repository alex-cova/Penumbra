#!/usr/bin/env python3
"""Fails when a committed Package.resolved pins a dependency differently from Umbra's.

Umbra/Package.resolved is what ships, so it is the reference: a package tested against another
version of the same dependency is not testing what the app runs. Identities that only one side
pins are ignored.

To fix a failure, copy Umbra's `state` for the named identity into the other file and run
`swift package resolve` in that package, which rejects the pin if its manifest cannot accept it.
"""
import json
import subprocess
import sys
from pathlib import Path

REFERENCE = "Umbra/Package.resolved"
# Frozen audit probes, not part of the product.
IGNORED_PREFIXES = ("audit/",)


def pins(path: Path) -> dict:
    return {pin["identity"]: pin["state"] for pin in json.loads(path.read_text())["pins"]}


def label(state: dict) -> str:
    return f"{state.get('version') or state.get('branch') or '?'} ({state.get('revision', '')[:8]})"


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    tracked = subprocess.check_output(
        ["git", "ls-files", "*Package.resolved"], cwd=root, text=True
    ).split()
    reference = pins(root / REFERENCE)
    problems = []
    for name in tracked:
        if name == REFERENCE or name.startswith(IGNORED_PREFIXES):
            continue
        for identity, state in sorted(pins(root / name).items()):
            expected = reference.get(identity)
            if expected is None:
                continue
            if (state.get("revision"), state.get("version")) != (expected.get("revision"), expected.get("version")):
                problems.append(f"{name}: {identity} is {label(state)}, Umbra ships {label(expected)}")
    if problems:
        print(f"Package.resolved pins differ from {REFERENCE}:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    print("Package.resolved pins agree.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
