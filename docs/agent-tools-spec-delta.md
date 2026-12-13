# Spec delta — agent tools (draft for review)

Status: **not merged.** Phase 0 of `agent-tools-plan.md`. Nothing here edits
`spec.md` until the boundary move below is approved. Each block is proposed
text in the document's voice; "Lands" says where it goes. Rules honored: no
numbers (constant names instead), every rejected alternative written down,
one file's worth of truth per sentence.

---

## 1. The boundary move

Lands: a new decision under "The decisions", beside "One request, one
complete JSON body".

### The device runs tools, and only for an engine the user declared tool-capable

Conduck has been a thin client throughout: the agent runtime — the tool-call
loop, the file system, the long-running jobs — belongs to the user's gateway,
and the device sends text and receives text. This moves that boundary for one
lane, and only one.

A custom OpenAI-compatible endpoint — or a built-in gateway the user has
declared tool-capable — may run its tool loop on the device. Its requests
carry a declared `tools` array; a reply that carries `tool_calls` is executed
against a local allow-list; results go back as `tool` messages and the request
is re-issued until the model produces final text. The loop adds no wire state:
every hop is a complete client-owned body, and the on-device conversation
store stays the authority.

**Why one lane and not every lane:** the people who need this are the ones
running their own engine at home, where no gateway-side runtime exists to hold
tools and the alternative is a feature locked behind standing up a server. The
hosted lane stays visibly second-class — chat-only, no tools, no loop — for
the reason the on-ramp decision already gives.

The confirmation here binds, unlike the client-side one the transcript decision
rejects: authority lives on the same device as the confirmation. Each tool is
still confirmed by the user on first use, revocable, and the transcript names
what ran — a record of what the app was allowed to touch, not a guard on a door
the authority does not pass through.

**Rejected:** a general agent runtime for every engine — the hosted lane would
inherit tools and stop being an on-ramp; probing for tool support from status
or body — capability is declared per engine, per the no-probe rule; tool
execution on custom gateways — the user's own engine is precisely where no
runtime exists to hold them.

## 2. Hands-free surfaces never run tools

Lands: inside the decision above, plus a line under "Where the surfaces
differ".

Tool execution is confined to the in-app chat surface. Headless quick capture,
the Watch, and CarPlay turns keep the one-hop, tool-less shape: a background
upload task buffers exactly one body, and a loop would need one task per hop
across suspension. The transcript decision's rejection of "review before a
transcript reaches a tool-capable agent" stands unchanged — those surfaces
still dispatch without review, and they still reach no local tool.

## 3. A hop is not a retry

Lands: beside the gateway-hop decision.

A tool turn is at most `Constants.kToolsHopsPerTurn` sequential requests. A
hop is never presented as a retry and the never-silent-retry invariant stands:
a failed hop fails the turn, offers Try Again, and nothing re-sends on its own.
The ledger rule is unchanged: a tool turn is one dispatch — one content-free
record, instrumented in the same change.

## 4. Web search is a fourth destination

Lands: edit to "Data, secrets, and what leaves the device".

The enumeration "exactly three destinations" becomes "exactly four when the
user has enabled a search provider, three when they have not". The search
provider is user-chosen and user-paid like the others. What leaves: the query
text the model asked for, and the user's network identity, as seen by any web
service. "No server of ours" is unchanged — the provider is a third party, in
the same row as the speech provider.

## 5. Tool text is wire text

Lands: near the ledger's content-free constraint and the logging rule.

Tool-call arguments, search results, and any generated content re-entering the
model are untrusted wire input: bounded length, control and bidirectional
characters rejected, on the ledger's precedent. File names, URLs, and search
text never appear in a log at any level — `LoggingPrivacyDriftGuardTests`
scans source for it. Generated images leave as ordinary attachments: the
inline copy downsized with metadata stripped.

---

## What does not change

- Existing engines see byte-identical requests: `tools` is omitted when the
  engine does not declare it, and the golden shapes do not move.
- The frozen `[Conduck file transfer]` outbox lines, and the conduck-connect
  surface: tools-shaped requests are additive there; changing an existing
  accepted shape still needs an issue on both repos.
- The turn shape — one request, one complete body, client-owned history. The
  loop re-issues that shape; it does not replace it.
</parameter>