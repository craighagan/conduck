# Agent tools — implementation status

Snapshot: **2026-12-13**. Anchor plan is `docs/agent-tools-plan.md` (read that
first for the design and the phase gates). This file is the *where-we-actually-
are* record: what is committed, what is proven, and exactly what remains.

## Shipped & committed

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

### 1. Wire the registry into the live send path  *(not started — highest risk)*

Nothing invokes `ToolLoop` today: a real chat turn runs **zero** tools.
`RemoteAgentClient.swift` has no tool seam. This means adding the whole
tool-call loop to the send path.

- `RemoteAgentClient.send` (line ~215) builds one request → `performRequest` →
  `decodeReply` and returns `RemoteAgentReply(text:metadata:completedAt:)`.
- `ConverseRequest` already carries `tools: [ToolCallSpec]?` (omitted when nil),
  and `ConverseResponse.Message` already decodes `tool_calls`, so the wire
  contract is in place. `ToolCallSpec` / `ToolCall` / `ToolRegistry` / `ToolLoop`
  all exist and are unit-tested.
- The work: when the feature flag is on, build the request with tool specs, wrap
  the single hop in `ToolLoop.run`, and let the pure loop execute tool calls and
  re-send. When the flag is off the path must stay byte-identical.
- **Risk:** this is the app's most delicate network path (cert-pinning, trust
  evaluation, cancellation, error classification). Do it as a small, reviewable,
  flag-gated change; prove the disabled path is unchanged; green before moving on.

### 2. UI  *(not started — human-verified)*

Per the repo's own convention there is **no UI test target**, so none of this is
verifiable by a test run — it is a human step.

- First-use consent sheet per tool.
- Transcript activity rows (ephemeral "🔍 searched: …" style).
- Settings row.
- Per-chat tool toggle (default OFF for the hosted lane — hidden; visible for
  custom/gateway engines that declare tools).

## Verification state

- Functional core: green (39 AgentTool tests; 6886 iOS tests, 0 failures).
- The flag is no longer dead code (registry + gate exist and are unit-tested),
  but nothing in the live send path consults it yet.