# Agent tools — hand-off

**Status:** Step 1 (send-path wiring) is committed and green. Step 2 (UI) is
not started. Anchor plan: `docs/agent-tools-plan.md`; status record:
`docs/agent-tools-status.md`.

## Bottom line

The tool lane is **wired and tested but gated off by default**. Shipping builds
keep it dark (`FeatureFlags.localAgentToolsEnabled = false`). There is **no
user-facing toggle yet** — that is the remaining UI work.

## What is committed

- `98c1d4e` — concrete `AgentToolRegistry` + enabled/disabled gate (phase 5).
- `ff7da56` — wire the registry into the live send path behind the flag.
- `1933fc3` — status doc updated (step 1 done, UI remaining).

### Step 1 — send-path wiring

`RemoteAgentClient.send` gained a `toolRegistry: (any ToolRegistry)? = nil`
seam. Empty registry (flag off, shipping default) = byte-identical single-hop
path. Non-empty runs the pure `ToolLoop` (execute `tool_calls`, re-send with
results appended, capped at `Constants.kToolsHopsPerTurn`) through the same
request builder/transport/error mapping. Foreground sends pass
`AgentToolRegistry.current()`. Covered by `RemoteAgentToolLoopTests`.

## How to exercise the lane today

**QA path (no code change):** run a Debug build with the launch argument
`-ConduckLocalAgentTools`. `AgentToolRegistry.isEnabled` reads
`FeatureFlags.localAgentToolsEnabled || DebugFlags.forceLocalAgentTools`, so a
Debug build lights the lane without flipping the shipping default.

**Shipping path:** flip `FeatureFlags.localAgentToolsEnabled = true` — a
deliberate, reviewed change.

**What runs when on:** only `web_search`. `AgentToolRegistry.current()`
registers `[WebSearchToolAdapter.default]`. The `file_system` and
`generate_image` adapters exist in the same file but are **not** wired into
`current()`.

## What's left (Step 2 — UI, human-verified)

No UI test target by convention, so none of this is test-verifiable. Suggested
order (toggle first — it's the gate):

1. **Per-chat tool toggle** — `toolsEnabled` on `ConversationRecord` +
   `ConversationStore`, surfaced in the composer/toolbar. Default OFF; hidden
   for the hosted lane.
2. **Wire it into the send path** — `ConversationDetailViewModel.swift`
   (~4525, ~5450) currently passes `AgentToolRegistry.current()`
   unconditionally; consult the per-chat flag + `FeatureFlags.localAgentToolsEnabled` first.
3. **First-use consent sheet** per tool, persisted.
4. **Transcript activity rows** — ephemeral "🔍 searched: …" in
   `ConversationThreadView.swift`.
5. **Settings row** under Personal AI
   (`Views/Settings/PersonalAISettingsView.swift`) surfacing the master toggle.
6. **Ledger instrumentation** for hops.
