# Umbra agent capabilities handoff

Updated 2026-12-14 against base `3e6c6f96` plus local changes. **P1.1 is done in AgentKit; start with P1.2.** P0 passed focused checks in the working tree. It has not been packaged or verified in the installed app.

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

Done; behavior is described in `Packages/AgentKit/Sources/AgentKit/ACP/CLAUDE.md` (Child sessions). Umbra does not pass `supportsSubagents` yet, so no provider sees the capability; P1.2 turns it on. Limitations to carry into P1.2:

- Verified against the scripted fake agent only. No live provider has been exercised.
- **Solve before turning the capability on: children can outlive the parent's turn, but their events travel on that turn's stream.** Once it ends, a child's messages and tool calls are dropped and a new permission request is answered `cancelled`; only status reaches `observeChildSessions`, so a child can show as running with nothing new. A card already open stays pending until its timeout, and Umbra removes card buttons at `.runEnded`. A child's `fs` and `terminal` requests still run with nothing on screen. This likely needs a child event stream that lasts as long as the connection.
- Stopping a child does not dismiss an open elicitation it raised.
- A child's `fs/write_text_file` after the parent's run ended is checkpointed under that last run.
- Child terminals are not in `stoppableTerminalCalls`; `stopChild` is the only way to kill them.

The original task, for reference:

Start in `Packages/AgentKit/Sources/AgentKit/ACP/{ACP.swift,ACPClientSession.swift}` and `Session/AgentEvent.swift`. The client currently filters updates whose session ID differs from the active parent. Keep isolation for unrelated sessions. Consult the [ACP v1 subagent specification](https://agentclientprotocol.com/protocol/v1/subagents) before changing negotiation.

1. Write a failing scripted transport test in `Packages/AgentKit/Tests/AgentKitTests/ACP/`. Announce two children, interleave updates with identical tool IDs, add a grandchild, and inject an unrelated session.
2. Decode child announcements and lifecycle changes. Track parentage per connection and key tool calls, terminals and pending permissions by owning session. Enable capability advertisement only when the host handles child events.
3. Route child messages, tools, permission decisions and file effects to their owner. Preserve exactly one parent run ending. Distinguish historical replay from live control. Clear pending requests on disconnect.
4. Verify child cancellation leaves its sibling and parent running, unsupported controls stay hidden, foreign traffic cannot trigger host actions, and providers without the capability retain existing behavior.

### [ ] P1.2 Show native and ACP children together

Extend `Umbra/Sources/Umbra/Agent/` in `IDEAgentConversation.swift`, `IDEAgentHistory.swift`, `Panel/IDEAgentActivityView.swift` and transcript rows. Reuse native `AgentSession.childInfos`. Show parent, task, status, elapsed time, last update, transcript, commands and attributed files. Keep provider-specific Cursor summaries distinct and avoid duplicate rows.

Verify nested navigation in both layouts, visible approval ownership, independent Stop, failed and cancelled children, and restored history without stale live buttons. Add cases to `IDEAgentSubagentTests` and inspector snapshots.

### [ ] P1.3 Manage background commands

Separate process lifetime from transcript cards. Track job ID, owning chat/turn, checkout, command, start/end, output tail and exit reason. Provide logs, copy, stop and explicit rerun for managed jobs. Label provider-only reports with available controls. Verify a long command survives switching chats, output stays bounded, and stopping one job leaves others running. On relaunch show unknown or interrupted state unless ownership can be re-established.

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
