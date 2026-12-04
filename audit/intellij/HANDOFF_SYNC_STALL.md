# Investigating the 305 ms Gradle sync stall

**Status, 2026-12-03.** An unsampled Release run on balatro4j reproduced a 305 ms main-queue delay and an overlapping 328 ms run-loop pass about 69 seconds after the monitor started. The delayed pass ended roughly one second before the model cache write, estimated from the report and cache file timestamps. The stack responsible for that event is still unknown. The probe labels the entire wait for Gradle and the Java index `synced`.

## What to pick up

Use the existing uncommitted capture on branch `intellij-parity-phases-a-d` (base for this work `1f343f47`). The earlier untracked `HANDOFF.md` and `HANDOFF_EXPLORER_ROWS.md` predate this investigation. See `HANDOFF.md` for repository rules. Commit, push and score changes require a user request.

- `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift` implements opt-in Apple silicon main-thread stack collection. During `synced`, it samples after 50 ms overdue and about every 20 ms thereafter, up to 512 samples. It reads frame records without suspending the main thread and resolves symbols after measurement. A moving stack can yield partial frames. A standalone control with a 310 ms main-thread sleep produced a 315 ms heartbeat and 11 samples, including the sleeping function.
- `Umbra/Sources/Umbra/Projects/IDEGradleProjectSystem.swift` brackets the synchronous model-cache store with audit-only monotonic timestamps. `audit/intellij/probe/run_probe.py` passes the opt-in flag. `audit/intellij/probe/README.md` records the measurement method and the two Time Profiler runs.
- The instrumented Release binary starts with SHA-256 `df596c75f66bc937`. The earlier unsampled reproduction and two Time Profiler trials used `066e53374bd673e5`. The Release build succeeded. Verification covered the standalone control and real-window scenarios. The full Swift test suite was not run. No production fix has been applied.

## Evidence on this Mac

Each directory below contains the JSON report. These are local temporary artifacts. Copy them along with the working-tree diff if delegating to another machine.

| Directory under `/private/tmp/` | Evidence |
| --- | --- |
| `penumbra-sync-investigation-1` | Unsampled 305 ms heartbeat, 328 ms pass. Gradle synced. The trust-sheet dismissal step returned false despite the overall evaluator passing. |
| `penumbra-sync-profile`, `penumbra-sync-profile-repeat` | Both contain `sync.trace`. Longest sync passes were 83 and 112 ms. Main-thread samples at publication included Gradle build-file enumeration, Gradle tree construction and rendering. |
| `umbra-sync-trigger-1` | 53 ms heartbeat, 58 ms pass, 10.5 ms cache store. |
| `umbra-sync-trigger-2` | 72 ms heartbeat, 78 and 80 ms passes, 12.2 ms cache store. |
| `umbra-sync-trigger-3` | 66 ms heartbeat, 69 ms pass, 7.4 ms cache store. Trust-sheet dismissal also returned false here, so that condition alone is insufficient to reproduce the long stall. |
| `umbra-sync-trigger-4` | 55 ms heartbeat, run-loop passes in ms: 58. Cache store took 12.7 ms. |

All four triggered trials finished and passed the scenario evaluator. None captured a sync heartbeat above 200 ms. No probe is running.

## Next experiment

Capture an actual long event and attribute only the stacks inside it. Preserve each report in a separate directory. Reuse the Release audit binary on this checkout with the command below. Omit `--no-build` on a fresh machine or after changing Swift code. The probe copies the fixture and drives a real window.

```sh
out=$(mktemp -d /private/tmp/umbra-sync-followup.XXXXXX)
JAVA_HOME=/Users/alex/.sdkman/candidates/java/25.0.4.1+1-tem \
  caffeinate -u -d -i -s python3 -I audit/intellij/probe/run_probe.py \
  --release --no-build --capture-sync-stacks --scenario real-project-errors \
  --fixture /Users/alex/Developer/balatro4j --out "$out" --timeout 700
```

In `probe-report-real-project-errors-release.json`, select `stalls.events` with label `synced` and duration of at least 200 ms. Compare each interval `[atMs, atMs + ms]` with `stalls.busyEvents`, the frames in `stalls.syncStacks`, and `store.begin` / `store.end` in `stalls.cacheMarks`. Check individual step results as well as the evaluator exit code. An event that ends before `store.begin` narrows the search to work preceding cache storage. Only a stack captured during the long interval can tie it to a particular call path. The shorter publication samples alone do not justify changes to the cache or Explorer rows.

## Follow-up, 2026-12-03 (sampled trials 5-7)

Same Release audit binary (`df596c75f66bc937`), same command, balatro4j fixture. All three finished with 0 evaluator failures. The trust-sheet dismissal step returned `ok: false` in runs 5 and 6 (as in the earlier trials) but not in run 7, so that condition is not what separates a long stall from a short one.

| Directory under /private/tmp/ | Longest `synced` heartbeat | Cache store | Stacks inside a >=200 ms event |
|---|---|---|---|
| umbra-sync-followup.fUQ83y | 68 ms | 13.3 ms | none (no long event) |
| umbra-sync-followup.LFt3tj | 72 ms | 14.2 ms | none |
| umbra-sync-followup.bMICW6 | 71 ms | 14.1 ms | none |

Result: 0 of 7 sampled runs (trials 1-4 plus these three) produced a `synced` event of 200 ms or more. No stack was captured inside a long interval, so nothing here attributes the 305 ms stall to a call path. No cache or Explorer-row change is justified.

Correction to the earlier hypothesis that the reproduction ran against a cold daemon or cache: the probe sets a fresh `HOME`, `GRADLE_USER_HOME` and `TMPDIR` under a new temp root for every run, so every run, including the reproduction, starts with a new daemon and an empty model cache. Warm versus cold does not explain the difference.

What does differ: the reproduction ran the unsampled binary `066e53374bd673e5`, and the sampler binary has never produced the stall. The sampler could be perturbing it, or the stall could be rare or load-dependent. Candidate next steps, each needing a decision: (1) repeat the unsampled binary several times to see how often 305 ms occurs at all; (2) run the sampled binary in a loop while the machine is busy; (3) a longer passive Time Profiler capture.

The analysis script is `/private/tmp/claude-501/s/700557498399/scratchpad/attribute_sync.py` (takes report directories as arguments).
