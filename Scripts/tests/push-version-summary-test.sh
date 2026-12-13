#!/usr/bin/env bash
# The release script prints a table of failed tests. These fixtures lock that table.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
script="${root}/Scripts/push-version.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/push-version-summary.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

fail() {
    echo "error: $*" >&2
    echo "---- stdout ----" >&2
    cat "${tmp}/out" >&2 || true
    echo "---- stderr ----" >&2
    cat "${tmp}/err" >&2 || true
    exit 1
}

run_summary() {
    local expected="$1"
    shift
    set +e
    "${script}" --print-failed-tests "$@" >"${tmp}/out" 2>"${tmp}/err"
    local status=$?
    set -e
    [[ "${status}" -eq "${expected}" ]] || fail "exit ${status}, expected ${expected}"
    [[ ! -s "${tmp}/err" ]] || fail "summarizer wrote to stderr"
}

assert_has() {
    grep -F -q "$1" "${tmp}/out" || fail "missing: $1"
}

assert_lacks() {
    if grep -F -q "$1" "${tmp}/out"; then
        fail "unexpected: $1"
    fi
}

# XCTest: a passing case, a skip, and a failure whose result line is glued to other output.
source_file="${root}/Tests/FooTests.swift"
cat >"${tmp}/library.log" <<EOF
Test Case '-[PenumbraTests.FooTests testOk]' passed (0.010 seconds).
Test Case '-[PenumbraTests.FooTests testSkip]' skipped (0.000 seconds).
${source_file}:12: error: -[PenumbraTests.FooTests testBar] : XCTAssertEqual failed - ("1") is not equal to ("2")
extra detail about the mismatch
noiseTest Case '-[PenumbraTests.FooTests testBar]' failed (1.250 seconds).
Test Suite 'All tests' failed at 2026-12-13 00:00:00.000.
	 Executed 3 tests, with 1 test skipped and 1 failure (0 unexpected) in 1.260 (1.261) seconds
EOF

run_summary 1 Library "${tmp}/library.log" "${tmp}/missing.xml" 1
assert_has "Library  FAILED   XCTest 3 tests, 1 skipped, 1 failed"
assert_has "Failed tests (1)"
assert_has "PenumbraTests.FooTests/testBar"
assert_has "1.250s"
assert_has "Tests/FooTests.swift:12: XCTAssertEqual failed - (\"1\") is not equal to (\"2\")"
assert_has "extra detail about the mismatch"
assert_has "Log: ${tmp}/library.log"
# A zero exit does not hide a failure the log already recorded.
run_summary 1 Library "${tmp}/library.log" "${tmp}/missing.xml" 0

# Swift Testing: the xUnit sibling is the source of the name, so the console line is not a second row.
cat >"${tmp}/swift.log" <<'EOF'
Test testBaz() failed after 0.010 seconds with 1 issue.
Test run with 1 test in 1 suite failed after 0.010 seconds with 1 issue.
EOF
# swift test writes Swift Testing results beside the xUnit path, with "-swift-testing" in the name.
cat >"${tmp}/swift-swift-testing.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="BarTests" tests="1" failures="1">
    <testcase classname="BarTests" name="testBaz()" time="0.010">
      <failure message="BarTests.swift:4:3: Expectation failed: (left → 1) == (right → 2)"/>
    </testcase>
  </testsuite>
</testsuites>
EOF
run_summary 1 Library "${tmp}/swift.log" "${tmp}/swift.xml" 1
assert_has "Swift Testing 1 test, 0 skipped, 1 failed"
assert_has "BarTests/testBaz"
assert_has "0.010s"
assert_has "BarTests.swift:4: Expectation failed: (left → 1) == (right → 2)"
[[ "$(grep -c 'testBaz' "${tmp}/out")" -eq 1 ]] || fail "Swift Testing failure was listed more than once"
assert_lacks "  run"

# Build failure: no cases, so the compiler errors are the list.
cat >"${tmp}/build.log" <<'EOF'
/tmp/File.swift:3:5: error: cannot find 'nope' in scope
error: fatal error
EOF
run_summary 1 Library "${tmp}/build.log" "${tmp}/missing.xml" 1
assert_has "Library  FAILED   swift test exited 1 and recorded no test results"
assert_has "cannot find 'nope' in scope"
assert_has "error: fatal error"
assert_lacks "Failed tests"

# A test that started and never finished is listed when the process fails.
cat >"${tmp}/hang.log" <<'EOF'
Test Case '-[PenumbraTests.FooTests testHang]' started.
EOF
run_summary 1 Library "${tmp}/hang.log" "${tmp}/missing.xml" 1
assert_has "1 unfinished test"
assert_has "PenumbraTests.FooTests/testHang"
assert_has "started, no result recorded"

# A green suite is one line and no failure table.
cat >"${tmp}/pass.log" <<'EOF'
Test Case '-[PenumbraTests.FooTests testOk]' passed (0.010 seconds).
Test Suite 'All tests' passed at 2026-12-13 00:00:00.000.
	 Executed 2 tests, with 0 failures (0 unexpected) in 0.010 (0.011) seconds
Test run with 1 test in 1 suite passed after 0.001 seconds.
EOF
run_summary 0 Library "${tmp}/pass.log" "${tmp}/missing.xml" 0
assert_has "Library  passed   XCTest 2 tests, 0 skipped, 0 failed · Swift Testing 1 test, 0 skipped, 0 failed"
assert_lacks "Failed tests"
assert_lacks "Log:"
