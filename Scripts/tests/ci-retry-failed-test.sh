#!/usr/bin/env bash
# Scripts/ci-retry-failed.sh, with a stand-in for `swift test`.
set -uo pipefail

cd "$(dirname "$0")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/retry-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
failures=0

line() { printf "Test Case '-[M.S %s]' %s (0.1 seconds).\n" "$1" "$2"; }
printf '#!/bin/sh\ncat "%s/second"\nexit "$(cat "%s/status")"\n' "${work}" "${work}" > "${work}/fake"
chmod +x "${work}/fake"

# expect NAME WANTED_EXIT SECOND_STATUS, with the first log on stdin and the second run's in $work/second
expect() {
    cat > "${work}/log"
    echo "$3" > "${work}/status"
    Scripts/ci-retry-failed.sh "${work}/log" "${work}/summary" "${work}/fake" >/dev/null 2>&1
    local got=$?
    if [ "${got}" -ne "$2" ]; then echo "FAIL: $1 (exit ${got}, wanted $2)"; failures=1; fi
}

line testA passed > "${work}/second"
line testA failed | expect "a flake passes" 0 0
grep -q "M.S testA" "${work}/summary" || { echo "FAIL: the flake is not in the summary"; failures=1; }
line testA failed | expect "failing twice fails" 1 1
: > "${work}/second"
line testA failed | expect "matching nothing fails" 1 0
line testA passed > "${work}/second"
{ line testA failed; line testB started; } | expect "a crash is not retried" 1 0
{ line testA failed; echo "✘ Test x() failed"; } | expect "a Swift Testing failure is not retried" 1 0
for n in $(seq 1 11); do line "test$n" failed; done | expect "many failures are not retried" 1 0
echo "error: build failed" | expect "no failed case is not retried" 1 0

[ "${failures}" -eq 0 ] && echo "ci-retry-failed: ok"
exit "${failures}"
