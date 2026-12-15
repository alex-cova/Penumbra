# ACP v2 evaluation (P2.4)

Written 2026-12-15. Task: "Evaluate behind an opt-in switch with v1 compatibility fixtures. Leave v1 as the default" (`docs/ACP_HANDOFF.md`).

**Result.** Umbra can ask an agent for ACP v2 (Preview), per agent, with a switch that is off by default. v1 is untouched and still the default. Everything below the handshake was built against scripted agents and the two real `initialize` answers; **no real v2 session or prompt has been run** (see *Not verified*). Recommendation: keep v1 as the default, leave the switch for people who want to try it, and decide again when v2 is stable and a live turn has passed on Claude Code and Codex.

## What v2 is

[Preview](https://agentclientprotocol.com/announcements/acp-v2-preview) since 2026-11-20, "not frozen"; no stable date is given. The Rust and TypeScript SDKs have it behind an experimental flag, and Zed has it behind a flag. The spec pages are under `https://agentclientprotocol.com/protocol/v2/`.

| Area | v1 (what Umbra speaks) | v2 |
|---|---|---|
| Handshake | `protocolVersion: 1`, `clientInfo`, `clientCapabilities` | `protocolVersion: 2`, `info`, `capabilities`; the agent answers with the highest version at or below the request, or `-32022` with `{requested, supported}` |
| Prompt | `session/prompt` answers when the turn ends (`stopReason`) | answers `{messageId}` when the message is inserted; the turn ends on `state_update` `idle` (`stopReason`, `error`); `idempotencyKey`; never "busy" |
| Messages | append-only chunks | upserts by `messageId` (`user_message`, `agent_message`, `agent_thought`, `content` array) next to chunks |
| Tool calls | `tool_call`, then `tool_call_update` | `tool_call_update` only; the first one creates the call; `null` clears, omitted keeps; new `paused` and `cancelled`; `tool_call_content_chunk` |
| Diffs | `oldText` / `newText` | `changes` (`add`, `delete`, `modify`, `move`, `copy`) plus an optional git patch |
| Terminals | the client runs them (`terminal/*`) | removed; agent-owned display terminals (`terminal_update`, `terminal_output_chunk`, base64) |
| Files | `fs/read_text_file`, `fs/write_text_file` | removed (MCP servers instead) |
| Permission | `toolCall` and options | `title`, `description`, `subject` (`tool_call` or `command`), options; the agent cancels with `$/cancel_request` |
| Sessions | `session/load` replays, `session/resume` | `session/resume` with `replayFrom: {type: "start"}`, then `replay_complete`, then a `state_update` snapshot |
| Modes | `modes`, `session/set_mode` | removed; a config option of category `mode`; `configId` and `groupId`; typed `session/set_config_option` |
| Auth | `authenticate`, `id` | `auth/login`, `methodId`, `type` |
| Subagents | opt-in capability | always on |
| JSON-RPC | | no batches, no `null` ids |

## What Umbra did

`ACPClientSession(preferredProtocolVersion: 2)` wraps its transport in `ACPV2Translator` (`Packages/AgentKit/Sources/AgentKit/ACP/`). The session keeps speaking v1; the wrapper asks for protocol 2 and rewrites frames both ways (`ACPV2Updates` does the update conversion). This is a deviation from the plan, which had a second code path in `ACPClientSession`: its state is private to the file, and a wrapper keeps the v1 code untouched by construction (the default session never creates one). The cost is that v2 meaning is squeezed into v1's shapes, listed below.

- **Version by shape, not by number.** The mode is v2 only if the answer has `info` and `capabilities` and no `agentCapabilities`. Kiro answers `protocolVersion: 2` in the old shape; it is served as v1. An agent that answers 1 is served as v1 too, with a notice. A `-32022` fails the connection.
- **Turn.** `session/prompt` gets a fresh `idempotencyKey`; the acknowledgement is held, and the v1 response is built from `state_update`: `idle` ends the turn when it has a stop reason or follows a `running`/`requires_action` (a bare `idle` snapshot does not), `error` becomes a failed run, `-32800` on the prompt becomes `cancelled`. A turn that finishes before the acknowledgement still ends.
- **Updates.** Upserts become the new text only (a rewrite that is not an extension is dropped, since v1 cannot retract); first-seen tool calls become `tool_call`; `paused` is `in_progress`, `cancelled` is `failed`; content chunks accumulate; plans map to v1 plans; `config_option_update` also reports the mode change.
- **Diffs** are shown as the git patch text. **Agent-owned terminals** are shown as their output so far (last 64 KB) on the tool call that references them.
- **Sessions.** `session/load` is sent as `session/resume` with replay; `modes` are synthesized from the mode option; MCP servers get `type: "stdio"`; `authenticate` is sent as `auth/login`.
- **Refused.** `fs/*` and `terminal/*` from the agent get `-32601` (none is advertised); a JSON-RPC batch or a request with a `null` id from the agent gets `-32600`; `$/cancel_request` is dropped (Stop already answers pending cards).
- **Umbra.** Settings ▸ Agent ▸ Agents ▸ "Use ACP v2 (preview)" per agent (`IDEACPDefinition.useACPv2`, saved only when on). Toggling changes the session fingerprint, so the next message starts a new process (and a new session with the usual handoff). A chat says once what is different, or that the agent only offered v1. The Test button reports the version the agent really spoke.
- **Umbra as an agent (`UmbraACP`)** is unchanged: it answers 1 to a request for 2 (test: `theEndpointAnswersOneToAClientThatAsksForTwo`).

## What a v2 chat loses (accepted)

With v2 the agent edits files and runs commands itself. In Umbra that means: no unsaved-editor-text reads for the agent, no "files changed" card or Revert Run for its edits (diffs are patches, and nothing records originals), no Umbra-run commands in the jobs and commands drawer, and the permission request's `description` is not shown. Putting those back would need an Umbra MCP helper for files and commands; not built.

## Probe results (2026-12-15, free, `initialize` only)

| Agent | Answer |
|---|---|
| Claude Code (`claude-agent-acp` 0.109.1) | v2; `session.{prompt,mcp,options,fork,delete,title,status,systemPrompt,additionalDirectories}`, `auth.status`, `providers` |
| Codex (`codex-acp` 2.15.0) | v2; same shape, `quota`, two `authMethods` of `type: agent` |
| Kiro | says 2, answers in the v1 shape |
| Muse, Antigravity, GitHub Copilot, Grok Build | v1 |
| Gemini CLI, OpenCode, Cursor, Kimi Code, Qwen Code | not installed |

Fixtures of the two v2 answers: `Packages/AgentKit/Tests/AgentKitTests/Fixtures/ACP/v2-initialize-*.json`. Re-run: `UMBRA_LIVE_ACP_V2=1 swift test --package-path Umbra --filter ACPV2LiveProbeTests` (`UMBRA_ACP_V2_FIXTURE_DIR=<folder>` saves the answers).

## v1 compatibility fixtures

`ACPV1CompatibilityTests` and `Fixtures/ACP/v1-turn.jsonl`: a default session sends a v1 `initialize` (golden fields), only v1 methods and no `idempotencyKey`; it refuses an agent that answers 2; a recorded scripted v1 turn with a permission replays to the same events. The existing Python-mock chat tests (`IDEACPNativeProviderConversationTests` and the rest of `IDEACP*`) are the v1 chat regression and pass unchanged.

## Not verified

- **No live v2 session.** Nothing past `initialize` has been tried against a real v2 agent. Field names for `session/new`, `session/resume`, permission requests, `state_update` sequences and `config_option_update` come from the Preview pages as summarized by a fetch agent (some pages answered 404 or were truncated), not from wire captures. Specifically unconfirmed: the params of `auth/login`; whether plan items are called `entries` or `items`; what a real agent sends between `running` and `idle`.
- To check it, run one chat on Claude Code or Codex with the switch on. `session/new` alone is free but leaves an empty session in that provider's history; a prompt uses the account.

## Not built

`tool_call/cancel` and `terminal/cancel` buttons; the `background` list of `state_update` (a turn ends when foreground work does, background work is not shown); retrying a prompt with the same key after a reconnect (a disconnect ends the run as in v1); handling `$/cancel_request` for a card the user has not answered; `session/set_title`, `auth/status`; `session_message` display beyond what v1 had; steering and queued prompts; remote transports; reading `description` and non-`command` `subject`s on permissions.

## Open questions for the decision

1. When the spec is stable, should v2 become the default for agents that answer it? Not before a live turn passes on Claude Code and Codex.
2. Is a files-and-commands MCP helper worth building so Revert Run and the unsaved-buffer reads keep working on v2? That is the main loss for people who use these agents for edits.
3. Kiro-style agents (v2 number, v1 shape) are handled; others may be wrong in other ways. The chat notice says which version the agent answered, so a wrong claim is visible.
