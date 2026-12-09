# Roadmap (second pass)

Replaces [`../IMPLEMENTATION_ROADMAP.md`](../IMPLEMENTATION_ROADMAP.md).

| Phase | Work | Done when |
| --- | --- | --- |
| 0. Before anything else | SP-01. Do not use discard or stage on symlinks with this build | Both symlink probes pass |
| 1. Stabilise the WIP | SP-13 (one condition), SP-03, SP-04, SP-05, then commit the WIP in reviewable groups | Both suites green; probes for these pass |
| 2. Before pushing the branch for merge | SP-02, SP-06 (remove the skip) | No unconditional skip; publish probe passes |
| 3. Correctness and performance | SP-07, SP-08, SP-09, SP-12, SP-14, select-all latency | Gate passes HEAD against HEAD ten times |
| 4. Close integration gaps | SP-18, SP-15 | Settings reach the process; docs match |
| 5. Release readiness | SP-10, SP-11, live services (databases, GitHub, language servers), long-session memory | Recorded on a signed build |

## Workstreams that can run in parallel

| Stream | Findings | Files it owns | Conflict risk |
| --- | --- | --- | --- |
| Git and publish | SP-01, SP-02 | `Umbra/Sources/Umbra/Git`, `GitHub/Publish`, `Packages/GitIntelligence` | low |
| Debug and process | SP-03, SP-04 | `Debug/DAPDebugSession.swift`, `Packages/SubprocessKit` | low |
| Workspace | SP-05, SP-07, SP-09 | `Explorer/`, `IDEWorkspace*.swift` | **high**: one owner for `IDEWorkspace` |
| Tests and gates | SP-06, SP-08, SP-12, SP-13 | test targets, `Scripts/perf-*` | low |

If the path-identity type in `ARCHITECTURE_AUDIT.md` is adopted, land it with SP-01 and have SP-03 follow.
