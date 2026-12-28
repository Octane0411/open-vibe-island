# Hook System

OpenIsland receives lifecycle events from managed hook CLIs and runtime extensions. Codex, Claude-family agents, Gemini CLI, Antigravity, Grok Build, Kimi CLI, and ZCode invoke `OpenIslandHooks`; Pi and Oh My Pi load a TypeScript extension. Both paths forward typed payloads to the app over its Unix socket. Hook sources that support blocking can receive directives on stdout; Pi-family extensions are fire-and-forget.

## Architecture

```mermaid
flowchart LR
    Agent[Managed hook agent] -->|stdin JSON| Hooks[OpenIslandHooks CLI]
    Pi[Pi / Oh My Pi] --> Extension[open-island.ts]
    Hooks -->|Unix socket| Bridge[BridgeServer]
    Extension -->|Unix socket| Bridge
    Bridge -->|live events and current pending requests| Model[AppModel]
    Bridge -->|historical events wrapped as replayed| Model
    Model --> State[SessionState]
    Model --> UI
```
Blocking hook sources receive a `BridgeResponse` through `OpenIslandHooks` stdout. Pi-family extension events do not block the agent.

## Observer registration and output

Bridge events go only to clients registered as observers. Hook helpers receive
the bridge greeting and their own response. A caller may close its write half
while awaiting replies; queued output drains before closure and keeps its
original deadline. On first registration, an observer
receives session context and any pending blocking permission or question requests
before its registration acknowledgement. Catch-up goes only to that observer;
repeated registration on the same connection does not replay it. Pending hook
records retain their session context even if an app snapshot has not seen the
request yet, and resolving or disconnecting a hook removes it from catch-up.
Active pending records own the replayed request and its waiting phase. Snapshot
requests never replace those actions. Retained context preserves populated
metadata and resolved jump targets; snapshots fill missing context and supply
discovery-repaired targets without replacing retained fields with nil.

Only real session starts or supplied restoration context count as initialized;
an event without a baseline cannot suppress a later baseline or pending fallback.
Replay baselines remove obsolete blocking controls but retain their waiting
phase until queued cleanup applies the resolved summary and timestamps. Empty
receivers and receivers already holding the request receive the same cleanup.

Connections retain events between acceptance and their first command. Observer
registration delivers this backlog in order before its acknowledgement; command
helpers discard it without receiving broadcasts. Blocking requests are recovered
only while still pending. Each connection has an 8 MiB encoded-event backlog
limit, including the session baseline captured before each session's first queued
event. Baselines allow replay when the session started before connection.
Exceeding the limit closes the connection. Recovery is connection-scoped, not
durable history across disconnects or server restarts.
Registration request entries are indexed by session, request UUID, and action
kind. Installing a new pending request marks only its indexed entries; later
entries for that request are classified as they arrive. Unchanged pending state
does not rescan the backlog. Started-session membership is indexed as well, and
the retention budget includes request-index accounting.

Server output uses per-client FIFO queues and nonblocking readiness callbacks.
Enqueue and drain mutate stored queues in place. Consumed entries release their
data immediately; a head index avoids shifting frames on every write, with
occasional compaction after at least 256 consumed entries cover half the storage.
Each callback writes at most 64 KiB. A client is disconnected if unsent output
exceeds 8 MiB or its oldest frame reaches its one-second monotonic deadline.
Partial progress does not renew that deadline. Catch-up precedes registration
acknowledgement, and later live events follow it. A stalled observer cannot hold
the server queue while other helpers wait.

Command helpers use the remaining command timeout for each response read,
including time already spent writing. Receiving a greeting or an event does not
renew that timeout.
Command writes use nonblocking sockets and deadline-bounded readiness waits, so
a slowly draining peer cannot extend a write beyond the command budget.

## Session event ordering

The `sessionContextRestored` event supplies missing context. It is
not a lifecycle start: existing sessions keep their requests, phase, display timestamps,
attachment and liveness decisions. Absent sessions receive the retained baseline,
including runtime flags carried explicitly by the transport payload. Restoration
does not trigger process-alive marking, start notifications or Watch events.
Remote context restores remote-session identity while preserving the monitor's
attachment, process-alive, and missed-process decisions.
Replayed events do not trigger attachment or process-alive marking in app
monitoring. Accepted events still update session state, and live bridge events
retain their monitoring updates. Replayed starts preserve existing attachment,
process-alive values and polling counters. Replayed starts, activity, requests and
resolutions keep the maximum of the existing display timestamp and the event
timestamp, preserving list ordering without changing live delivery behavior.
A waiting request observed after the retained start keeps its controls, summary,
phase, and actionable timestamp even when it is a status placeholder that does
not advance lifecycle clocks.
A start strictly newer than the known
lifecycle and heartbeat signals reopens an ended lifecycle. For Pi/OMP, its original
timestamp becomes the heartbeat anchor so later live heartbeats can resume without
immediate expiry against the prior lifecycle. Duplicate or older starts preserve
the ended flag and heartbeat anchor. An absent session can recover its
presentation without claiming fresh process liveness. Heartbeat timestamps never
move backward; replayed heartbeats do not reset process counters or reconnect grace.
The app and its in-process bridge share this event schema. Command helpers keep
their existing request/response protocol.
Registration catch-up omits obsolete blocking controls. If cleanup resumed a
waiting session, replay carries that running transition so receivers that
connected before the request still apply the disconnect summary and timestamps.
Cleanup that left an already-completed session unchanged cannot reopen it during
replay. Existing receivers retain request-identity and lifecycle freshness checks.

Resolution events carry the UUID and issue time of the permission or question
they finish. Approvals and answers clear that action; denials complete it.
Cleanup after helper disconnect or terminal-side handling uses the same
correlation. A receiver holding a superseded older action also advances, while
a different newer action is protected. Request issue times remain separate from
activity clocks, which context restoration can advance. Pending hook context
supplies the resolution baseline when an app snapshot is missing or predates
the pending action. The server does not emit an uncorrelated cleanup event when
it cannot identify an action to clear.
An exact-ID resolution also retires matching island controls when its lifecycle
transition is stale. The waiting presentation falls back to the phase established
by the newest stored activity/completion clocks. The stale event cannot replace
the summary, display time, lifecycle clocks, or an unrelated request. App surfaces
and persistence reconcile this cleanup without treating it as fresh activity.

Approving or denying permission and answering a question keep the request until
the bridge emits its resolution. This preserves request identity in app snapshots,
including permissions without a retained helper, and leaves the action available
if sending fails. Notification cards stay open until a send succeeds and show a
localized error beside the actions when sending fails. Retrying clears the error;
resolution or request replacement removes it. Feedback belongs to a particular
request and send attempt, so a late result cannot alter a newer card or retry.
Correlated denials close the pending action without presenting a second Mac
completion notification or playing its notification sound.
This also closes the matching notification when the resolution arrives before
the send returns; a replacement request retains its own surface.
The Mac records permission/question UUIDs only when their notification is
presented. Reconnect replay restores the request without repeating its alert or
sound. Suppressed or cancelled presentations do not enter that history, and a
replacement UUID remains eligible. This history lasts for the app instance.
Approval and answer commands carry the UUID of the request displayed on the
island or Watch. The bridge compares it with the retained helper's request, or
with current state when no helper exists, before resolving anything. Missing IDs,
wrong action kinds, duplicate resolutions, and IDs from replaced cards are
acknowledged without changing state or sending a directive. Legacy commands
without IDs still decode but cannot resolve actions. While the same Mac relay
instance remains active, it keeps request IDs for repeated submissions until
bridge resolution. Disabling Watch notifications discards that relay and its
pending IDs. After re-enabling, an older Watch action can be dropped as unknown;
the request can still be resolved on the Mac island. The Watch
removes its card when sending an action; a failed iPhone-to-Mac post is logged
without retrying, so this does not guarantee end-to-end Watch retries.
When no helper owns a permission, the bridge publishes correlated
cleanup instead of claiming to deliver an approval or denial to the agent.
Codex app-server waiting flags preserve existing
requests. Repeated waiting flags keep a status placeholder's identity; a changed
waiting kind resolves and replaces it. Resumed status or a new turn can clear
placeholders, but those signals cannot clear a hook-owned request.
Placeholder provenance travels with the request. A fresh hook resolution can
clear a placeholder even if the app missed the original hook request, while
the usual lifecycle checks still reject resolutions from an earlier turn.
Creating or replacing a status placeholder does not advance the activity clock.
It can accept earlier-produced cleanup when the request is known to follow the
previous completion. If issue and completion clocks tie and a waiting placeholder
arrived later, cleanup for a different UUID preserves that hint until its own
resolution or fresh status ends the wait. Explicit new-turn boundaries are
retained even when the hook omits a turn ID.
Cleaning it up preserves the newer display timestamp and records the hook's
actual activity time. Snapshot encoding preserves explicitly absent lifecycle
clocks instead of reconstructing them from placeholder display dates.
Older payloads without the placeholder marker retain normal request protection.

Sessions and the Codex, Claude, OpenCode, Cursor and Pi registry records persist
separate activity and completion timestamps as numeric epoch seconds. This
preserves subsecond ordering even when a registry uses ISO display dates. Old
records without lifecycle clocks still decode using their display timestamp.
Metadata updates do not advance these lifecycle clocks. Restoration can advance the known
activity time without replacing the displayed phase, allowing a missed turn's
completion to notify an app that still displays the previous completed turn.
Historical events are explicitly wrapped as `replayed`; their requests, metadata and jump
targets cannot replace newer lifecycle state. Current pending requests use
unwrapped events and remain authoritative. Live metadata and jump-target updates
follow delivery order without a lifecycle freshness gate. Hook and transcript
timestamps describe production, while Codex app-server status timestamps describe
receipt, so comparing them can discard an undelivered reply or navigation repair.
These content updates preserve phase, pending controls, activity and completion
clocks, and never move the display timestamp backward or emit another completion.
Historical replay retains lifecycle freshness checks regardless of metadata source.
Codex metadata also retains its own update clock across persistence. An older or equal-time
replayed preview cannot overwrite a newer live value or explicit clear, even if
no lifecycle event occurred between the metadata updates.

The Watch relay tracks completion delivery in memory for the lifetime of that
relay instance, separately from the app's displayed phase. Turning notifications
off and on replaces the relay and resets its history, even within one app run.
Its delivery history is not persisted: restarting the Mac app
can notify again for a restored completed turn. This existing restart limitation
requires durable delivery tracking, which is outside the session-ordering change.
A local denial or app-server completion cannot suppress the first Watch
completion. A delayed completion for the current turn may notify without
replacing newer local state; earlier turns and dismissed sessions are excluded.
Accepted resolution events retire the session's Watch requests, including older
requests superseded by the accepted state transition.
An action denial is request cleanup, so it neither sends a turn-completion notice
nor records completion history; the subsequent final reply still notifies once.
When lifecycle freshness rejects a correlated resolution, the relay still retires
that exact request UUID. Other pending Watch requests and newer app state remain
intact. A rejected action completion does not become a late notification for the
current turn. Duplicate cleanup does not emit another resolution.

Permission and question UUIDs are delivered once per relay instance. Delivery
admission runs on the HTTP endpoint's serial queue after checking for connected
SSE clients, immediately before dispatch. The relay records request and completion
history there, so attempts with no client do not suppress a later repeated event.
This records dispatch to an existing connection, not receipt on the iPhone or
Watch. The endpoint does not buffer events or automatically replay them when a
client connects; a later source event can trigger another attempt.

Codex status observations retain their receipt timestamps for presentation, but
completion delivery uses separate production-time evidence. Active/idle status
does not advance that evidence. Explicit turn-start and turn-completed signals
retain the Codex turn ID, which is also carried by hook and rollout events.
A matching late completion may notify once without replacing newer local state;
a different known turn is rejected. When no turn ID is available, the relay needs
a production-time activity anchor and rejects completions older than it. A newly
identified turn starts without such an anchor rather than borrowing one from the
previous turn. Session snapshots and registries preserve this distinction.
They also retain the identified turn's observed start time independently of newer
activity. A permission or question received before its turn boundary cannot
prevent the accepted boundary from recording the turn ID. Production-evidence
updates keep activity monotonic. An accepted status identifying a different turn
resets its production activity anchor to nil; the Watch cannot borrow the prior
turn's activity to validate an unidentified late completion.
Rejected boundaries retain the activity freshness check, so
an older boundary cannot assign its ID to newer unidentified activity.
An identified completion also retains its own timestamp separately from later
status receipt times. After reconnect, a folded rollout boundary may advance the
turn identity without changing presentation when its original start is strictly
newer than activity attributed to the previous turn, its start, and its completion.
Permissions, questions, and other unidentified activity advance the overall
activity clock without being assigned to the previous completed turn. The folded
snapshot must reach at least that overall activity time before it can establish
the next turn. This retains a later request's activity without allowing a snapshot
that predates newer work to replace its identity. A new unidentified turn still
requires the original boundary freshness check.
Late activity and completion explicitly naming the current turn can strengthen
that turn's ordering evidence without changing presentation or reducing overall
activity. Later unidentified requests must not hide those known-turn facts.
Older or equal boundaries and historical replays cannot use this exception.
Snapshots and registries preserve attributed activity separately, including known
absence. Legacy records conservatively treat their activity as attributed when
they contain a turn ID. Rollout discovery retains observed start and completion
times so this ordering also works for sessions first found on disk.

When the previous Watch completion had no ID, a matching observed start still
requires a completion newer than that delivery. A delayed receipt-timed start
cannot justify sending an older or equal completion again. Only two known,
different turn IDs can bypass completion timestamp ordering. An ID learned only
from a repeated completion does not count as a new boundary.
An unidentified completion does not inherit a retained turn ID when newer
unattributed production activity exists. That activity can establish the next
delivery; explicit matching turn IDs and repeated unidentified completions still
deduplicate.

On app-server attachment, the coordinator reads the latest turn summary and
restores its identity for existing sessions without replacing their controls or
inventing a production timestamp. Startup notifications wait until this identity
sync finishes, then apply in arrival order with their original receipt times.
Buffering for known sessions has one five-second monotonic deadline across the
synchronization. Expiry releases those observations through normal admission and
invalidates late identity results. Optional reads and their legacy fallback share
that deadline. Observations for sessions not yet created remain grouped by thread
until listing supplies their snapshots. Those snapshots retain the synchronization
start time, so later waiting and completion observations can still apply. Listing
completion discards observations for absent or ephemeral threads. Startup queues
share a 1,024-event limit; overflow closes the connection and schedules the normal
bounded retry instead of continuing from a partially discarded observation stream.
Queued destructive observations retain the request UUID seen on arrival and
cannot clear a different hook request installed while they waited, even when
that request carries an earlier issue timestamp.
Identity restoration leaves lifecycle clocks unchanged, so an older queued
completion cannot clear a newer hook request. Disconnecting discards that queue,
and callbacks from an older connection cannot update a replacement connection.
The read compares the completion evidence, lifecycle clocks, phase, and action
identity captured before awaiting its result. Intervening unidentified activity
also invalidates it, including sessions with no completion evidence yet. Attachment-only
identity is distinguished from an observed completed turn; the next real rollout
boundary can reopen the session without inventing an attachment-time activity.
Creating the first evidence record preserves existing unattributed activity;
an existing evidence record with explicit unknown activity keeps that distinction.
Discovery retains anonymous start and completion timestamps without inventing
a turn ID, including through registry persistence.
An observed same-ID start supplies its missing start time without erasing
production activity. An untagged idle status consumes the attachment-only marker;
it cannot make a completed turn appear unobserved again.
Optional per-thread timeouts, RPC errors and malformed summaries do not close
the established connection or discard other threads' queued notifications.
Connection-level failures apply buffered events through normal admission before
closing that client. While Codex remains open, maintenance ticks retry after a
five-second monotonic cooldown, with at most one connection attempt active.
Explicit disconnect invalidates in-flight reads, drops its queue, and clears the cooldown.
Status observations older than activity, completion or the current action
cannot create or resolve a placeholder after synchronization. Accepted placeholders preserve
the newer display timestamp without changing delayed hook-request admission.
The read requests one turn through `thread/turns/list`; older servers use
`thread/read` with turns included as a compatibility fallback.

When one rollout poll contains a complete new turn, its events include
a running boundary before the completion. The app compares that boundary with
the receiver's completed turn, since the watcher can lag behind it. A genuinely
different turn may reopen the session. Running snapshots from the same completed turn
remain suppressed, and repeated completions remain deduplicated. The boundary
carries its original start time separately from the final snapshot timestamp,
so an initial poll of an already notified turn cannot invent newer activity.
Anonymous task starts and user messages after completion retain their boundary
even when the previous completion and next start arrive in the same poll.
Completion, abort, and terminal-failure records retain their production timestamp
separately from display time for discovery, turn evidence, and Watch delivery
cutoffs. Trailing records may advance display time but cannot make the next turn's
production activity appear older than the previous delivery.
If tail loading finds a turn ID without its start, the watcher searches backward
for the matching start record. It reads at most 4 MiB per poll in 64 KiB chunks
and retains at most 1 MiB of a split line. Searches continue on later polls even
when the file stops growing. Partial trailing records and oversized lines are
skipped. An unchanged snapshot emits no events. A failed backward read retains
its search cursor for retry and does not discard successfully parsed forward
events. A different or unidentified start stops recovery rather than supplying
another turn's time. Discovering the missing start emits the boundary and current
completion again so consumers can reconsider previously rejected delivery.
Normal turn checks and Watch deduplication still apply. Truncation or a changed
turn discards an obsolete search. A genuinely missing or invalid start is not
invented.
A different completion ID can still advance a completed Codex session when its
explicit production completion is strictly newer than the retained turn's evidence and
no newer turn or request is active. This recovers a missing boundary without
inventing a start time. Completion payloads also carry any known start, so a
rejected boundary cannot use the missing-boundary exception. Older production completions remain rejected; a delayed
receipt-time idle does not move the display backward or suppress the new notice.

```mermaid
flowchart LR
    Status[Codex status receipt] --> Display[Lifecycle presentation]
    Start[Identified turn boundary] --> Evidence[Completion evidence]
    Attach[Latest turn read during attachment] --> Evidence
    Produced[Hook and rollout activity] --> Evidence
    Completion[Late completion] --> Match{Current turn or production anchor?}
    Evidence --> Match
    Match -->|matches| Once[Deduplicate Watch delivery]
    Match -->|older or unknown| Ignore[Keep current state]
```

**Fail-open principle**: if the bridge is unavailable, managed hook processes exit without writing to stdout and Pi-family extensions ignore socket errors, so the agent continues running unchanged.

## Skip Hooks For Delegated Control

Set `OPEN_ISLAND_SKIP_HOOKS=1` on a child agent process when another local controller intentionally owns permission handling for that run. The hook CLI exits immediately without reading or forwarding the payload, so the agent continues without Open Island UI intervention.

`VIBE_ISLAND_SKIP=1` is also recognized as a legacy compatibility alias.

This is meant for per-process launches. Do not set it globally unless you want Open Island hooks disabled for every agent started from that environment.

**Entry point**: [`Sources/OpenIslandHooks/main.swift`](../Sources/OpenIslandHooks/main.swift)

---

## Codex Hooks (`--source codex`)

**Payload type**: `CodexHookPayload`
**Source**: [`Sources/OpenIslandCore/CodexHooks.swift`](../Sources/OpenIslandCore/CodexHooks.swift)

### Events

| `hook_event_name` | When it fires | Notable fields |
|---|---|---|
| `SessionStart` | Session starts or resumes (`source: "resume"` on resume) | `prompt`, `source` |
| `PreToolUse` | Before a shell command executes | `tool_name`, `tool_input.command`, `turn_id`, `tool_use_id` |
| `PermissionRequest` | Codex requests permission for a tool/action | `tool_name`, `tool_input`, `turn_id` |
| `PostToolUse` | After a shell command completes | `tool_name`, `tool_input`, `tool_response`, `turn_id` |
| `UserPromptSubmit` | User submits a new prompt | `prompt` |
| `Stop` | A turn completes | `last_assistant_message`, `stop_hook_active` |

### Default managed installation

The managed Codex hook installer (`CodexHookInstaller`) installs `SessionStart`, `UserPromptSubmit`, `PermissionRequest`, and `Stop` by default. This keeps the lifecycle hooks low-noise while still allowing OpenIsland to broker Codex's first-class approval requests. Per-command `PreToolUse` / `PostToolUse` hooks remain opt-in because they can add terminal log noise.

The installer chooses the Codex hook feature flag that the local Codex CLI advertises. Newer Codex builds use `[features].hooks = true`; older builds use the legacy `[features].codex_hooks = true`. Status checks recognize both keys, and managed installs migrate between them when the local Codex version changes.

After hooks are installed or changed, Codex may require a manual trust review before running them. Open `/hooks` inside Codex CLI and approve the expected Open Island hook entries. This approval gate belongs to Codex and is not bypassed by Open Island.

The `CodexHookPayload` model and `BridgeServer` can parse richer events (`PreToolUse`, `PostToolUse`) when they are present in the hook payload, and will surface them in the UI if received. However, these per-tool lifecycle events are **not** installed by the managed installer and must be configured manually if desired.

> **Note on file-edit coverage**: Codex file edits may use internal apply-patch paths that do not emit `PreToolUse` events. File-edit approval should not be treated as guaranteed `PreToolUse` coverage; the current reliable coverage is command/shell-level events, depending on Codex hook configuration.

### Desktop identity and prompt handling

Codex Desktop and Codex CLI are identified separately. Desktop hooks can use
`CODEX_INTERNAL_ORIGINATOR_OVERRIDE` when the host strips `__CFBundleIdentifier`.
Rollout discovery recognizes the explicit desktop originators `Codex Desktop`
and `codex_work_desktop`; `source: "vscode"` alone is not sufficient. A re-scan
can repair an already tracked `Unknown` target and attach its thread ID for
`codex://threads/<id>` jump-back without converting terminal CLI sessions.
Rediscovery preserves pending approval/question controls and the monitor's
liveness decision; unchanged expired threads must not be revived by a re-scan.

The desktop app is resolved by bundle ID `com.openai.codex`, regardless of its
display name. Its bundled CLI can be at
`Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex` or the older
`Contents/Resources/codex` path. App-server thread lists accept current `data`
and legacy `threads` response keys; loaded-thread ID pages are resolved with
`thread/read` without loading turn history. A separately launched app-server
need not share the desktop's loaded threads, so rollout discovery remains
necessary.

Titles and prompt previews filter desktop page/browser context, unwrap user
answers to clarification questions, and retain the request after attachment
headers. This applies to hook ingress, rollout reads, and restored metadata,
so upgrading also repairs cached context-only prompts.

### Common payload fields

| JSON key | Swift property | Description |
|---|---|---|
| `cwd` | `cwd` | Working directory |
| `hook_event_name` | `hookEventName` | Event type |
| `session_id` | `sessionID` | Session UUID |
| `model` | `model` | Model name |
| `permission_mode` | `permissionMode` | `default` / `acceptEdits` / `plan` / `dontAsk` / `bypassPermissions` |
| `transcript_path` | `transcriptPath` | JSONL transcript file path |
| `terminal_app` | `terminalApp` | Terminal name (`Terminal`, `Ghostty`, `iTerm`, …) |
| `terminal_session_id` | `terminalSessionID` | Terminal session identifier |
| `terminal_tty` | `terminalTTY` | TTY device path |
| `terminal_title` | `terminalTitle` | Tab / window title |
| `turn_id` | `turnID` | Current turn ID |
| `tool_name` | `toolName` | Tool name (e.g. `shell`) |
| `tool_use_id` | `toolUseID` | Tool-use call ID |
| `tool_input` | `toolInput` | Tool input (commonly includes `command` and/or `description`) |
| `tool_response` | `toolResponse` | Tool output (JSON) |
| `prompt` | `prompt` | User prompt text |
| `last_assistant_message` | `lastAssistantMessage` | Last assistant message |
| `stop_hook_active` | `stopHookActive` | Whether the stop hook is active |

### Directive responses

#### `PreToolUse`

The app can block a command by writing this to stdout:

```json
{"decision": "block", "reason": "Blocked by Open Island"}
```

#### `PermissionRequest`

The managed `PermissionRequest` hook has a 1-hour timeout so the user can approve or deny from the UI.

Allow:

```json
{
  "continue": true,
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow"
    }
  }
}
```

Deny:

```json
{
  "continue": true,
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "deny",
      "message": "User denied the permission request"
    }
  }
}
```

All other Codex events require no stdout response.

---

## Claude Code Hooks (`--source claude`)

**Payload type**: `ClaudeHookPayload`
**Source**: [`Sources/OpenIslandCore/ClaudeHooks.swift`](../Sources/OpenIslandCore/ClaudeHooks.swift)

### Events

| `hook_event_name` | When it fires | Directive response |
|---|---|---|
| `SessionStart` | Session starts (`startup` / `resume` / `clear` / `compact`) | None |
| `SessionEnd` | Session ends | None |
| `UserPromptSubmit` | User submits a prompt | None |
| `PreToolUse` | Before a tool call | **Yes** — allow / deny / modify input |
| `PostToolUse` | After a successful tool call | None |
| `PostToolUseFailure` | After a failed tool call | None |
| `PermissionRequest` | Agent requests user approval | **Yes** — allow or deny (24 h timeout) |
| `PermissionDenied` | A permission was denied | None |
| `Notification` | Agent emits a notification | None |
| `Stop` | Turn ends normally | None |
| `StopFailure` | Turn ends with an error | None |
| `SubagentStart` | A sub-agent starts | None |
| `SubagentStop` | A sub-agent stops | None |
| `PreCompact` | Before context compaction | None |

### Common payload fields

| JSON key | Swift property | Description |
|---|---|---|
| `cwd` | `cwd` | Working directory |
| `hook_event_name` | `hookEventName` | Event type |
| `session_id` | `sessionID` | Session UUID |
| `transcript_path` | `transcriptPath` | JSONL transcript file path |
| `permission_mode` | `permissionMode` | Permission mode |
| `model` | `model` | Model name |
| `agent_id` | `agentID` | Sub-agent ID (SubagentStart/Stop) |
| `agent_type` | `agentType` | Sub-agent type |
| `source` | `source` | Start source (`startup` / `resume` / `clear` / `compact`) |
| `tool_name` | `toolName` | Tool name |
| `tool_input` | `toolInput` | Tool input parameters (JSON) |
| `tool_use_id` | `toolUseID` | Tool-use call ID |
| `tool_response` | `toolResponse` | Tool output (JSON) |
| `permission_suggestions` | `permissionSuggestions` | Suggested permission changes (PermissionRequest) |
| `prompt` | `prompt` | User prompt text |
| `message` | `message` | Notification message body |
| `title` | `title` | Notification title |
| `notification_type` | `notificationType` | Notification type |
| `stop_hook_active` | `stopHookActive` | Whether the stop hook is active |
| `last_assistant_message` | `lastAssistantMessage` | Last assistant message |
| `error` | `error` | Error message (Failure events) |
| `error_details` | `errorDetails` | Extended error details |
| `is_interrupt` | `isInterrupt` | Whether the event is an interrupt |
| `agent_transcript_path` | `agentTranscriptPath` | Sub-agent transcript path |
| `terminal_app` | `terminalApp` | Terminal name |
| `terminal_session_id` | `terminalSessionID` | Terminal session identifier |
| `terminal_tty` | `terminalTTY` | TTY device path |
| `terminal_title` | `terminalTitle` | Tab / window title |

### PreToolUse directive response

```json
{
  "continue": true,
  "suppressOutput": true,
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "allow" | "deny" | "ask",
    "permissionDecisionReason": "reason shown to the agent",
    "updatedInput": { ... },
    "additionalContext": "extra context injected into the turn"
  }
}
```

| Field | Description |
|---|---|
| `permissionDecision` | `allow` — proceed; `deny` — block; `ask` — let the agent ask the user |
| `permissionDecisionReason` | Human-readable reason forwarded to the agent |
| `updatedInput` | Replace the tool's input parameters (optional) |
| `additionalContext` | Inject additional context into the turn (optional) |

### PermissionRequest directive response

The `PermissionRequest` event has a **24-hour timeout** to allow the user to review and approve in the UI.

Allow:

```json
{
  "continue": true,
  "suppressOutput": true,
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow",
      "updatedInput": { ... },
      "updatedPermissions": [ ... ]
    }
  }
}
```

Deny:

```json
{
  "continue": true,
  "suppressOutput": true,
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "deny",
      "message": "User denied the permission request",
      "interrupt": false
    }
  }
}
```

Setting `interrupt: true` terminates the current agent turn immediately.

---

## Gemini CLI Hooks (`--source gemini`)

**Payload type**: `GeminiHookPayload`
**Source**: [`Sources/OpenIslandCore/GeminiHooks.swift`](../Sources/OpenIslandCore/GeminiHooks.swift)

### Events

| `hook_event_name` | When it fires | Current OpenIsland behavior |
|---|---|---|
| `SessionStart` | Session starts or resumes | Creates or restores the Gemini session, title, jump target, and transcript metadata |
| `BeforeAgent` | Gemini starts handling a prompt / turn | Marks the session running, updates prompt text, refreshes terminal metadata |
| `AfterAgent` | Gemini finishes a turn | Marks the turn completed and emits a completion card |
| `SessionEnd` | Gemini reports the session ended | Marks the hook-managed session ended and removes it from active visibility |
| `Notification` | Gemini emits a notification message | Updates the session summary / activity text without blocking the agent |

### Common payload fields

| JSON key | Swift property | Description |
|---|---|---|
| `cwd` | `cwd` | Working directory |
| `hook_event_name` | `hookEventName` | Event type |
| `session_id` | `sessionID` | Session identifier |
| `transcript_path` | `transcriptPath` | Gemini transcript file path |
| `timestamp` | `timestamp` | Hook timestamp |
| `prompt` | `prompt` | User prompt text |
| `prompt_response` | `promptResponse` | Gemini response text |
| `source` | `source` | Session start source |
| `reason` | `reason` | Session-end reason |
| `notification_type` | `notificationType` | Notification category |
| `message` | `message` | Notification message |
| `details` | `details` | Structured notification payload |
| `stop_hook_active` | `stopHookActive` | Whether Gemini stop hook support is active |
| `terminal_app` | `terminalApp` | Terminal name |
| `terminal_session_id` | `terminalSessionID` | Terminal session identifier |
| `terminal_tty` | `terminalTTY` | TTY device path |
| `terminal_title` | `terminalTitle` | Tab / window title |

### Current feature coverage

- Session lifecycle ingestion for Gemini CLI via `OpenIslandHooks --source gemini`
- Session list and island visibility updates from Gemini hook events
- Prompt / response metadata capture for completion cards and session details
- Terminal jump metadata enrichment for Terminal.app, iTerm2, Ghostty, and other supported terminals
- Process-assisted liveness matching so active Gemini CLI sessions can stay visible even when hook traffic is sparse

### Current limitations

- Gemini hooks are currently treated as fire-and-forget. OpenIsland does not send Gemini-specific approval or modification directives back to stdout.
- Gemini hook payloads sometimes include a duplicated copy of the final response body, often with whitespace-only differences. OpenIsland applies a best-effort compatibility pass before rendering completion content, but the result is not guaranteed to be perfect for every response shape.
- Gemini support is currently limited to the hook events and UI/session behaviors listed above. It does not yet match the richer permission / interaction flows available for Claude Code or OpenCode.

---

## Antigravity Hooks (`--source antigravity`)

**Payload type**: `AntigravityHookPayload`
**Sources**: [`Sources/OpenIslandCore/AntigravityHooks.swift`](../Sources/OpenIslandCore/AntigravityHooks.swift), [`Sources/OpenIslandCore/AntigravityHookInstallationManager.swift`](../Sources/OpenIslandCore/AntigravityHookInstallationManager.swift), [`Sources/OpenIslandCore/AntigravityReplyReader.swift`](../Sources/OpenIslandCore/AntigravityReplyReader.swift)

Google Antigravity loads global named hook definitions from `~/.gemini/config/hooks.json` across all three runtime surfaces — **Antigravity Desktop App** (`~/.gemini/antigravity`), **Antigravity CLI (`agy`)** (`~/.gemini/antigravity-cli`), and **Antigravity IDE** (`~/.gemini/antigravity-ide`). Open Island manages a single top-level key named `"open-island-antigravity"`, backs up `hooks.json` before modifying it, preserves all other user hook definitions, and refuses to rewrite HuJSON files that contain comments or trailing commas.

### Events (managed install)

| Event | Matcher | Stdout pass-through | Current OpenIsland behavior |
|---|---|---|---|
| `SessionStart` | — (flat) | `{}` | Creates or re-opens the Antigravity session with workspace, surface, and jump target |
| `PreInvocation` | — (flat) | `{}` | Marks the turn running, records the latest prompt (unwrapping `<USER_REQUEST>` if present), model name, and `initialNumSteps` for reply correlation |
| `PreToolUse` | `*` (grouped) | `{"decision":"allow"}` | Shows the active tool name and concise input preview; for `ask_question`, surfaces a non-blocking `.waitingForAnswer` question card. `"allow"` delegates to Antigravity's own permission policy (it does not auto-approve) |
| `PostToolUse` | `*` (grouped) | `{}` | Clears the active tool badge and transitions `.waitingForAnswer` back to `.running` |
| `Stop` | — (flat) | `{"decision":"allow"}` | Keeps the session running when `fullyIdle` is `false`; marks the turn completed when `fullyIdle` is `true` (setting `isInterrupt` for `USER_CANCELED`) and reads the final `PLANNER_RESPONSE` from the tail of the verified local transcript |

`PostInvocation` is not installed by default to avoid spawning an extra synchronous subprocess on every model step, though the payload decoder accepts it if configured manually.

### Surface detection & jump-back

Open Island identifies the surface from `transcriptPath` / `artifactDirectoryPath` (falling back to `ANTIGRAVITY_APP_DATA_DIR`, bundle identifier `com.google.antigravity` / `com.google.antigravity.ide`, or terminal environment variables):

- **Desktop (`Antigravity.app`)**: Skips AppleScript terminal probing for minimal latency; clicking a session activates `com.google.antigravity`.
- **CLI (`agy`)**: Enriches terminal app, TTY, session ID, title, and `tmux` target so clicking returns to the originating terminal/pane.
- **IDE**: Resolves the host app from process ancestry (falling back to `Antigravity IDE`).

### Transcript reply capture & restart recovery

Antigravity `Stop` payloads do not carry the assistant message inline and may flush the final `PLANNER_RESPONSE` shortly after the hook fires. For non-error completions, `BridgeServer` correlates the `Stop` against the active turn (`executionNum` and observed prompt) and reads up to 256 KiB from the tail of `transcript.jsonl` / `transcript_full.jsonl` inside the surface's verified `<dataDir>/brain/<conversationId>/` directory (rejecting symlinks and traversal). If the reply is not on disk yet, it retries asynchronously with bounded backoff. Internal thinking and tool output are excluded.

Recent sessions are persisted in `antigravity-session-registry.json` for 24-hour restart recovery. Unreadable registries are preserved on disk and reported rather than overwritten.

### Fail-open stdout contract

`OpenIslandHooks --source antigravity --event <Event>` always emits a valid pass-through JSON object on stdout — including when Open Island is not running, the local socket times out (1.5 s client cap inside a 5 s hook timeout), decoding fails, or `OPEN_ISLAND_SKIP_HOOKS=1` is set — so Antigravity continues normally without reporting a hook error.

### Install / uninstall

```bash
swift run OpenIslandSetup installAntigravity
swift run OpenIslandSetup statusAntigravity
swift run OpenIslandSetup uninstallAntigravity
```

Or use **Settings → Setup → Antigravity** in the app.

---

## Pi and Oh My Pi Extensions

**Payload type**: `PiHookPayload`

**Sources**: [`Sources/OpenIslandCore/PiHooks.swift`](../Sources/OpenIslandCore/PiHooks.swift), [`Sources/OpenIslandApp/Resources/open-island-pi.ts`](../Sources/OpenIslandApp/Resources/open-island-pi.ts)

Open Island installs one bundled extension per runtime:

- Pi: `~/.pi/agent/extensions/open-island.ts`
- Oh My Pi: `~/.omp/agent/extensions/open-island.ts`

The setup UI installs, refreshes, reveals, and uninstalls each extension independently. The installer writes only `open-island.ts` plus its Open Island ownership manifest; uninstall leaves other user extensions untouched.

### Event coverage

| Open Island event | Pi event | Oh My Pi event | Behavior |
|---|---|---|---|
| `SessionStart` | `session_start` | `session_start` | Creates the typed Pi/OMP session with model, transcript, working-directory, and terminal metadata |
| `UserPromptSubmit` | `before_agent_start` | `before_agent_start` | Updates the latest user prompt and marks the session running |
| `PreToolUse` | `tool_execution_start` | `tool_execution_start` | Shows the active tool and a clipped input preview |
| `PostToolUse` | `tool_execution_end` | `tool_execution_end` | Clears the active tool and records tool completion |
| `Stop` | `agent_settled` | `session_stop` | Marks the current turn completed and records the latest assistant text |
| `Heartbeat` | 15-second session timer | 15-second session timer | Refreshes only per-session liveness; it does not change turn phase, summary, tool, or message metadata |
| `SessionEnd` | `session_shutdown` | `session_shutdown` | Ends the tracked session immediately; reload shutdowns stop the timer without ending the session |

Jump-back metadata (terminal app, terminal session ID, TTY) is read from the agent process environment at event time; the extension does not forward terminal variables into child shell commands. When a prompt starts it sets `OPEN_ISLAND_ACTIVE=1` in the agent process environment, so commands the agent spawns can tell that Open Island is tracking the session. If the socket is unavailable, connection errors are ignored and agent execution continues. Pi and Oh My Pi liveness is keyed by `session_id`: heartbeat keeps or restores that specific session, a 45-second heartbeat timeout hides it after an abnormal exit, and generic process polling does not keep Pi/OMP sessions alive.

### Current limitations

- Pi and Oh My Pi extension events are fire-and-forget. Open Island does not block, approve, deny, or rewrite tool calls through these integrations.
- Runtime event objects are intentionally decoded defensively because Pi and Oh My Pi expose overlapping lifecycle concepts with some different event names.

---

## Timeout Policy

| Source | Event | Timeout |
|---|---|---|
| Codex | `PermissionRequest` | **1 hour** (awaits human approval) |
| Codex | All other managed events | **45 seconds** |
| Claude Code | `PermissionRequest` | **24 hours** (awaits human approval) |
| Claude Code | All other events | **45 seconds** |
| Gemini CLI | All events | Bridge default |
| Antigravity | All managed events | **5 seconds** (bridge send capped at 1.5 s, always emits pass-through JSON) |
| Grok Build | All managed events | **45 seconds** |
| ZCode | All managed events | **45 seconds** (shared Claude-format path) |
| Pi / Oh My Pi | Heartbeat liveness | **45 seconds** |

---

## Grok Build Hooks (`--source grok`)

**Payload type**: `GrokHookPayload`
**Source**: [`Sources/OpenIslandCore/GrokHooks.swift`](../Sources/OpenIslandCore/GrokHooks.swift)

Grok Build (Grok CLI / Grok TUI) discovers hooks from `~/.grok/hooks/*.json`. Open Island writes a dedicated managed file at `~/.grok/hooks/open-island.json`.

### Events (managed install)

All of the following are registered in `~/.grok/hooks/open-island.json` by the managed installer:

| Event | Matcher | Current OpenIsland behavior |
|---|---|---|
| `SessionStart` | — | Creates / re-opens the Grok session, title, and jump target |
| `SessionEnd` | — | Marks the hook-managed session ended (`isSessionEnd`) |
| `UserPromptSubmit` | — | Marks the session running and updates summary |
| `Stop` | — | Completion when `reason == "end_turn"`; if `reason` is omitted, treat as turn completion; non-`end_turn` reasons are observe-only |
| `StopFailure` | — | Activity update, phase `.completed` (session not ended) |
| `StopCancelled` | — | Turn completion flagged `isInterrupt` — fires *instead of* `Stop` on a user interrupt (Ctrl+C / Esc), a declined or cancelled permission prompt, `--max-turns`, or a no-progress bail-out; summary is `lastAssistantMessage` when present, else derived from `reason` |
| `Notification` | `*` | Activity update; `notificationType == "idle_prompt"` settles a still-running session as completed (Grok's backstop for turns that reported no Stop-family event) and leaves an already-completed session untouched |
| `PreToolUse` | `*` | Activity update, **fire-and-forget** (no deny directive; fail-open) |
| `PostToolUse` | `*` | Activity update |
| `PostToolUseFailure` | `*` | Activity update, phase `.completed` |
| `SubagentStart` / `SubagentStop` | — | Activity updates |
| `PermissionDenied` | — | Activity update; session stays running. Fires for both a user **Reject** (a `StopCancelled` with `permission_rejected` follows and settles the turn) and a configured **PolicyDeny** rule (the model is told the tool was skipped and keeps working) |
| `PreCompact` / `PostCompact` | — | Activity updates |

Managed status is **healthy only when every event above** is present with an Open Island Grok command. A Vibe Island-only command does **not** count as installed.

### Lifecycle / liveness notes

- Non-`SessionStart` events on an **already ended** session are acknowledged and ignored (no resurrection).
- Process discovery cannot recover Grok session UUIDs. While a `grok` process is alive, Open Island keeps non-ended Grok sessions in the process-alive set (TTY/CWD match when unique; otherwise a conservative “any Grok process” fallback similar to Kimi). Explicit `SessionEnd` still ends the session.

### Wire format notes

- Stdin JSON uses **camelCase** keys (`sessionId`, `hookEventName`, `toolName`, `toolResult`).
- `hookEventName` may arrive as PascalCase (`PreToolUse`), snake_case (`pre_tool_use`) or camelCase (`preToolUse`); all are accepted.
- Envelopes may carry `promptId`; it is decoded as `promptID` but not acted on yet (reserved for ignoring stale-prompt reports).
- `StopCancelled` carries `reason` (`user_interrupt`, `permission_rejected`, `permission_cancelled`, `max_turns`, `no_progress`, `unknown`), `cancelledBy` (`user` / `runtime` / `unknown`) and optional `cancelTrigger` / `reasonDetails` / `lastAssistantMessage`.
- PreToolUse decision format (not used by the managed install yet): `{"decision":"allow"}` / `{"decision":"deny","reason":"..."}`.
- Sessions also land under `~/.grok/sessions/<url-encoded-cwd>/<session-id>/` for offline discovery (not yet scanned by Open Island).

### Install / uninstall

```bash
swift run OpenIslandSetup installGrok
swift run OpenIslandSetup statusGrok
swift run OpenIslandSetup uninstallGrok
```

Or use **Settings → Setup → Grok Build** in the app.

> If commercial Vibe Island is also installed, both may write under `~/.grok/hooks/`. Prefer one controller at a time.

---

## ZCode Hooks (`--source zcode`)

**Payload type**: `ClaudeHookPayload` (shared with Claude Code)
**Source**: [`Sources/OpenIslandCore/ZCodeHookInstaller.swift`](../Sources/OpenIslandCore/ZCodeHookInstaller.swift)

ZCode (ZCode Desktop, `ZCode.app`) reads configuration-file hooks from the top-level `hooks` block of `~/.zcode/cli/config.json`, shaped as `{ enabled?, events: { <Event>: [group] } }`. Configuration-file hooks are **disabled by default**; the managed installer sets `hooks.enabled: true` alongside its event registrations.

ZCode's hook payloads are Claude Code compatible on stdin (snake_case `hook_event_name`, `session_id`, `cwd`, tool events carry `tool_name` / `tool_input`, `Stop` carries `last_assistant_message`), so the runtime reuses the Claude decode path with a dedicated `--source zcode` value.

### Events (managed install)

The managed v1 install is intentionally low-noise — the Codex lifecycle set minus `PermissionRequest`:

| Event | Matcher | Current OpenIsland behavior |
|---|---|---|
| `SessionStart` | — | Creates / re-opens the ZCode session, title, and jump target |
| `UserPromptSubmit` | — | Updates the session prompt / activity |
| `Stop` | — | Settles the turn; `last_assistant_message` feeds the completion card |

ZCode additionally supports blocking events (`PreToolUse`, `PermissionRequest`, `PostToolUse`, `PostToolUseFailure`). They are parseable through the shared Claude path but **not registered by the managed install**; approval round-trips can be enabled once designed for this surface.

### Lifecycle / liveness notes

- ZCode is an Electron desktop app: all sessions share one `ZCode.app` process. Process discovery matches the app process (and its embedded engine at `…/ZCode.app/Contents/Resources/glm/zcode.cjs`) and reports a single snapshot; per-session liveness is hook-driven.
- While any zcode process is alive, Open Island keeps tracked ZCode sessions in the process-alive set (same conservative fallback as Kimi).
- `transcript_path` in ZCode payloads points at a hook-runtime temporary file that is deleted after the hook completes; Open Island does not depend on it.
## Hermes Agent Hooks (`--source hermes`)

**Payload type**: `HermesHookPayload`
**Source**: [`Sources/OpenIslandCore/HermesHooks.swift`](../Sources/OpenIslandCore/HermesHooks.swift)

Hermes Agent discovers shell hooks from the `hooks:` block in `~/.hermes/config.yaml` and runs each entry via `shlex.split` with `shell=False`, piping a JSON payload to stdin. Open Island appends one entry per managed event; user-authored hooks (for example a `post_tool_call` regression script) are preserved verbatim.

### Events (managed install)

| Event | Current OpenIsland behavior |
|---|---|
| `on_session_start` | Creates or re-opens the Hermes session with model/platform metadata |
| `post_llm_call` | Turn completion: marks the session completed and emits a completion card with the last user message and assistant response |
| `subagent_stop` | Marks the turn completed (subagent role shown in the summary when `child_role` is present) |
| `on_session_end` | Marks the hook-managed session ended (`isSessionEnd`) |
| `pre_tool_call` | Activity update; when `tool_name == "clarify"`, surfaces the question card and sets phase `.waitingForAnswer` (HITL) |
| `pre_approval_request` | Surfaces the approval card and sets phase `.waitingForApproval` (HITL) |

### Common payload fields

| JSON key | Swift property | Description |
|---|---|---|
| `hook_event_name` | `hookEventName` | Event type (snake_case) |
| `session_id` | `sessionID` | Session identifier |
| `cwd` | `cwd` | Working directory |
| `tool_name` | `toolName` | Tool name (`pre_tool_call`; on `pre_approval_request` it is only a fallback for the approval summary when `extra.command` is absent) |
| `tool_input` | `toolInput` | Tool arguments object (`pre_tool_call` only; `null` otherwise) |
| `extra` | `extra` | Event-specific kwargs (`user_message`, `assistant_response`, `model`, `platform`, `child_role`, `duration_ms`, `command`, `description`, `tool_call_id`, …) |

`post_llm_call` completion cards read `extra.user_message` / `extra.assistant_response`; unknown `extra` keys are retained and ignored.

### Wire format notes

- Hermes runs hooks with `shlex.split` + `shell=False`, so the managed command is quoted in two layers: the binary path takes a shell single quote (`'…/OpenIslandHooks'`), and the whole entry is wrapped in a YAML single-quoted scalar — `command: '''…/OpenIslandHooks'' --source hermes'`. After YAML decoding, `shlex.split` yields the binary as `argv[0]` and `--source hermes` as separate arguments; paths containing spaces or apostrophes survive both layers.
- Hooks are fire-and-forget: the CLI never writes to stdout (any stdout would be parsed as a directive response). Hook failures log to stderr and fail open.
- Because every managed event fires on both CLI and gateway sessions, the bridge timeout is the standard 45 s; there is no blocking/interactive path.

### HITL (human-in-the-loop)

- `pre_tool_call` with `tool_name: "clarify"` decodes `tool_input.questions` (`question`, `header`, `options[].label/description`, `multi_select`) into the standard question card. The notch shows the question and the session phase becomes `.waitingForAnswer`.
- `pre_approval_request` carries its payload in `extra`: `command` (the command awaiting approval; `tool_name` is only a fallback for the summary when `command` is absent), `description` (card title), and `tool_call_id`. It does not use `tool_input`. The session phase becomes `.waitingForApproval`.

### Install / uninstall

```bash
swift run OpenIslandSetup installZcode
swift run OpenIslandSetup statusZcode
swift run OpenIslandSetup uninstallZcode
```

Or use **Settings → Setup → ZCode** in the app. Uninstall removes managed event entries (and `hooks.enabled` when nothing else remains) while preserving user-authored hook groups in the same file.
swift run OpenIslandSetup installHermes    # write hooks block into ~/.hermes/config.yaml
swift run OpenIslandSetup statusHermes     # report whether managed hooks are present
swift run OpenIslandSetup uninstallHermes  # remove managed entries, preserve user-authored hooks
```

Or use **Settings → Setup → Hermes** in the app.

> After install, Hermes asks for first-use consent per `(event, command)` pair; approve once (or set `hooks_auto_accept: true`, which Open Island does not change). The status hint in the notch disappears once the managed hooks block is detected in `~/.hermes/config.yaml`.

---

## Terminal Auto-detection

The hook process infers the terminal type from environment variables at runtime:

| Environment variable | Inferred terminal |
|---|---|
| `ITERM_SESSION_ID` or `LC_TERMINAL=iTerm2` | `iTerm` |
| `CMUX_WORKSPACE_ID` or `CMUX_SOCKET_PATH` | `cmux` |
| `GHOSTTY_RESOURCES_DIR` | `Ghostty` |
| `WARP_IS_LOCAL_SHELL_SESSION` | `Warp` |
| `TERM_PROGRAM=Apple_Terminal` | `Terminal` |
| `TERM_PROGRAM=WezTerm` | `WezTerm` |
| `TERM_PROGRAM=rex` | `Rex` |

For iTerm, Terminal, and Ghostty the process additionally runs an AppleScript query to obtain the session ID, TTY, and window title — used to power the "jump back to terminal" feature. The `cmux` terminal uses `CMUX_SURFACE_ID` instead of AppleScript. The `Rex` terminal uses `REX_BLOCK` instead of AppleScript.

---

## Related source files

| File | Responsibility |
|---|---|
| [`Sources/OpenIslandHooks/OpenIslandHooksCLI.swift`](../Sources/OpenIslandHooks/OpenIslandHooksCLI.swift) | Hook CLI entry point — routes to Codex, Claude, Gemini, Grok, … |
| [`Sources/OpenIslandCore/CodexHooks.swift`](../Sources/OpenIslandCore/CodexHooks.swift) | Codex payload model, output encoder, terminal detection |
| [`Sources/OpenIslandCore/ClaudeHooks.swift`](../Sources/OpenIslandCore/ClaudeHooks.swift) | Claude Code payload model, directive types, output encoder |
| [`Sources/OpenIslandCore/GeminiHooks.swift`](../Sources/OpenIslandCore/GeminiHooks.swift) | Gemini CLI payload model, terminal detection, metadata helpers |
| [`Sources/OpenIslandCore/AntigravityHooks.swift`](../Sources/OpenIslandCore/AntigravityHooks.swift) | Antigravity payload model (Desktop / CLI / IDE), surface detection, `ask_question` HITL card |
| [`Sources/OpenIslandCore/AntigravityHookInstallationManager.swift`](../Sources/OpenIslandCore/AntigravityHookInstallationManager.swift) | Manages `"open-island-antigravity"` inside `~/.gemini/config/hooks.json` |
| [`Sources/OpenIslandCore/AntigravityReplyReader.swift`](../Sources/OpenIslandCore/AntigravityReplyReader.swift) | Bounded, symlink-safe tail reader and turn correlator for Antigravity transcripts |
| [`Sources/OpenIslandCore/AntigravitySessionRegistry.swift`](../Sources/OpenIslandCore/AntigravitySessionRegistry.swift) | Persists recent Antigravity sessions for 24-hour restart recovery |
| [`Sources/OpenIslandCore/GrokHooks.swift`](../Sources/OpenIslandCore/GrokHooks.swift) | Grok Build payload model, terminal detection, lifecycle summaries |
| [`Sources/OpenIslandCore/GrokHookInstaller.swift`](../Sources/OpenIslandCore/GrokHookInstaller.swift) | Writes `~/.grok/hooks/open-island.json` |
| [`Sources/OpenIslandCore/PiHooks.swift`](../Sources/OpenIslandCore/PiHooks.swift) | Pi/OMP payload model and session metadata helpers |
| [`Sources/OpenIslandCore/PiExtensionInstallationManager.swift`](../Sources/OpenIslandCore/PiExtensionInstallationManager.swift) | Installs and removes the runtime-specific TypeScript extension |
| [`Sources/OpenIslandCore/PiSessionRegistry.swift`](../Sources/OpenIslandCore/PiSessionRegistry.swift) | Persists recent Pi and OMP sessions |
| [`Sources/OpenIslandApp/Resources/open-island-pi.ts`](../Sources/OpenIslandApp/Resources/open-island-pi.ts) | Shared Pi/OMP runtime extension |
| [`Sources/OpenIslandCore/BridgeServer.swift`](../Sources/OpenIslandCore/BridgeServer.swift) | Unix socket server — handles incoming hook payloads |
| [`Sources/OpenIslandCore/BridgeTransport.swift`](../Sources/OpenIslandCore/BridgeTransport.swift) | Protocol codec and envelope types |
