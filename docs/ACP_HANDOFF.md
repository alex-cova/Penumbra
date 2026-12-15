# Umbra agent capabilities handoff

Updated 2026-12-14 against base `3e6c6f96` plus local changes. **P1.1, P1.2 and P1.3 are done; start with P1.4.** P0 passed focused checks in the working tree. It has not been packaged or verified in the installed app.

## Before switching machines or branches

Run `git status --short`. The base commit alone lacks P0. Carry the source and tests together, including the new untracked `Umbra/Sources/Umbra/Agent/Panel/IDEAgentActivityView.swift`. A plain `git diff` omits untracked files. Preserve the existing Grok catalog, registry, tests and documentation edits when separating changes. The [provider guide](ACP_AGENTS.md) describes setup.

## P0 baseline to preserve

| Area | Current behavior | Remaining boundary |
| --- | --- | --- |
| Commands | Command text from arguments, late updates and linked terminals. Live bounded host terminal output, elapsed time, working directory and final status when available. | An external provider can omit arguments, output or control handles. Never manufacture an execution result from an ID. |
| Changes | Docked and AI mode, This chat and This turn, selected checkout diffs, checkpoint evidence, verified provider edits, observed changes and rename indicators. | External scans have count, size and text limits. Manual edits can overlap. Keep incomplete coverage visible and uncertain shared changes review-only. |
| Activity | Project-window runs and recent receipts, commands, native children, schedule entries, navigation and targeted Stop where supported. | No general detached process manager. Native child summaries and Cursor task rows do not establish standard ACP child support. |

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

### [ ] P1.4 Delegate work explicitly

Add a user action to assign a task, provider/model, read-only or write scope and concurrency limit. Start with read-only parallel research. Give each writing worker an isolated worktree and record its starting revision. Surface creation failures without falling back to shared writes. Verify two workers editing the same path leave the original checkout untouched and return separate results.

### [ ] P1.5 Review and integrate worker changes

Build on `AIMode/IDEAIChangedFiles.swift`, `AIMode/IDEAIChangesTab.swift` and `IDEAgentBridge.swift`. Show worker and branch, base-to-head and uncommitted diffs, per-file or hunk review, conflicts and explicit apply or discard. Check for local edits immediately before applying. Verify overlapping edits, renames, deletions, dirty destinations and worktree cleanup without losing unmerged changes.

### [ ] P1.6 Close provider and session gaps

Inventory list/load/resume/fork, model and mode selection, configuration, authentication, cancellation and reconnect per provider. Distinguish advertised, exercised and unavailable features. Test replay without duplicate tools or permission prompts. Add regression fixtures for late command metadata, terminal release and child traffic. Separately check whether the outbound `ACPAgentEndpoint` can expose native children to capable clients.

## P2 follow-up

- Persist run and schedule receipts across restarts. Reattach only to verified managed jobs. Test crash recovery and missed schedules.
- Verify packaged headless executables, signing and clean-install invocation. Source-built `UmbraACP` passed a smoke check. The inspected 1.7.5 installation lacked the headless binaries.
- Extend MCP OAuth, resources and prompts with explicit access controls and cancellation tests.
- Evaluate ACP v2 behind an opt-in switch with v1 compatibility fixtures.

## Verification

The last focused P0 run passed 67 AgentKit tests and 119 Umbra tests (118 XCTest plus one Swift Testing test). This was not a full-suite result. The adapter manager test now takes its expected count from the catalog.

Suggested local regression commands from the repository root

```sh
swift test --package-path Packages/AgentKit --filter ACP
swift test --package-path Umbra --filter 'IDEACP|IDEAgentSubagent|IDEAIInspector|IDEAgentChangesPill|IDEAIModeSnapshot'
git diff --check
```

For a UI pass, use a disposable checkout with a pre-existing edit. Run a command, edit and rename a file, inspect both Changes scopes, switch chats, then reopen history. Confirm command text, status, diff root and provenance survive. Repeat with two chats sharing a checkout and check that ambiguous changes cannot be reverted. Keep live provider tests opt-in.
