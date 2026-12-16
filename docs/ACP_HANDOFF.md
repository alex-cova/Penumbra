# Umbra agent capabilities handoff

**P2 is complete (P2.4 is the last item).** Commit `b3c01c8a` contains P1.4 and P1.5. P1.6 is committed as `adf42a6f`. See the [provider inventory](ACP_AGENTS.md#provider-and-reconnect-checks-2026-12-14) for live results and remaining gaps.

## P0 baseline to preserve

| Area | Current behavior | Remaining boundary |
| --- | --- | --- |
| Commands | Command text from arguments, late updates and linked terminals. Live bounded host terminal output, elapsed time, working directory and final status when available. | An external provider can omit arguments, output or control handles. Never manufacture an execution result from an ID. |
| Changes | Docked and AI mode, This chat and This turn, selected checkout diffs, checkpoint evidence, verified provider edits, observed changes and rename indicators. | External scans have count, size and text limits. Manual edits can overlap. Keep incomplete coverage visible and uncertain shared changes review-only. |
| Activity | Project-window runs and recent receipts, commands, native children, schedule entries, navigation and targeted Stop where supported. | See P1.1–P1.3 for subsequent child and job support. |

## P1 delivery order

Each item can ship separately. Check it off after its acceptance checks pass and record any provider limitations here.

### [x] P1.1 Route standard ACP children in AgentKit

Done; behavior is described in `Packages/AgentKit/Sources/AgentKit/ACP/CLAUDE.md` (Child sessions).

The original task, for reference:

Start in `Packages/AgentKit/Sources/AgentKit/ACP/{ACP.swift,ACPClientSession.swift}` and `Session/AgentEvent.swift`. The client currently filters updates whose session ID differs from the active parent. Keep isolation for unrelated sessions. Consult the [ACP v1 subagent specification](https://agentclientprotocol.com/protocol/v1/subagents) before changing negotiation.

1. Write a failing scripted transport test in `Packages/AgentKit/Tests/AgentKitTests/ACP/`. Announce two children, interleave updates with identical tool IDs, add a grandchild, and inject an unrelated session.
2. Decode child announcements and lifecycle changes. Track parentage per connection and key tool calls, terminals and pending permissions by owning session. Enable capability advertisement only when the host handles child events.
3. Route child messages, tools, permission decisions and file effects to their owner. Preserve exactly one parent run ending. Distinguish historical replay from live control. Clear pending requests on disconnect.
4. Verify child cancellation leaves its sibling and parent running, unsupported controls stay hidden, foreign traffic cannot trigger host actions, and providers without the capability retain existing behavior.

### [x] P1.2 Show native and ACP children together

Done; behavior is described in `Umbra/Sources/Umbra/Agent/CLAUDE.md` (helper agents). Umbra now advertises `subagents` to every external agent. Limitations:

- Verified against scripted fake agents only. **No live provider has been exercised, and the app has not been run by hand**; the views were checked as offscreen snapshots.
- A child's `elicitation/create` still lands on the chat's transcript rather than the child's, and stopping the child does not dismiss it.
- A child's `fs/write_text_file` after the parent's run ended is checkpointed under that last run and adds no "files changed" card; the child's page lists the file.
- A child that outlived the turn and does not advertise `capabilities.cancel` can only be ended by restarting the agent or closing the chat.
- A child's commands have no per-command Stop; stopping the child kills its terminals. Activity lists child commands on the child's page only.
- A forked chat does not carry the helper agents of the original.

### [x] P1.3 Manage background commands

Separate process lifetime from transcript cards. Track job ID, owning chat/turn, checkout, command, start/end, output tail and exit reason. Provide logs, copy, stop and explicit rerun for managed jobs. Label provider-only reports with available controls. Verify a long command survives switching chats, output stays bounded, and stopping one job leaves others running. On relaunch show unknown or interrupted state unless ownership can be re-established.

Done. `IDEAgentJobs` (`Umbra/Sources/Umbra/Agent/IDEAgentJobs.swift`) records every command Umbra starts for a chat; see *Agent: jobs* in `Agent/CLAUDE.md`.

Limits:

- Checked with scripted agents and local commands, not a live provider, and the app was not run by hand.
- Umbra does not reattach after a restart. A job saved as running reads as unknown, and its process may have survived a crash.
- Gradle and Maven runs are not jobs; stop them in their tool windows. Commands an agent only reports have no controls.
- A job that needed added variables or a sandbox profile cannot be run again after a restart.
- Only `!command &` and Run Again run without a time limit, and their output is not sent to the agent. `!command` stops after 5 minutes, `run_command` after 10 at most, ACP terminals after an hour; an agent cannot start an unlimited command.
- Quitting sends a running command SIGTERM; one that ignores it survives.
- The chat's Stop during a reply still ends ACP terminals that earlier replies left running.

### [x] P1.4 Delegate work explicitly

Use **Delegate Tasks** (two people in the agent header) in docked or AI Code mode. Add a task per worker, choose a native model and select Read only or Edit in worktree. Set the simultaneous run limit from one to four. Each worker opens a separate chat. Open a result or stop a worker from the sheet, or cancel the waiting queue.

- `IDEAgentWorkers` runs one batch per project window. Writers share the first writer’s starting commit, even if HEAD moves. Each gets a separate Git worktree and branch. Checkout errors appear in the sheet and the originating chat. The task never falls back to the main tree.
- `IDEAgentConversation` limits workers to read, list, glob and grep, with edit, write and patch for writers. No shell, hooks, MCP or child tools. The prompt is standalone. External ACP processes control their own tools, so they are excluded from this picker.
- `IDEAgentWorkspace` routes worktree mutations through the checkout’s disk workspace. Editor mutation callbacks interpret relative paths against the main project and are reserved for that project.
- Review uses the chat’s saved `delegation` (batch ID, parent conversation ID, branch and revision) and `rootOverride`. Results persist with normal chat history. The queue and latest batch overview are window-local.

### [x] P1.5 Review and integrate worker changes

Open **Review** in the writer's Changes tab or Delegate Tasks sheet when the worker and its jobs have stopped. The sheet shows the branch and starting and current commit IDs. Review operates per file, including both paths of a Git-detected rename.

- **Combined** compares the worker checkout against the saved base. Apply File to Project writes the selected patch without staging it. The worker stays intact. A changed project path, staged edit, unsaved buffer or stale worker preview blocks integration. Resolve conflicts manually and refresh.
- **Base to HEAD** shows committed changes for inspection.
- **Uncommitted** compares the checkout with worker HEAD. Discard Worker Edit reverses the reviewed patch in the worker after confirmation. Unstage affected files first. Discarding a new file deletes it.
- **Remove Clean Worktree** requires a registered checkout on the expected branch, no unsaved, ignored, tracked or untracked changes and a worker HEAD already merged into the project. The transcript is archived. Applying a patch does not merge commits or clean the worker.
- `IDEAgentWorkerReview.swift` uses Git through the host runner and a temporary index to include new files. The UI is in `Panel/IDEAgentWorkerReview*.swift`. Large patches (over 1 MB), binary changes, symlinks and submodules should be handled in Git. There is no automatic merge or hunk picker.

### [x] P1.6 Audit providers and close session gaps

- AgentKit checks advertised session operations and supports opaque list cursors. Umbra prefers load and reconnects with resume for resume-only agents. Both restore paths send the workspace and MCP servers and accept omitted response IDs.
- The endpoint now replays saved text and tool records on load and skips history on resume. Client replay suppresses historical tool effects and permission prompts. Recording order and adapter verification during reinstall were fixed.
- Live diagnostics created and listed empty sessions with seven providers. Kiro, Muse, Antigravity and Grok restored them. Claude Code, Codex and Copilot failed empty-session restoration. Test sessions with messages separately before attributing a general reconnect failure. Five other presets could not be launched on this Mac.
- Outbound child support was assessed with a native Explore tool and an opted-in client. The result stays on the parent. A future implementation needs stable session identity, owner-aware requests and lifecycle events. The shipped headless factory has no delegation tools. Remote fork and a remote session browser also remain outside this milestone.

## P2 follow-up

### [x] P2.1 Recover run and schedule history

- Chat snapshots keep the eight most recent runs, with stable links to user messages. A pending receipt records “Interrupted” at the last checkpoint. A normal ending replaces it under the same ID. Activity reflects chats that have been loaded.
- Shell-only chats can save jobs without inventing model history. Job transitions during a model turn update the jobs in the last safe snapshot. A restored job with no ending is “Unknown”. Only the owning process has a verified cancellation handle. There is no service for cross-process reattachment. Never infer ownership from a PID or command.
- Scheduled chats and the project log share a run ID. An unfinished record is reconciled with its matching chat receipt on the next tick, or marked interrupted if none exists. An active owner in another window of this process keeps the run live. Missed schedules are offered once as drafts. The log and schedule files remain separate best-effort writes.
- Tests simulate interruption, a lost schedule ending, a second open window, a failed ACP startup, a shell-only chat, and a missed schedule across controller recreation. These use temporary stores.

### [x] P2.2 Package and probe headless executables

- `Scripts/build-app.sh` builds, installs and signs `UmbraACP`, `umbra-agent` and `umbra-conversation-mcp` under `Contents/MacOS`. The earlier inspected 1.7.5 installation lacked the first two. The local installation is unchanged.
- Signed builds run `python3 Scripts/verify-umbra-headless.py /path/to/Umbra.app`. It checks signatures, CLI usage, and ACP and MCP initialization with an empty temporary home and a placeholder key. No model request is sent.
- Local verification used an ad hoc signed debug build and a separate extraction of its zip. Release CI must still check Developer ID signing, notarization and a fresh Mac install.

### [x] P2.3 Extend MCP

- Implemented [MCP cancellation](https://modelcontextprotocol.io/specification/2025-06-18/basic/utilities/cancellation) for in-flight client calls, excluding initialize. A late reply is ignored. Remote cancellation is best effort. An in-memory server test checks the exact request ID and reuse after cancellation.
- HTTP calls are abandoned as well as cancelled, timed-out calls send the reason, and Stop before or after approval is covered at session level, directly and through `tool_call`.
- Resources and prompts are bounded, untrusted and behind explicit access: the user names them (`@mcp:server:uri`, `/mcp__server__prompt`), and the model reads resources only for a server switched on in Settings, tied to that origin and configuration. Resource templates and subscriptions are not supported, the lists appear after the servers start, and neither is offered in ACP chats.
- OAuth is built (authorization code with PKCE, protected-resource and server metadata, dynamic registration, refresh, revocation). Sign-in is a click, goes through `ASWebAuthenticationSession`, and is kept in the Keychain per origin and address. Limits: only servers that allow dynamic registration and a private-scheme redirect (no loopback redirect, no client id typed by hand), and the headless tools cannot sign in. It has been tested against local fake servers only; a sign-in to a real provider has not been run.

### [x] P2.4 Evaluate ACP v2

- Evaluate behind an opt-in switch with v1 compatibility fixtures. Leave v1 as the default.

Done on 2026-12-15; record and recommendation: [ACP_V2_EVALUATION.md](ACP_V2_EVALUATION.md). v1 compatibility tests and a recorded v1 turn pin the default. A free probe (`UMBRA_LIVE_ACP_V2=1`) found Claude Code and Codex answering v2, Muse, Antigravity, Copilot and Grok answering v1, and Kiro echoing 2 in the v1 shape. A per-agent "Use ACP v2 (preview)" switch (off by default) makes `ACPClientSession(preferredProtocolVersion: 2)` wrap its transport in `ACPV2Translator`, which speaks v2 and falls back to plain v1. **Limits:** no live v2 session or prompt has been run (only `initialize` against real agents); a v2 chat loses Umbra's unsaved-buffer reads, Revert Run for the agent's edits and its commands drawer; `tool_call/cancel`, `terminal/cancel`, the `background` list and prompt retries are not built.

## Verification

P2.4 on 2026-12-15 passed the whole AgentKit suite (1,042 tests) and 408 focused Umbra tests. The app was built with `Scripts/build-app.sh` (debug, unsigned) and its helpers passed `verify-umbra-headless.py`. The v2 probe ran against the seven installed agents (`initialize` only; no session, sign-in or prompt). Real v2 chats were not run.

```sh
swift test --package-path Packages/AgentKit
swift test --package-path Umbra --filter 'IDEMCP|IDEAgentMCP|IDEAgentMention|IDEAgentCommands|IDEAgentControllerTests|IDEACP|IDEAgentComposer|IDEAgentCommandRun|IDEAgentSubagent|IDEAgentJobs|UmbraACPAgentParity'
UMBRA_LIVE_ACP_V2=1 swift test --package-path Umbra --filter ACPV2LiveProbeTests   # free, starts the installed agents
```

P2.3 on 2026-12-14 passed the whole AgentKit suite (986 tests) and 382 focused Umbra tests. The app was built with `Scripts/build-app.sh` and its helpers passed `verify-umbra-headless.py`. MCP servers and sign-in were exercised against local fake servers: no hosted server, real browser sign-in or manual app pass was run.

```sh
swift test --package-path Packages/AgentKit
swift test --package-path Umbra --filter 'IDEMCP|IDEAgentMCP|IDEAgentMention|IDEAgentCommands|IDEAgentControllerTests|IDEACP|IDEAgentComposer|IDEAgentCommandRun'
```

P2 on 2026-12-14 covered 147 AgentKit and 337 Umbra tests. Two Umbra filesystem cases failed inside the sandbox and passed separately with normal macOS access (`testUnsafePackageTreesAreDiscardedWithoutRunningAnything` and `testDirectorySizeAndFreeBytes`). The extracted app passed strict signature verification and the headless checks. After fixing a preferences warning specific to bundled helpers, the rebuilt helpers passed again in the extracted app after ad hoc signing. No paid model prompt, GUI pass or production release was performed.

```sh
swift test --package-path Packages/AgentKit --filter 'MCP|ACP'
swift test --package-path Umbra --filter 'IDEAgentSched|IDEAgentSessions|IDEAgentJobs|IDEAgentHistory|IDEAgentControllerTests|IDEAgentSubagent|IDEAIInspector|IDEACP'
```

P1.6 on 2026-12-14 passed 88 AgentKit and 248 Umbra tests. The Umbra adapter tests needed normal filesystem access. The recorded chat replay passed ten consecutive runs. See the inventory for the separate opt-in diagnostic. It sends no prompts and may create empty provider sessions.

```sh
swift test --package-path Packages/AgentKit --filter ACP
swift test --package-path Umbra --filter 'IDEACP|IDEAgentSubagentTests|IDEAgentJobsTests'
```

P1.5 exercised 88 focused XCTest cases. The Trash-dependent case below ran separately. `IDEAgentWorktreeStoreTests` uses real Git repositories for overlapping edits, staged and dirty paths, stale preview rejection, unsaved buffers, rename pairs, additions and deletions, preserving the index, and cleanup with ignored files or unmerged commits. Set `AI_MODE_PNG_DIR` to capture the offscreen review sheet as `worker-review.png`. No live provider or installed app was used.

P1.4 on 2026-12-14 covered 82 focused XCTest cases. 81 passed together. The remaining case, `IDEAgentEditingTests/testEditingCreatingAndRevertingAWholeRun`, passed separately with macOS Trash access outside the sandbox. The new tests exercised two same-path edits in real Git worktrees, dirty main checkout and buffer preservation, restored revision metadata, read-only tool lists, concurrent runs, pending cancellation and checkout failure. The worker sheet was inspected offscreen. The workspace logged a TextView constraint warning. No live model, manual app run or packaged build was tested.

```sh
swift test --package-path Umbra --filter 'IDEAgentWorktree|IDEAgentControllerTests|IDEAgentEditing|IDEAgentSubagent|IDEAgentJobs|IDEAIInspector|IDEAIModeSnapshotTests/testWorkerSheet|IDEAgentHistory'
```

The last focused P0 run passed 67 AgentKit tests and 119 Umbra tests (118 XCTest plus one Swift Testing test). This was not a full-suite result. The adapter manager test now takes its expected count from the catalog.

Suggested local regression commands from the repository root

```sh
swift test --package-path Packages/AgentKit --filter ACP
swift test --package-path Umbra --filter 'IDEACP|IDEAgentSubagent|IDEAIInspector|IDEAgentChangesPill|IDEAIModeSnapshot'
git diff --check
```

For a UI pass, use a disposable checkout with a pre-existing edit. Run a command, edit and rename a file, inspect both Changes scopes, switch chats, then reopen history. Confirm command text, status, diff root and provenance survive. Repeat with two chats sharing a checkout and check that ambiguous changes cannot be reverted. Keep live provider tests opt-in.
