# Agent tools — implementation status

Snapshot: **2026-12-18**. Anchor plan is `docs/agent-tools-plan.md` (read that
first for the design and the phase gates). This file is the *where-we-actually-
are* record: what is committed, what is proven, and exactly what remains.

## Shipped & committed

Commit `ff509b9` — "Wire agent tool registry into the send path behind the
feature flag": `RemoteAgentClient.send` gained a `toolRegistry` seam; the pure
`ToolLoop` runs only when the registry is non-empty, so the flag-off path stays
byte-identical. See step 1 below.

Commit `98c0d4e` — "Add concrete AgentToolRegistry + gate (agent-tools phase 5)":

- **Concrete `AgentToolRegistry`** (`Services/RemoteAgent/AgentToolRegistry.swift`).
  `ToolLoop` shipped with an `EmptyToolRegistry`; this adds the real registry that
  holds the enabled tools and dispatches a `ToolCall` by name. Tiny adapters wrap
  the three tools as `AgentTool`s: `web_search`, `file_system`, `generate_image`.
- **Enabled/disabled gate.** `AgentToolRegistry.isEnabled` reads the shipping
  master flag (`FeatureFlags.localAgentToolsEnabled`) **plus** the QA launch-argument
  override (`DebugFlags.forceLocalAgentTools`) in Debug — the same effective value
  the request builders must consult. `make(enabled:tools:)` returns an empty
  registry when disabled, so the loop never dispatches.
- **`WebSearchTool.swift`** committed here. Phase 2 created it but left it
  untracked; its tests were tracked and passing against a file git had never seen.
- **Tests:** `AgentToolRegistryTests` (dispatch + gate). Full AgentTool suite
  **39 green**. Full iOS suite **6886 tests, 0 failures** (13 skipped),
  `** TEST SUCCEEDED **`.

Commits `cbb78c1` (per-chat `toolsEnabled` toggle, Core Data model 25) and
`caef224` (master switch, first-use consent, transcript activity row, settings
row) landed the UI; `a85c047` puts foreground tool turns on iPhone/iPad and
flips `FeatureFlags.localAgentToolsEnabled` to true by owner direction.

## What the three tools are

| Tool | Backing | Notes |
|---|---|---|
| `web_search` | DuckDuckGo (`WebSearchProvider` protocol) | Pluggable; Brave/SearXNG slots compile but are inert without config. |
| `file_system` | `Services/FileSystem/` allow-list | list/read/write inside allowed roots only; traversal/symlink-escape rejected. |
| `generate_image` | `ImageGenerating` seam → Apple Intelligence | Availability gate + sanitiser + save/error paths ship with tests; concrete `ImagePlayground` wiring deferred. |

## What remains (one step left)

### 1. Wire the registry into the live send path  *(DONE — commit `ff509b9`)*

`RemoteAgentClient.send` gained a `toolRegistry: (any ToolRegistry)? = nil`
seam. An empty registry (the shipping default, flag off) keeps the turn on the
byte-identical single-hop path; a non-empty registry runs the pure `ToolLoop`
— execute returned `tool_calls` locally, re-send the history with results
appended, capped at `Constants.kToolsHopsPerTurn` — through the SAME request
builder, transport, and error mapping as a single hop. The foreground
`ConversationView` sends pass `AgentToolRegistry.current()`. Covered by
`RemoteAgentToolLoopTests` (flag-off wire contract, tool execution with results
appended, hop cap surfacing as `remoteAgentInvalidResponse`).

### 2. UI  *(done except ledger instrumentation — commits `cbb78c1` and `caef224`)*

Items 1–5 are committed: per-chat `toolsEnabled` toggle (hidden for the hosted
lane), toggle wired into the send path behind the master flag, first-use
consent sheet, transcript activity rows, and the Personal AI settings row.
What is still open (`docs/next-steps.md` Tasks 3–5):

- **Task 3 — ledger instrumentation for tool hops** (the Phase-1 rule: same
  turn, same outboxKey, one content-free record however many hops).
- **Task 4 — human verification checklist** (no UI test target by decision).
- **Task 5 — owner decisions** (spec-delta merge, push, CHANGELOG, etc.).

## Verification state

- Functional core: green (full iOS suite **6896 tests, 0 failures**, 13 skipped,
  `** TEST SUCCEEDED **`, 2026-12-18 — covers everything committed above).
- Send path: wired behind the flag (commit `ff509b9`); `RemoteAgentToolLoopTests`
  prove the flag-off path is unchanged and the flag-on path executes tools.
- Remaining work is ledger instrumentation (Task 3) and the human-verified
  checklist (Task 4); the UI itself has no test target by decision.