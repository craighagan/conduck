# Agent tools — implementation status

Snapshot: **2026-12-13**. Anchor plan is `docs/agent-tools-plan.md` (read that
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

## What the three tools are

| Tool | Backing | Notes |
|---|---|---|
| `web_search` | DuckDuckGo (`WebSearchProvider` protocol) | Pluggable; Brave/SearXNG slots compile but are inert without config. |
| `file_system` | `Services/FileSystem/` allow-list | list/read/write inside allowed roots only; traversal/symlink-escape rejected. |
| `generate_image` | `ImageGenerating` seam → Apple Intelligence | Availability gate + sanitiser + save/error paths ship with tests; concrete `ImagePlayground` wiring deferred. |

## What remains (the two big steps)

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

### 2. UI  *(not started — human-verified, no UI test target)*

Per the repo's own convention there is **no UI test target**, so none of this is
verifiable by a test run — it is a human step. Suggested order (each is
independently shippable; the toggle is the gating piece):

1. **Per-chat tool toggle** — the gate. A per-conversation `toolsEnabled` flag
   (default OFF; hidden for the hosted lane, visible for custom/gateway engines
   that declare tools). Until this exists the only switch is the global
   `AgentToolRegistry.current()`. Home: `Models/ConversationRecord.swift` +
   `Services/ConversationStore.swift` (persistence) and the composer/toolbar in
   `Views/Conversation/`.
2. **Wire the toggle into the send path** — `ConversationDetailViewModel.swift`
   (~lines 4525 and 5450) currently passes `AgentToolRegistry.current()`
   unconditionally; make it consult the per-chat flag (and the global
   `FeatureFlags.localAgentToolsEnabled` / QA override) before building a
   non-empty registry.
3. **First-use consent sheet per tool** — a sheet shown before a tool first runs
   in a chat; persist the per-tool consent decision.
4. **Transcript activity rows** — ephemeral "🔍 searched: …" style rows in
   `Views/Conversation/ConversationThreadView.swift` (wire-only; the store stays
   display-authoritative flat bubbles per the plan).
5. **Settings row** — an entry under Personal AI settings
   (`Views/Settings/PersonalAISettingsView.swift`) surfacing the master toggle.
6. **Ledger instrumentation for hops** — count/record tool hops per the Phase-1
   ledger rule (same turn, same outboxKey).

## Verification state

- Functional core: green (39 AgentTool tests; 6886 iOS tests, 0 failures).
- Send path: wired behind the flag (commit `ff509b9`); `RemoteAgentToolLoopTests`
  prove the flag-off path is unchanged and the flag-on path executes tools.
- Remaining work is the human-verified UI (step 2 above); nothing there is
  test-covered by design.