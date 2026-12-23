# Agent tools — design & implementation plan

Status: **plan, not started.** This file is the anchor: check boxes as tasks
complete, commit at every gate. If implementation gets lost, resume here.

## Goal

Let a user-supplied engine (polystrata / ollama-class, function-calling
capable) drive **local tools inside Conduce**:

1. `web_search` — provider-pluggable, default DuckDuckGo (no key required).
2. `filesystem` — list / read / write inside allowed roots only.
3. `generate_image` — Apple Intelligence `ImagePlayground`, on-device.
   (Engine `/v1/images` backend deferred — no local VRAM; the tool's
   provider layer leaves room for it later.)

Conduce today is a thin client that "talks to your agent runtime, it does not
contain one" (CONTRIBUTING glossary). This feature inverts that boundary
**for one lane only**: custom OpenAI-compatible endpoints / gateway engines
the user has declared tool-capable. The hosted lane stays chat-only
(`no agent tools, no agent loop` — spec.md, untouched).

## Decisions locked (from owner)

- Search provider: **pluggable, default DuckDuckGo**.
- Function calling on the target engine: **confirmed working**.
- Image gen: **ImagePlayground tool now**; engine image backend later.

## Decisions to record before code (Phase 0)

- spec.md decision update: request body may gain an opt-in `tools` array;
  client may execute tool calls **for declared-tool-capable engines only**;
  DuckDuckGo adds a fourth outbound destination → "what leaves the device"
  section must be updated (release-blocking style).
- CONTRIBUTING: open an issue first for a boundary change like this.

## Architecture sketch

```
Turn pipeline (existing):
  sendUserTurn → assemble history → RemoteAgentClient.send / BackgroundRemoteAgent.send
                                     → buildRequest → performRequest → decodeReply

New (tool lane, same wire design — stateless, one body per hop):
  send(turn, toolsAllowed)
    loop (≤ kToolsHopsPerTurn, default 6):
      hop = performRequest(messages + tools)
      if reply has tool_calls:
          append assistant{tool_calls} to LOCAL messages[]   (wire-only, not stored)
          for each call: result = ToolRegistry.execute(call) (cap, timeout, allow-list)
                         append {role:tool, tool_call_id, content}
          continue
      else: return reply                                     (final answer)
```

Key seams (from recon):

- `ConverseRequest.Message` (`ConverseRequest.swift:43-75`): learn
  `tool_calls` on assistant turns + `tool_call_id` on tool turns; `tools`
  array omitted-if-nil like `model`.
- `ConverseResponse.Message.content` is non-optional `String`
  (`ConverseRequest.swift:1444-1470`) → becomes optional with
  `tool_calls` fallback. **Two parsers must change in lockstep**:
  `RemoteAgentClient.decodeReply` (:783) and
  `BackgroundRemoteAgent` (:1650-1700). Add a named drift-guard test
  (pattern exists one level up in `ConduckTests/`).
- Loop driver wraps `RemoteAgentClient.send` / the background completion
  handler; keep the same `outboxKey` across hops; per-hop cancel checks
  (`Task.isCancelled`), never-silent-retry invariant untouched — hops are
  not retries.
- Aggregate budget: per-hop timeout stays `Constants.remoteAgentConverseRequestTimeout`
  (300 s); add `Constants.kToolsHopsPerTurn`. Docs name the constant.
- Ledger: extra hops are the **same turn** (same outboxKey, same attempt) —
  instrument in the same change per the ledger rule.
- Tool turns are **wire-only**: Core Data store stays display-authoritative
  flat bubbles; transcript shows ephemeral "🔍 searched: …" activity rows.
- Untrusted wire text: tool-call arguments and search results are bounded
  length + control-char rejected (ledger precedent). Never log file names,
  URLs, transcripts (`LoggingPrivacyDriftGuardTests` enforces).

## Phases (test-first; each phase = red → green → build → commit gate)

### Phase 0 — decision record (no code)
- [x] Draft spec.md delta (tools opt-in, tool lane scope, DDG destination)
      → `docs/agent-tools-spec-delta.md`.
- [x] Owner signs off on the boundary change (spec delta §1). Gate before code.
      (Owner approved in the 2026-12-12 session.)
- [ ] Open issue per CONTRIBUTING. **Blocked:** issues are disabled on the
      GitHub repo; the spec delta stands as the discussion record. Re-file if
      issues are re-enabled.

### Phase 1 — tool-call loop core  *(critical path; do NOT parallelize)*
Tests first (`ConduckTests/AgentTool/`, auto-included target, MockURLProtocol):
- [x] RED: fixture tool-call reply → loop appends tool result → second hop
      returns final text (reuse `Fixtures/converse-response-v1.json` pattern).
- [x] RED: null `content` + `tool_calls` decodes; strict-invalid reply still
      `.remoteAgentInvalidResponse`.
- [x] RED: both parsers agree (drift guard).
- [x] RED: hop cap enforced; cancellation mid-loop stops. *(outboxKey stability
      is a wiring concern — lands with the Phase 5 loop integration, not here.)*
- [x] RED: malformed tool arguments (bad JSON, unknown tool, oversized) →
      surfaced as tool error result, loop continues, never crashes.
Then implement: `ToolCall`/`ToolResult` types, encoder/decoder changes,
loop driver, `ToolRegistry` protocol + empty registry.
Gate: suite green, `xcodebuild build` for simulator passes. **DONE (2026-12-12).**

### Phase 2 — web_search tool  *(parallelizable after Phase 1)*
- [x] RED: DDG HTML/JSON parsing fixtures → ranked results; provider
      protocol; default = DDG without key; Brave/SearXNG slots compile but
      inert without config.
- [x] RED: network failure / timeout → tool error result text.
Then implement `Services/WebSearch/`: `WebSearchProvider` protocol,
`DuckDuckGoProvider` (html.duckduckgo.com endpoint), settings slot for
alternative provider + optional key.
Gate: suite green. **DONE (2026-12-12).**

### Phase 3 — filesystem tool  *(parallelizable after Phase 1)*
- [x] RED: root enforcement — `../` traversal, absolute paths outside roots,
      symlink escape → rejected with error result.
- [x] RED: read/write/list round-trip inside a temp root; write outside →
      rejected; size caps.
Then implement `Services/FileSystem/`: allowed roots = app container +
user-picked directories (security-scoped bookmarks, iOS) / user-picked
folders (macOS); ops list/read/write with caps. No new logging of names.
Gate: suite green + drift-guard tests pass. **DONE (2026-12-12)** — service
+ 7 security tests; user-picked-root wiring lands with the Phase 5 picker.

### Phase 4 — generate_image tool  *(parallelizable after Phase 1)*
- [x] RED: availability gate — tool absent when `ImagePlayground`
      unavailable (`#if canImport` + iOS 18.2+/macOS 15.2+ check); prompt
      sanitization; output saved to container; attachment follows existing
      inline-copy rules (downsized, metadata stripped).
- [ ] Generation itself: **manual verification list** (no simulator path) —
      hand back "what to open and what should be true". *(Concrete
      `ImageGenerating` wiring deferred to Phase 6; the testable seam —
      `ImageGenerating` protocol, gate, sanitiser, save/error paths — ships
      now with 7 tests.)*
Gate: suite green. **SEAM DONE (2026-12-12).**

### Phase 5 — integration & UI
- [x] Per-chat tool toggle (default OFF for hosted lane — hidden; visible
      for custom/gateway engines that declare tools), first-use consent
      sheet per tool, transcript activity rows, settings row.
      *(Done 2026-12-14 in cbb78c1 and caef224.)*
- [x] `FeatureFlags.localAgentToolsEnabled` (pattern: `notesEnabled`);
      QA launch-arg flags in `QA/DebugFlags.swift` (two-gate pattern).
      *(Shipped 2026-12-12; consumed by the Phase 5 wiring below.)*
- [x] Ledger instrumentation for hops (Phase 1 rule).
      *(Done 2026-12-23 in 0ef9ad5.)*
Gate: full suite + build. *(Flags done; toggle/consent/activity/settings UI +
ledger wiring remain.)*

### Phase 6 — hardening & handback
- [ ] `scripts/` guards pass; full iOS suite green (read the log:
      `** TEST SUCCEEDED **` + `Executed N tests, with 0 failures`).
- [ ] Human-verification checklist (UI has no test target by decision).
- [ ] spec.md / docs delta committed if Phase 0 approved.

## Risks

- **Wire shape drift** between the two parsers → lockstep change + drift test.
- **Small engines emit malformed tool JSON** → every call bounded, errors are
  tool results not crashes; cap hops.
- **Privacy story** → DDG is a new outbound destination; spec update is not
  optional.
- **Boundary change** → Phase 0 sign-off before any code.

## Resume protocol

1. Read this file; find the first unchecked box.
2. Its phase's gate defines "done"; never skip a gate.
3. Parallel phases (2–4) run in separate worktrees; Phase 1 is serial.