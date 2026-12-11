#!/usr/bin/env bash
# SwiftLint on what changed since a base commit, failing only when a change adds violations.
#
# The repository has tens of thousands of older violations, too many to keep in a committed baseline.
# Instead the base commit's copy of each changed file is linted too, and a file fails a rule only
# when it now breaks it more often than before. Line moves and a long file getting longer do not
# count; a file that moved or was split counts as new.
#
# Usage: Scripts/check-lint.sh [base-ref]   (default: the merge base with origin/main)
# Compares the working tree, so uncommitted and untracked files are checked too.
set -euo pipefail

cd "$(dirname "$0")/.."

base="${1:-$(git merge-base origin/main HEAD)}"
git rev-parse --verify --quiet "${base}^{commit}" >/dev/null || { echo "error: unknown base ${base}" >&2; exit 1; }

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lint.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
mkdir "${work}/base"

changed=()
while IFS= read -r file; do
    [ -f "${file}" ] && changed+=("${file}")
done < <({ git diff --name-only --diff-filter=AMR "${base}" -- '*.swift'; git ls-files --others --exclude-standard -- '*.swift'; } | sort -u)

if [ "${#changed[@]}" -eq 0 ]; then
    echo "No Swift files changed since ${base}."
    exit 0
fi
echo "Linting ${#changed[@]} Swift files changed since ${base}."

# Same configuration on both sides, so only the sources differ.
cp .swiftlint.yml "${work}/base/"
older=()
for file in "${changed[@]}"; do
    if git cat-file -e "${base}:${file}" 2>/dev/null; then
        mkdir -p "${work}/base/$(dirname "${file}")"
        git show "${base}:${file}" > "${work}/base/${file}"
        older+=("${file}")
    fi
done

# SwiftLint exits non-zero when it finds violations; the reports are what matter here.
echo '[]' > "${work}/before.json"
if [ "${#older[@]}" -gt 0 ]; then
    (cd "${work}/base" && swiftlint lint --quiet --force-exclude --reporter json "${older[@]}" > "${work}/before.json") || true
fi
swiftlint lint --quiet --force-exclude --reporter json "${changed[@]}" > "${work}/after.json" || true

/usr/bin/python3 -I - "${work}/before.json" "${work}/after.json" "${work}/base" "${PWD}" <<'PY'
import collections, json, os, sys

before_path, after_path, base_root, head_root = sys.argv[1:]

def load(path, root):
    with open(path, encoding="utf-8") as source:
        violations = json.load(source)
    prefixes = (os.path.realpath(root) + os.sep, os.path.abspath(root) + os.sep)
    grouped = collections.defaultdict(list)
    for violation in violations:
        name = violation["file"]
        for prefix in prefixes:
            name = name.removeprefix(prefix)
        grouped[name, violation["rule_id"]].append(violation)
    return grouped

before, after = load(before_path, base_root), load(after_path, head_root)
failed = False
for (name, rule), found in sorted(after.items()):
    added = len(found) - len(before.get((name, rule), []))
    if added <= 0:
        continue
    failed = True
    lines = ", ".join(str(v["line"]) for v in found[:10])
    print(f"{name}: {added} more {rule} violation(s). {found[0]['reason']} (lines breaking it: {lines})")
if failed:
    sys.exit(1)
print("No new violations.")
PY
