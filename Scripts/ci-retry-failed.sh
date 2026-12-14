#!/usr/bin/env bash
# Runs the XCTest cases that failed in LOG once more, on their own, so a timing flake on the runner
# does not fail the job. A test that fails both times still does.
#
# Usage: Scripts/ci-retry-failed.sh LOG SUMMARY swift test ...
# The retry's output is appended to LOG, so what reads the log afterwards sees each case's last result.
# Exits 0 only when every failed case passed on the second run. It does not retry, and fails, after a
# crash or hang, a Swift Testing failure, a failure with no XCTest case to name, or too many failures.
set -uo pipefail

[ "$#" -ge 3 ] || { echo "usage: $0 LOG SUMMARY COMMAND..." >&2; exit 2; }
log="$1"
summary="$2"
shift 2

filter="$(/usr/bin/python3 -I - "${log}" <<'PY'
import re, sys

case = re.compile(r"Test Case '-\[([\w.]+) (\w+)\]' (started|passed|failed|skipped)\b")
cases, swift_testing_failed = {}, False
with open(sys.argv[1], encoding="utf-8", errors="replace") as source:
    for line in source:
        for suite, test, status in case.findall(line):
            cases[suite, test] = status
        swift_testing_failed = swift_testing_failed or line.startswith("✘ ")
failed = sorted(key for key, status in cases.items() if status == "failed")
unfinished = [key for key, status in cases.items() if status == "started"]
# More than this is a broken build of the app, not a flake.
if failed and len(failed) <= 10 and not unfinished and not swift_testing_failed:
    print("|".join(f"^{re.escape(suite)}/{test}$" for suite, test in failed))
PY
)"
[ -n "${filter}" ] || { echo "Not retrying: the failure is not a few XCTest cases."; exit 1; }

echo "Retrying: ${filter}"
retry_log="${log}.retry"
"$@" --filter "${filter}" 2>&1 | tee "${retry_log}"
status=$?
cat "${retry_log}" >> "${log}"
# A filter that matched nothing exits 0.
grep -q "Test Case '-\[.*\]' passed" "${retry_log}" || status=1

if [ "${status}" -eq 0 ]; then
    {
        echo "### Passed on a second run (flaky on this runner)"
        grep "Test Case '-\[.*\]' passed" "${retry_log}" | sed -E "s/.*'-\[(.*)\]'.*/- \1/"
    } | tee -a "${summary}"
fi
exit "${status}"
