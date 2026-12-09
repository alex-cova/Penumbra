# Architecture and concurrency (second pass)

The module map and production paths in [`../ARCHITECTURE_AUDIT.md`](../ARCHITECTURE_AUDIT.md) stand. The builds
confirm the boundary that matters: the root package builds without the app. This file adds what the second pass
found.

## One problem behind three findings: path identity

The WIP adds symlink resolution in several places, each with its own rule:

| Place | Rule | Result |
| --- | --- | --- |
| `IDEGitStatus.swift:1309` | resolve the whole path | acts on a symlink's target (SP-01, P0) |
| `DAPDebugSession.swift` launch | `realpath` the whole path | misses in-package symlinked folders (SP-03) |
| `DAPDebugSession.swift:279` | no resolution | disagrees with launch (SP-03) |
| language-server document URIs | resolve symlinks | may produce URIs outside the workspace (**unverified**) |
| `IDEProjectModel.visibleEntries` | resolve per directory | cost on large trees (**unmeasured**) |

**Recommendation:** one small type that answers the questions separately: *which directory entry is this?*
(resolve parents, keep the name), *are these two the same file?* (full resolution), and *how did the tool record
it?* (map only the root prefix). Migrate Git and DAP first, because those two have reproduced defects.

## Concurrency

- The added lines contain two `nonisolated(unsafe)` statics (`linkedItemLimit`, `menuOverrides`) and two
  `Task.detached` uses. No new `@unchecked Sendable`, `try!` or forced cast outside the audit probe. No race was
  reproduced. `menuOverrides` should be `@MainActor` if all its users are.
- SP-09: one detached planner still ignores cancellation.
- SP-13 is an ordering fact worth keeping in mind: Test Results now has a provisional state (rows from console
  lines) before the authoritative one (the result bundle). Consumers must check `isRunning`.

## Security and reliability

- Secrets: the four credential stores use the Keychain with an accessibility class. A pattern search found no
  tracked live-looking keys and no log statement printing a token. This is a search, not a proof.
- Data integrity: SP-01 (destroys uncommitted work), SP-05 (overwrites a damaged store).
- External writes: SP-02.
- Not examined in this pass: agent tool sandboxing, database TLS, HTTP client redirects, update signing.
