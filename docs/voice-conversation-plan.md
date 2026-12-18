# In-chat voice conversation — scope, review, plan

Status: **scoped + panel-reviewed; implementation started — session/barge-in/sheet UI landed in commit 818371e.**
Date: 2026-10-05. Branch: `main`.

## Goal

A hands-free, continuous voice conversation **inside a chat** on iPhone/iPad —
no CarPlay, no per-utterance tap. One button opens a focused voice session:
the app listens, transcribes, sends to the agent, speaks the reply aloud, and
re-listens. Every spoken turn also lands in the thread as a normal message.

## Why not just CarPlay

The CarPlay scene is the only continuous loop in the app today, and it is
gated behind Apple's per-team entitlement — community builds never activate
it. Everything needed (VAD, end-of-speech policy, converse hop, reply voice
with silent-pick watchdog) already exists as platform-neutral or iOS-only code
that is *not* CarPlay-bound. This feature reuses that machinery behind a new,
entitlement-free in-app surface.

## Non-goals (v1)

- Wake word / always-on listening (battery, privacy, review risk).
- Watch, Mac, or CarPlay changes.
- In-session gateway switching (uses the conversation's current backend).
- Streaming partial transcripts (server STT returns final transcript at
  end-of-speech, same as CarPlay; live partials would need a streaming STT
  provider).
- Barge-in (interrupting TTS by speaking). v1 is half-duplex: mic is muted
  while the reply speaks; a tap interrupts the speech and resumes listening.

## UX

### Entry
- A dedicated **voice-mode button** in the conversation UI (composer trailing
  cluster), visually distinct from the dictation mic (which means "transcribe
  into the composer"). First launch shows a one-time hint.
- Tapping opens a focused **full-screen voice sheet** over the chat.

### During the session
- Large state ring with redundant text + haptics: **Listening** (pulses with
  mic level), **Thinking** (STT + agent in flight), **Speaking** (reply read
  aloud, reply text shown beneath).
- A live caption strip: last user line + agent reply, so the session is not
  "blind" voice. The thread underneath updates as turns land.
- Always-reachable **End** button (one-handed, bottom). **Mute** pauses the
  mic without ending. Tapping while Speaking interrupts speech → Listening.
- Accessibility: VoiceOver phase announcements, Dynamic Type, Reduce Motion
  swaps the ring for static text, haptics optional.

### Ending
- End button, silence timeout (initial ~15 s cold, ~10–20 s follow-up), call
  or route interruption, backgrounding/lock. Audio route deactivates
  **exactly once** on every terminal path. Turns already sent stay in the
  thread.

## Behavior contract (engineering)

- **Reuse, don't fork.** The CarPlay loop stays untouched. New
  `VoiceConversationController` (iOS, `@MainActor`) reuses the pure pieces:
  `CarPlayVADPolicy`, `SpeechCorroborationGate`, `EndOfSpeechDetector` +
  `FluidAudioVadManager`, the fixed-format tap pattern, the converse-hop
  mechanics, and `ReplyVoice`/`ThreadSpeaker` for speech-out.
- **Phase machine is pure.** `VoiceConversationSession` is a testable struct
  (phase + event → phase + effects); the controller is a thin adapter that
  performs effects (audio, network, speech).
- **Audio session:** `.playAndRecord` + `.voiceChat` + `.defaultToSpeaker` +
  `.allowBluetoothHFP` (echo cancellation, AirPods/car HFP). Single
  activation per session; no category swap mid-session.
- **Interruptions:** call/Siri interruption ends the session; route change
  re-evaluates output. Backgrounding ends the session (no `audio` background
  mode — foreground-only, matches the existing app rule).
- **Speech-out:** agent replies use the user's picked voice via the existing
  watchdog (silent pick → default voice, never silence); fixed acks ("Done.",
  errors, sign-off) use the device-language default voice, never the picked
  voice (no watchdog on those strings).

## Panel review

Reviewed as a senior UI designer, a software engineer, and a ten-year-old.
Pushback and the changes it produced:

1. **Designer — "a toggle is ambiguous."** The capture mic already means
   "dictate into the composer"; a persistent on/off toggle would collide with
   it and hide state. → *Changed:* a dedicated entry **button** that opens a
   mode (full-screen sheet), with an explicit End inside. Not a settings
   toggle; it is a per-conversation action.
2. **Designer — "state must be unmistakable."** A ring alone fails in sunlight
   and for VoiceOver. → *Changed:* redundant text phase + haptics + Dynamic
   Type + Reduce Motion fallback; live caption strip so users trust what was
   heard.
3. **Designer — "accidental end is worse than accidental stay."** → *Changed:*
   one-tap End that is large and bottom-anchored; swipe-to-dismiss is disabled
   mid-session; Mute (not End) is the "I'm not talking right now" control.
4. **Engineer — "don't fork the CarPlay service."** It is shipping and
   entitlement-coupled. → *Changed:* extract only the trivially-safe pure
   pieces; build a parallel controller; accept small duplication over risk to
   the car path.
5. **Engineer — "the phase machine must be pure."** → *Changed:* session state
   machine is a standalone testable struct; controller performs effects; audio
   path stays device-QA (noted in file header, like the rest of the repo).
6. **Ten-year-old — "can I just talk to it?"** → *Changed:* one obvious big
   button; the ring visibly reacts when it hears you; a big obvious STOP that
   never deletes the chat; words shown on screen; and yes — it can reply in
   the funny voice you picked in Settings.

## Implementation plan

- **Phase 0 (this pass):** plan doc + pure `VoiceConversationSession` state
  machine + unit tests.
- **Phase 1:** audit `CarPlayRecordingService` for the exact extraction
  boundary (read-only); confirm reusable symbols.
- **Phase 2:** `VoiceConversationController` (audio session, mic capture,
  VAD + corroboration, STT, converse hop, speak-out with watchdog).
- **Phase 3:** SwiftUI sheet UI + entry button + localization + haptics.
- **Phase 4:** interruptions, timeouts, backgrounding/interruption end,
  exactly-once route deactivation.
- **Phase 5:** guards, build, simulator test run, device QA checklist (mic
  requires a real device; unsigned-simulator keychain caveat applies).