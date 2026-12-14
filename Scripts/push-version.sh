#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Push a new package version to origin.

Updates VERSION and Umbra's Info.plist, creates a "Bump to X.Y.Z." commit, tags the
release, and pushes the branch and tag to origin. Before releasing it runs the happy path
(UmbraHappyPathTests: open, edit, save, run and test a Swift package), or both test suites
with --full-tests (keep the display on; see docs/RELEASE_CHECKLIST.md). A failure prints a
table of the failed tests and stops before tagging.

Usage:
  ./Scripts/push-version.sh [OPTIONS] [VERSION]

Arguments:
  VERSION    Explicit semver (e.g. 1.0.11). Defaults to a patch bump from VERSION.

Options:
  --patch       Bump the patch component (default when VERSION is omitted)
  --minor       Bump the minor component
  --major       Bump the major component
  --full-tests  Run both test suites (about an hour) instead of the happy path
  --skip-tests  Do not run any test before releasing
  --no-push     Commit and tag locally without pushing
  --dry-run     Print actions without changing git state
  -h, --help    Show this help message

Examples:
  ./Scripts/push-version.sh              # 1.0.10 -> 1.0.11
  ./Scripts/push-version.sh 1.1.0        # release 1.1.0
  ./Scripts/push-version.sh --minor      # 1.0.10 -> 1.1.0
  ./Scripts/push-version.sh --dry-run
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

# Reads an XCTest log plus the xUnit files swift test writes and prints one row per
# failed test. Exits 0 only when that suite recorded no failures.
# Scripts/tests/push-version-summary-test.sh calls this through --print-failed-tests.
summarize_suite() {
    /usr/bin/python3 -I - "$1" "$2" "$3" "$4" "$ROOT" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

label, log_path, xunit_path, status_text, root = sys.argv[1:]
status = int(status_text)
root_prefix = root.rstrip("/") + "/" if root else ""

ansi = re.compile(r"\x1b\[[0-9;]*m")
case_re = re.compile(
    r"Test Case '-\[(?P<suite>[\w.]+) (?P<test>\w+)\]' "
    r"(?P<state>started|passed|failed|skipped)"
    r"(?: \((?P<time>[0-9.]+) seconds\))?"
)
error_re = re.compile(
    r"(?P<file>/\S+?):(?P<line>\d+): error: -\[(?P<suite>[\w.]+) (?P<test>\w+)\] : (?P<message>.*)"
)
rollup_re = re.compile(r"Test Suite '(?:All tests|Selected tests)' (?:passed|failed) at ")
executed_re = re.compile(
    r"^\s*Executed (?P<tests>\d+) tests?, with (?P<body>.*) in [0-9.]+ \("
)
st_failed_re = re.compile(
    r"\bTest (?P<name>\S+) failed after (?P<time>[0-9.]+) seconds?"
    r"(?: with (?P<issues>\d+) issues?)?"
)
st_summary_re = re.compile(
    r"Test run with (?P<tests>\d+) tests? in \d+ suites? (?P<state>passed|failed) "
    r"after [0-9.]+ seconds(?: with (?P<issues>\d+) issues?)?"
)
compiler_re = re.compile(r"(?:^|\s)error:")
location_re = re.compile(r"(\S+?):(\d+):\d+:\s*(.+)")

def clip(text, limit=220):
    text = " ".join(text.split())
    if len(text) <= limit:
        return text
    return text[: limit - 3] + "..."

def rel(path):
    if root_prefix and path.startswith(root_prefix):
        return path[len(root_prefix) :]
    return path

def bare(name):
    return name[:-2] if name.endswith("()") else name

def split_location(message):
    match = location_re.match(message)
    if not match:
        return None, message
    return f"{rel(match.group(1))}:{match.group(2)}", match.group(3)

def parse_counts(body):
    skipped_m = re.search(r"(\d+) tests? skipped", body)
    failed_m = re.search(r"(\d+) failures?", body)
    skipped = int(skipped_m.group(1)) if skipped_m else 0
    failed = int(failed_m.group(1)) if failed_m else 0
    return skipped, failed

xctest = {}
order = []

def xctest_record(suite, test):
    key = (suite, test)
    if key not in xctest:
        xctest[key] = {
            "suite": suite,
            "test": test,
            "state": "started",
            "time": None,
            "file": None,
            "line": None,
            "messages": [],
            "details": [],
        }
        order.append(key)
    return xctest[key]

current = None
detail_left = 0
rollup = None
st_summary = None
st_console = []
compiler_errors = []
tail = []
pending_rollup = False

log_file = Path(log_path)
lines = log_file.read_text(encoding="utf-8", errors="replace").splitlines() if log_file.is_file() else []

for raw in lines:
    line = ansi.sub("", raw.split("\r")[-1])
    stripped = line.strip()
    if stripped:
        tail.append(stripped)
        del tail[:-12]

    if pending_rollup and stripped:
        pending_rollup = False
        match = executed_re.match(line)
        if match:
            skipped, failed = parse_counts(match.group("body"))
            rollup = {
                "tests": int(match.group("tests")),
                "skipped": skipped,
                "failed": failed,
            }

    if rollup_re.search(line):
        pending_rollup = True

    if len(compiler_errors) < 8 and compiler_re.search(line) and "error: -[" not in line:
        compiler_errors.append(clip(stripped, 240))

    saw_error = False
    for match in error_re.finditer(line):
        saw_error = True
        rec = xctest_record(match.group("suite"), match.group("test"))
        rec["file"] = match.group("file")
        rec["line"] = match.group("line")
        message = match.group("message").strip()
        if message and message not in rec["messages"]:
            rec["messages"].append(message)
        current = (match.group("suite"), match.group("test"))
        detail_left = 2

    saw_case = False
    for match in case_re.finditer(line):
        saw_case = True
        rec = xctest_record(match.group("suite"), match.group("test"))
        rec["state"] = match.group("state")
        if match.group("time"):
            rec["time"] = float(match.group("time"))
        current = None
        detail_left = 0

    summary = st_summary_re.search(line)
    if summary:
        issues = int(summary.group("issues")) if summary.group("issues") else 0
        st_summary = {
            "tests": int(summary.group("tests")),
            "issues": issues,
            "state": summary.group("state"),
        }

    for match in st_failed_re.finditer(line):
        st_console.append({"name": match.group("name"), "time": float(match.group("time"))})

    if saw_case or saw_error:
        continue
    if current and detail_left > 0 and stripped and not stripped.startswith("Test Suite"):
        rec = xctest[current]
        if stripped not in rec["details"] and stripped not in rec["messages"]:
            rec["details"].append(stripped)
            detail_left -= 1

def xml_failures(path):
    file = Path(path)
    if not file.is_file():
        return []
    try:
        root_el = ET.parse(file).getroot()
    except ET.ParseError:
        return []
    found = []
    for case in root_el.iter("testcase"):
        failures = [node for node in list(case) if node.tag in ("failure", "error")]
        if not failures:
            continue
        messages = []
        for failure in failures:
            text = (failure.get("message") or "").strip() or (failure.text or "").strip()
            if text:
                messages.append(text.splitlines()[0].strip())
        time = case.get("time")
        found.append(
            {
                "classname": case.get("classname") or "",
                "name": case.get("name") or "",
                "time": float(time) if time else None,
                "messages": messages,
            }
        )
    return found

xml_file = Path(xunit_path)
xml_items = xml_failures(xml_file)
if xml_file.suffix:
    xml_items.extend(xml_failures(xml_file.with_name(xml_file.stem + "-swift-testing" + xml_file.suffix)))

rows = []
by_name = {}

def add_row(name, time, location, messages):
    cleaned = []
    for message in messages:
        if not message:
            continue
        if location is None and not cleaned:
            found, rest = split_location(message)
            if found:
                location = found
                message = rest
        message = clip(message)
        if message and message not in cleaned:
            cleaned.append(message)
    existing = by_name.get(name)
    if existing:
        if existing["time"] is None and time is not None:
            existing["time"] = time
        if not existing["location"] and location:
            existing["location"] = location
        for message in cleaned:
            if message not in existing["messages"] and len(existing["messages"]) < 6:
                existing["messages"].append(message)
        return
    row = {"name": name, "time": time, "location": location, "messages": cleaned[:6]}
    rows.append(row)
    by_name[name] = row

for key in order:
    rec = xctest[key]
    failed_state = rec["state"] == "failed"
    assertion = rec["messages"] and rec["state"] not in ("passed", "skipped")
    if not failed_state and not assertion:
        continue
    location = None
    if rec["file"]:
        location = rel(rec["file"])
        if rec["line"]:
            location = f"{location}:{rec['line']}"
    add_row(
        f"{rec['suite']}/{rec['test']}",
        rec["time"],
        location,
        list(rec["messages"]) + list(rec["details"]),
    )
xctest_row_count = len(rows)

unfinished = []
if status != 0:
    for key in order:
        rec = xctest[key]
        if rec["state"] == "started" and not rec["messages"]:
            unfinished.append(f"{rec['suite']}/{rec['test']}")

xml_bares = set()
for item in xml_items:
    name = bare(item["name"])
    xml_bares.add(name)
    display = f"{item['classname']}/{name}" if item["classname"] else name
    add_row(display, item["time"], None, item["messages"])

for item in st_console:
    name = bare(item["name"])
    if name in xml_bares or item["name"] in by_name or name in by_name:
        continue
    add_row(name, item["time"], None, [])

def runner_line(title, tests, skipped, failed):
    word = "test" if tests == 1 else "tests"
    return f"{title} {tests} {word}, {skipped} skipped, {failed} failed"

parts = []
named_xctest = sum(
    1
    for rec in xctest.values()
    if rec["state"] == "failed" or (rec["messages"] and rec["state"] not in ("passed", "skipped"))
)
if rollup:
    parts.append(runner_line("XCTest", rollup["tests"], rollup["skipped"], max(rollup["failed"], named_xctest)))
elif xctest:
    skipped = sum(1 for rec in xctest.values() if rec["state"] == "skipped")
    parts.append(runner_line("XCTest", len(xctest), skipped, named_xctest))

st_named = len(rows) - xctest_row_count
if st_summary or st_named:
    tests = st_summary["tests"] if st_summary else st_named
    failed = st_named
    if st_summary and st_summary["state"] == "failed" and failed == 0:
        failed = st_summary["issues"] or 1
    parts.append(runner_line("Swift Testing", tests, 0, failed))

if unfinished:
    word = "test" if len(unfinished) == 1 else "tests"
    parts.append(f"{len(unfinished)} unfinished {word}")

failed_somewhere = bool(rows or unfinished or status != 0)
if rollup and rollup["failed"]:
    failed_somewhere = True
if st_summary and st_summary["state"] == "failed":
    failed_somewhere = True

verdict = "FAILED" if failed_somewhere else "passed"
bar = "-" * 72
print()
print(bar)
if parts:
    print(f"{label}  {verdict}   " + " · ".join(parts))
elif status != 0:
    print(f"{label}  FAILED   swift test exited {status} and recorded no test results")
else:
    print(f"{label}  passed")

shown = rows[:50]
hidden = len(rows) - len(shown)
if shown or unfinished:
    print()
    print(f"Failed tests ({len(rows) + len(unfinished)})")
    print(f"  {'Time':<8}  Test")
    print(f"  {'-' * 8}  {'-' * 64}")
    for index, row in enumerate(shown):
        if index:
            print()
        time = f"{row['time']:7.3f}s" if row["time"] is not None else f"{'-':>8}"
        print(f"  {time:>8}  {row['name']}")
        messages = row["messages"]
        location = row["location"]
        if location and messages:
            print(f"  {'':>8}  {location}: {messages[0]}")
            extra = messages[1:]
        elif location:
            print(f"  {'':>8}  {location}")
            extra = []
        elif messages:
            print(f"  {'':>8}  {messages[0]}")
            extra = messages[1:]
        else:
            extra = []
        for message in extra:
            print(f"  {'':>8}  {message}")
    if hidden:
        print(f"  {'':>8}  and {hidden} more (see the log)")
    if unfinished and shown:
        print()
    for name in unfinished[:20]:
        print(f"  {'-':>8}  {name}")
        print(f"  {'':>8}  started, no result recorded")
    if len(unfinished) > 20:
        print(f"  {'':>8}  and {len(unfinished) - 20} more unfinished (see the log)")

if status != 0 and not rows and not unfinished:
    print()
    for line in compiler_errors or tail:
        print(f"  {line}")

if failed_somewhere:
    print()
    print(f"Log: {log_path}")
print(bar)
sys.exit(1 if failed_somewhere else 0)
PY
}

run_suite() {
    local label="$1"
    local slug="$2"
    shift 2

    if [[ "$DRY_RUN" == true ]]; then
        local preview=(caffeinate -u -d -i -s swift test "$@")
        echo "[dry-run] ${preview[*]} --xunit-output <results>/${slug}.xml"
        echo "[dry-run] print a table of failed ${label} tests"
        return 0
    fi

    local log="${RESULTS}/${slug}.log"
    local xunit="${RESULTS}/${slug}.xml"
    local cmd=(caffeinate -u -d -i -s swift test "$@")
    cmd+=(--xunit-output "$xunit")

    echo "Running ${label} tests..."
    set +e
    "${cmd[@]}" 2>&1 | tee "$log"
    local status=${PIPESTATUS[0]}
    set -e

    local summary_status=0
    summarize_suite "$label" "$log" "$xunit" "$status" || summary_status=$?
    if [[ "$status" -ne 0 || "$summary_status" -ne 0 ]]; then
        die "${label} tests failed; not releasing"
    fi
}

version_is_valid() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

version_gt() {
    local left="$1"
    local right="$2"
    IFS=. read -r left_major left_minor left_patch <<< "$left"
    IFS=. read -r right_major right_minor right_patch <<< "$right"

    if (( left_major > right_major )); then
        return 0
    fi
    if (( left_major < right_major )); then
        return 1
    fi
    if (( left_minor > right_minor )); then
        return 0
    fi
    if (( left_minor < right_minor )); then
        return 1
    fi
    (( left_patch > right_patch ))
}

bump_version() {
    local current="$1"
    local kind="$2"
    IFS=. read -r major minor patch <<< "$current"

    case "$kind" in
        major)
            major=$((major + 1))
            minor=0
            patch=0
            ;;
        minor)
            minor=$((minor + 1))
            patch=0
            ;;
        patch)
            patch=$((patch + 1))
            ;;
        *)
            die "unknown bump kind: $kind"
            ;;
    esac

    echo "${major}.${minor}.${patch}"
}

SKIP_TESTS=false
FULL_TESTS=false
DRY_RUN=false
NO_PUSH=false
BUMP_KIND="patch"
EXPLICIT_VERSION=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --full-tests)
            FULL_TESTS=true
            shift
            ;;
        --skip-tests)
            SKIP_TESTS=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --no-push)
            NO_PUSH=true
            shift
            ;;
        --patch)
            BUMP_KIND="patch"
            shift
            ;;
        --minor)
            BUMP_KIND="minor"
            shift
            ;;
        --major)
            BUMP_KIND="major"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --print-failed-tests)
            # LABEL LOG XUNIT STATUS. Used by Scripts/tests/push-version-summary-test.sh.
            shift
            [[ $# -eq 4 ]] || die "--print-failed-tests requires LABEL LOG XUNIT STATUS"
            ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
            summarize_suite "$1" "$2" "$3" "$4" || exit $?
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (try --help)"
            ;;
        *)
            if version_is_valid "$1"; then
                EXPLICIT_VERSION="$1"
                shift
            else
                die "invalid version: $1 (expected MAJOR.MINOR.PATCH)"
            fi
            ;;
    esac
done

if [[ $# -gt 0 ]]; then
    die "unexpected arguments: $*"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not inside a git repository"

VERSION_FILE="$ROOT/VERSION"
[[ -f "$VERSION_FILE" ]] || die "missing VERSION file at repository root"

CURRENT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
version_is_valid "$CURRENT_VERSION" || die "invalid current version in VERSION: $CURRENT_VERSION"

if [[ -n "$EXPLICIT_VERSION" ]]; then
    NEW_VERSION="$EXPLICIT_VERSION"
else
    NEW_VERSION="$(bump_version "$CURRENT_VERSION" "$BUMP_KIND")"
fi

version_is_valid "$NEW_VERSION" || die "invalid release version: $NEW_VERSION"

if [[ "$NEW_VERSION" == "$CURRENT_VERSION" ]]; then
    die "new version matches current version ($CURRENT_VERSION)"
fi

if ! version_gt "$NEW_VERSION" "$CURRENT_VERSION"; then
    die "new version $NEW_VERSION must be greater than current version $CURRENT_VERSION"
fi

if git rev-parse -q --verify "refs/tags/$NEW_VERSION" >/dev/null; then
    die "tag $NEW_VERSION already exists"
fi

if [[ "$DRY_RUN" == false && -n "$(git status --porcelain)" ]]; then
    die "working tree is not clean; commit or stash changes before releasing"
fi

INFO_PLIST="$ROOT/Umbra/Resources/Info.plist"
APPCAST="$ROOT/website/appcast.xml"

plist_get() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$INFO_PLIST"
}

# The three places a version lives must agree before a new one is written. The appcast is updated by
# the release workflow after the tag, so it may trail but must never be ahead of the new version.
for key in CFBundleShortVersionString CFBundleVersion; do
    value="$(plist_get "$key")"
    [[ "$value" == "$CURRENT_VERSION" ]] || die "Info.plist $key is $value but VERSION is $CURRENT_VERSION"
done
APPCAST_VERSION="$(xmllint --xpath 'string(/rss/channel/item[1]/*[local-name()="shortVersionString"])' "$APPCAST")"
version_is_valid "$APPCAST_VERSION" || die "cannot read the latest version from website/appcast.xml"
if version_gt "$APPCAST_VERSION" "$NEW_VERSION"; then
    die "website/appcast.xml already lists $APPCAST_VERSION, newer than $NEW_VERSION"
fi

BRANCH="$(git branch --show-current)"
if [[ "$BRANCH" != "main" ]]; then
    echo "warning: current branch is '$BRANCH', not 'main'" >&2
fi

if ! git remote get-url origin >/dev/null 2>&1; then
    die "remote 'origin' is not configured"
fi

echo "Releasing $CURRENT_VERSION -> $NEW_VERSION"

if [[ "$SKIP_TESTS" == false ]]; then
    # One suite at a time: some Umbra tests count parses and fail on a saturated machine.
    if [[ "$DRY_RUN" == false ]]; then
        RESULTS="$(mktemp -d "${TMPDIR:-/tmp}/push-version-tests.XXXXXX")"
    fi
    if [[ "$FULL_TESTS" == true ]]; then
        run_suite Library library
        run_suite Umbra umbra --package-path Umbra
    else
        run_suite "happy path" happy-path --package-path Umbra --filter UmbraHappyPathTests
        # A skipped or renamed test exits 0, which would release with nothing tested.
        if [[ "$DRY_RUN" == false ]] \
            && ! grep -q "UmbraTests.UmbraHappyPathTests .*' passed" "${RESULTS}/happy-path.log"; then
            die "the happy path did not run; not releasing"
        fi
    fi
else
    echo "Skipping tests (--skip-tests)"
fi

if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] printf '%s' '$NEW_VERSION' > VERSION"
else
    printf '%s\n' "$NEW_VERSION" > "$VERSION_FILE"
fi

if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] set CFBundleShortVersionString and CFBundleVersion to $NEW_VERSION in Umbra/Resources/Info.plist"
    echo "[dry-run] git add VERSION Umbra/Resources/Info.plist"
    echo "[dry-run] git commit -m \"Bump to $NEW_VERSION.\""
    echo "[dry-run] git tag -a \"$NEW_VERSION\" -m \"$NEW_VERSION\""
    if [[ "$NO_PUSH" == false ]]; then
        echo "[dry-run] git push origin HEAD"
        echo "[dry-run] git push origin \"$NEW_VERSION\""
    fi
else
    for key in CFBundleShortVersionString CFBundleVersion; do
        /usr/libexec/PlistBuddy -c "Set :$key $NEW_VERSION" "$INFO_PLIST"
    done
    git add VERSION "$INFO_PLIST"
    git commit -m "Bump to $NEW_VERSION."
    git tag -a "$NEW_VERSION" -m "$NEW_VERSION"

    if [[ "$NO_PUSH" == false ]]; then
        git push origin HEAD
        git push origin "$NEW_VERSION"
    else
        echo "Created local commit and tag (--no-push); push manually when ready."
    fi
fi

echo "Done. Released $NEW_VERSION."
