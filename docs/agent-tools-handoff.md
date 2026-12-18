# Agent tools — hand-off

**Status:** Steps 1 and 2 are committed and green; the lane is enabled by
default (master switch ON, per-chat opt-in OFF, consent per tool). Anchor plan: `docs/agent-tools-plan.md`; status record:
`docs/agent-tools-status.md`.

## Bottom line

The tool lane is **wired, tested, and now enabled by default**
(`FeatureFlags.localAgentToolsEnabled = true`, owner-directed). User-facing
gates remain: the settings master switch (default ON), the per-chat opt-in
(default OFF), and first-use consent per tool.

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

**Shipping path:** DONE — `FeatureFlags.localAgentToolsEnabled = true` was
flipped by owner direction (2026-12-14). Flip it back to `false` to dark the
lane without touching any consumer.

**What runs when on:** only `web_search`. `AgentToolRegistry.current()`
registers `[WebSearchToolAdapter.default]`. The `file_system` and
`generate_image` adapters exist in the same file but are **not** wired into
`current()`.

## What's left

1. **Ledger instrumentation** for hops (Step 2 UI items 1–5 are committed:
   `cbb78c1` and `caef224`). No UI test target by convention, so the UI itself
   is human-verified — see `docs/qa/agent-tools-verification.md` once written
   (Task 4 of `docs/next-steps.md`).
