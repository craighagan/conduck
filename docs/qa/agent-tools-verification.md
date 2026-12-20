# Agent Tools — Human Verification Checklist

The on-device agent-tools lane has no UI test target, so every item below is a
manual check. Nothing here has been run or claimed to pass: this file is the
list a person executes, and each box stays unchecked until a human verifies it
on a build. Where an item and the code disagree, the behavior in this list is
what was intended; note the discrepancy in the run record rather than
"fixing" the expectation on the fly.

Scope of the lane being checked (see `docs/agent-tools-plan.md`): iPhone/iPad
conversations with a self-hosted or custom gateway may opt in to on-device
tools; hosted gateways (OpenRouter) never get them; other surfaces and the two
deferred tools stay dark until their own tasks land.

## Setup for every item

1. [ ] Build the app to an iPhone simulator in Debug with QA mode enabled:
   launch with `-ConduckQAMode` plus the gateway URL/token arguments from
   `docs/qa/qa-mode.md`. The red `QA MODE` banner must be visible — it is the
   activation signal.
2. [ ] Note before starting: an unsigned simulator build cannot write the
   Keychain, so a stored gateway will not persist across launches. QA mode
   seeds config in memory for exactly this reason; anything that depends on a
   persisted credential is out of scope here.

## Item 1 — Per-chat sparkle toggle visibility and default

- Start: a fresh install launched with the setup above.
- Do: open a new chat bound to a self-hosted or custom gateway, then open a
  new chat bound to a hosted (OpenRouter) gateway. Look at the composer for
  the sparkle tool toggle in each.
- Should be true:
  - [ ] The hosted (OpenRouter) chat shows NO sparkle toggle.
  - [ ] The self-hosted/custom-gateway chat shows the sparkle toggle.
  - [ ] In a new chat the toggle defaults to off (muted, "Agent tools off").

## Item 2 — Consent prompt on first opt-in, no re-prompt after consent

- Start: the self-hosted/custom chat from Item 1 with the toggle off.
- Do: turn the sparkle toggle on; cancel the prompt if it appears; turn it on
  again and allow; then open a second self-hosted chat and turn tools on there.
- Should be true:
  - [ ] First opt-in raises a consent prompt (title "Allow agent tools?").
  - [ ] Cancelling leaves tools off — the toggle returns to/muted state and the
    next turn carries no tools.
  - [ ] Allowing turns tools on for that chat.
  - [ ] The second chat does NOT re-prompt: consent was already granted, so the
    toggle turns on directly.

## Item 3 — Settings master switch

- Start: any conversation; the app freshly installed (or with defaults).
- Do: open Settings > Personal AI and find the agent-tools master switch; then
  turn it off while a chat toggle is on, and send a message that would use a
  tool.
- Should be true:
  - [ ] The master switch is present under Settings > Personal AI.
  - [ ] It defaults to on.
  - [ ] With it off, new turns run single-hop (no tool use) even where the
    per-chat toggle is on.

## Item 4 — Transient "searched" activity row

- Start: a self-hosted/custom chat with tools opted in and consented (Item 2
  completed), master switch on.
- Do: send a message that makes the model search; watch the transcript while
  the turn runs, then quit and relaunch the app and reopen the conversation.
- Should be true:
  - [ ] While the turn runs, a transient "searched" activity row appears in
    the transcript.
  - [ ] After relaunch (and reopening the thread) the row is gone — activity
    rows are never persisted.

## Item 5 — Cancel during a tool turn

- Start: same as Item 4.
- Do: send a message that triggers a tool call, then tap Stop/cancel while the
  turn is in flight. Observe what happens next without further input.
- Should be true:
  - [ ] The turn stops.
  - [ ] A Try Again affordance is offered for the cancelled turn.
  - [ ] Nothing re-sends by itself — no automatic retry, no new turn without
    an explicit tap.

## Item 6 — Other surfaces never advertise tools

- Start: a Mac (or Mac simulator) build, an Apple Watch pairing of the same
  conversation, and the CarPlay surface, all synced to a conversation that had
  tools opted in on iPhone.
- Do: open the conversation on each surface and inspect its composer/UI for any
  tool toggle or tool advertisement; send a message from each if feasible.
- Should be true:
  - [ ] Mac shows no tool toggle or tool advertisement.
  - [ ] Apple Watch shows no tool toggle or tool advertisement.
  - [ ] CarPlay shows no tool toggle or tool advertisement.
  - (Watch/CarPlay on simulator are best-effort per `qa-mode.md`; accept a log
    breadcrumb as evidence.)

## Item 7 — `generate_image` and `file_system` not offered

- Start: any opted-in iPhone conversation from Items 1–4.
- Do: inspect the tools actually advertised to the model on the wire (or the
  registry contents via diagnostics) during a tool-enabled turn.
- Should be true:
  - [ ] `generate_image` is NOT offered yet (its wiring lands with Task 5).
  - [ ] `file_system` is NOT offered yet (it lands with Task 5, behind an
    owner decision).