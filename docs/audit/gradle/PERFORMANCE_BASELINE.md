# Gradle logging performance

Apple M5 Max (18 cores, 64 GB RAM), macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Apple Swift 6.4.2. The benchmark compiles the original splitter and console from commit `763fc47e` with `swiftc -O`. Both modes use the current subprocess pump. The optimized component harness ran a fresh subprocess for each sample. It generated fixed 256-byte ASCII lines through a real pipe. The baseline retained the raw bytes, decoded string and 10,000-line console. The streaming test used the production pipe sink, disk store and splitter, then streamed and verified a raw export. `/usr/bin/time -l` recorded process peak RSS. Ingestion time excludes export and verification.

| Input | Baseline peak RSS | Streaming peak RSS | Baseline ingestion | Streaming ingestion | Streaming verification |
| ---: | ---: | ---: | ---: | ---: | --- |
| Idle / zero bytes | 6.23 MiB | 9.09 MiB | 0.003 s | 0.004 s | Empty |
| 1 MiB | 10.86 MiB | 10.41 MiB | 0.010 s | 0.009 s | All bytes |
| 10 MiB | 33.00 MiB | 10.45 MiB | 0.196 s | 0.030 s | All bytes |
| 100 MiB | 213.41 MiB | 10.53 MiB | 2.359 s | 0.248 s | All bytes |
| 500 MiB | — | 10.75 MiB | — | 1.201 s | All bytes |
| 1 GiB | — | 10.56 MiB | — | 2.415 s | All bytes |

The component added about 1.5 MiB over its idle peak and ingested the 100 MiB and 1 GiB inputs at approximately 423 and 445 MB/s. The first streaming measurement exposed a Foundation autorelease lifetime issue during export and verification. At 1 GiB that run peaked near 2.02 GiB. Per-block autorelease pools corrected that growth.

To repeat the component comparison, run `python3 Scripts/gradle-log-benchmark.py`. The benchmark requires access to macOS resource counters for RSS reporting.

The supplied plan's earlier component run recorded 5.8 MiB at idle, 41.3 MiB with 10 MiB input and 221.3 MiB with 100 MiB input. That is a separate baseline. The values above reflect a re-run with explicitly generated 256-byte lines.

This benchmark excludes Gradle daemon and JVM worker memory, build-diagnostic CPU, renderer allocations, reconciliation and main-thread work. The real Gradle fixtures use Corretto 17.0.18.9.1 with Gradle 7.6.4 and Oracle JDK 21.0.11 with Gradle 8.14.5 and 9.9.2. Separate release app, daemon and worker footprints, steady-state allocations, P95 event visibility, P95 main-thread update cost and frame times remain unmeasured.

The December 6 component rerun included the display checkpoint index and again verified byte-identical exports from 1 MiB through 1 GiB. Peak RSS was 10.55 MiB at 100 MiB and 11.41 MiB at 1 GiB. The measurements ran alongside a Release build, so their elapsed times are not directly comparable with the earlier run.

## Full-app run matrix (Release, real wrapper fixture)

Measured by `IDEGradleFullAppPerfTests` (a real `IDEWorkspace`, Gradle 9.4.1 wrapper, JDK 21, the offline fixture's `:alpha:test --tests fixture.SameTest.pass`, one first run and four reruns through `retryGradleTests`). These are full-app numbers and are **not comparable** with the hosted 1,200-result fixture tables above.

Command:

```sh
UMBRA_GRADLE_PERF_REPORT=<out.json> PENUMBRA_GRADLE_WRAPPER_FIXTURE=<fixture> PENUMBRA_GRADLE_FIXTURE_JDK=<jdk> \
  swift test -c release -Xswiftc -enable-testing --package-path Umbra --filter IDEGradleFullAppPerfTests
```

| Run | Launch → first row (s) | Launch → settled (s) | Max main-actor stall (ms, 5 ms heartbeat) | Collapse+expand (ms) | Peak RSS MiB by role |
| --- | --- | --- | --- | --- | --- |
| first | 3.46 | 3.99 | 51.9 | 66.8 | daemon 482, umbra 1192, worker 70 |
| rerun | 0.735 | 0.747 | 7.7 | 67.6 | daemon 480, umbra 1192, worker 68 |
| rerun | 0.730 | 0.741 | 8.1 | 66.5 | daemon 480, umbra 1192, worker 72 |
| rerun | 0.726 | 0.726 | 7.7 | 68.2 | daemon 480, umbra 1192, worker 76 |
| rerun | n/a (settled before a row was sampled) | 0.754 | 7.9 | n/a | daemon 482, umbra 1192, worker 68 |

Limits, stated plainly:

- "umbra" is the whole XCTest host process (the app code plus the test runner), so its RSS is an upper bound for the app. The Gradle client was never seen as a separate process under this fixture (roles are matched on `GradleWrapperMain` / `gradle-launcher`), so no client number is claimed.
- The fixture is one test, so this measures latency and stalls, not per-result cost at scale; that is still the hosted 1,200-result table.
- Frame timing (Animation Hitches) and Instruments allocations were not captured for the full app. The 5 ms main-actor heartbeat is the proxy; the hosted Release Instruments trace remains the only hang evidence.
- **No before column.** `763fc47e` predates the native runner (no event stream, no `GradleTestSession`), so this test cannot compile there and the same events cannot be observed. A matching before/after of the full app is not available; only the component benchmark (`Scripts/gradle-log-benchmark.py`) has a baseline.
