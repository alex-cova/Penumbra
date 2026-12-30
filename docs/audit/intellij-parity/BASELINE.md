# Baseline

State of the repository before this initiative: commit `9031fdf6` (`main`), measured on 30 December 2026 (machine clock).

## Environment

| | |
|---|---|
| Machine | MacBook Pro, Apple M1 Pro, 32 GB |
| macOS | 27.3 |
| Xcode / Swift | 27.3 / 6.4.4 |
| JDK used by tests | Temurin 24.0.2 (`UMBRA_REQUIRE_JDK=1`) |

Other installed JDKs: 21, 25, 26 and 27. JDK 17 is not installed.

## Build and test results

All stages passed. Commands are those of `.github/workflows/editor-ci.yml`.

| Stage | Time | Result |
|---|---|---|
| Root package build with tests | 109 s | ok |
| Root tests (`swift test`) | 1,329 s | 7,031 XCTest, 32 skipped, 0 failures; 20 Swift Testing |
| Umbra app build with tests | 528 s | ok |
| Umbra tests, `ExternalACPLiveTests` excluded | 1,247 s | 4,914 XCTest, 136 skipped, 0 failures; 114 Swift Testing |
| SubprocessKit | 15 s | 60 XCTest, 1 Swift Testing |
| GitIntelligence | 9 s | 8 Swift Testing |
| AgentKitMLX | 75 s | 83 Swift Testing |
| DatabaseKit (one hanging test skipped, as CI does) | 101 s | 45 Swift Testing |
| AgentKit | 29 s | 1,047 Swift Testing |

The app tests ran with shims for `codex`, `claude`, `codex-acp`, `claude-agent-acp`, `npm` and `npx` on `PATH`; none was called. The user-state guard (`Scripts/ci-user-state-guard.sh`) found no changes.

## What the baseline does not cover

These tests are opt-in and did not run, locally or in CI:

- 53 app UI tests (`UMBRA_UI_TESTS`), which need a window server.
- Live tests against real agent CLIs, language servers, lldb-dap, Xcode, the Simulator and database containers.
- Parity and quality scoring (`SWIFT_PARITY`, `JAVA_QUALITY`, `JAVA_DIFFERENTIAL`).

## Known limitations of the existing tests

The refactoring suites checked the edit text, not the behavior of the edited program. The behavior tests added by this work compile and run fixtures before and after each refactoring. At `9031fdf6`, 58 of 67 of them failed.
