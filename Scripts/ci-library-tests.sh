#!/usr/bin/env bash
# The whole root (library) test suite, against the bundle `swift build --build-tests` produced.
#
# Needs a live display (see CLAUDE.md "Common commands"); caffeinate keeps it on.
# A missing JDK is a failure, not a skip (UMBRA_REQUIRE_JDK).
set -uo pipefail

cd "$(dirname "$0")/.."

TMP="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
RESULTS="${TMP}/results"
XUNIT="${RESULTS}/library.xml"
LOG="${RESULTS}/library.log"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
mkdir -p "${RESULTS}"
rm -f "${XUNIT}" "${XUNIT%.xml}-swift-testing.xml" "${LOG}"

if ! /usr/libexec/java_home >/dev/null 2>&1 && [ -z "${JAVA_HOME:-}" ]; then
    echo "error: no JDK found (java_home failed and JAVA_HOME is unset); the Java suites need one" >&2
    exit 1
fi
export UMBRA_REQUIRE_JDK=1

# Suites left out on CI. Each entry needs a comment saying why; they still run locally.
QUARANTINE=(
    # Passes locally, fails on the hosted runner: more provider requests than the coalescing bound.
    'EditorEventAmplificationTests/testEditsAreCoalescedBeforeTheyReachTheProviders'
    # Passes locally; on the hosted runner a different case fails each run, as synthesized gutter
    # clicks do not reliably arrive.
    'GutterAnnotationInteractionTests'
    # Passes locally, fails on the hosted runner: the legacy scroller strip has no width there.
    'OverlayScrollerTests/testLegacyStyleKeepsTheScrollerVisibleAndReservesItsStrip'
    # Passes locally, fails on the hosted runner: too few CPU samples from the profiled program.
    'JavaInstrumentationRealJDKTests/testProfileOfACPUBoundProgramEndToEnd'
)

skip_args=()
if [ "${#QUARANTINE[@]}" -gt 0 ]; then
    skip_args=(--skip "$(IFS='|'; echo "${QUARANTINE[*]}")")
fi

caffeinate -u -d -i -s swift test \
  --skip-build \
  ${skip_args[@]+"${skip_args[@]}"} \
  --xunit-output "${XUNIT}" 2>&1 | tee "${LOG}"
test_status=$?

# A few failures get a second run on their own; its results are added to the log read below.
if [ "${test_status}" -ne 0 ] && Scripts/ci-retry-failed.sh "${LOG}" "${SUMMARY}" \
    caffeinate -u -d -i -s swift test --skip-build; then
    test_status=0
fi

check_status=0
/usr/bin/python3 -I - "${SUMMARY}" "${LOG}" <<'PY' || check_status=$?
import re, sys

summary, log = sys.argv[1:]
# Not anchored: a test's own printing can run into the start of XCTest's line.
case_pattern = re.compile(r"Test Case '-\[([\w.]+) (\w+)\]' (started|passed|failed|skipped)\b")
cases = {}
with open(log, encoding="utf-8", errors="replace") as source:
    for line in source:
        for match in case_pattern.finditer(line):
            suite, test, status = match.groups()
            cases[suite, test] = status

def named(status):
    return sorted(f"{suite}.{test}" for (suite, test), value in cases.items() if value == status)

failed, unfinished = named("failed"), named("started")
lines = [
    "### Library tests",
    f"- XCTest cases: {len(cases)}, passed {len(named('passed'))}, skipped {len(named('skipped'))}, failed {len(failed)}, unfinished {len(unfinished)}",
]
lines += [f"  - failed: {name}" for name in failed[:50]]
lines += [f"  - unfinished (crash or hang): {name}" for name in unfinished[:10]]
# A run that executed next to nothing would otherwise look green.
too_few = len(cases) < 4000
if too_few:
    lines.append(f"- **only {len(cases)} cases ran; the suite has more than 5,000**")
report = "\n".join(lines)
print(report)
with open(summary, "a", encoding="utf-8") as sink:
    sink.write(report + "\n")
sys.exit(1 if too_few or unfinished else 0)
PY

[ "${test_status}" -eq 0 ] && [ "${check_status}" -eq 0 ]
