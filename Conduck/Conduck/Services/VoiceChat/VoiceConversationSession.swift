// SPDX-License-Identifier: Apache-2.0

// Conduck
// VoiceConversationSession.swift
//
// The pure decision-making half of the in-app voice conversation loop (the
// iPhone/iPad surface; CarPlay keeps its own service). Like
// `CarPlayEmptyTurnPolicy` and `CarPlayVADPolicy`, this is deliberately free of
// platform imports and audio sessions: it is a phase machine plus a set of
// side-effect tokens, so the whole loop — arm, listen, transcribe, think,
// speak, re-arm, timeouts, empty turns, interruptions, failures — is testable
// without a microphone, a network, or a simulator audio session.
//
// The controller (not yet written) owns the real audio/network/speech objects
// and PERFORMS the effects this type emits; it never re-decides a transition.
//
// Phases, in order of a healthy session:
//
//   idle → arming → listening → transcribing → thinking → speaking → listening
//                                     ↑ (re-arm after each spoken reply)
//                                     ↑ (barge-in: the user talks over the reply)
//
// Terminal phase: `ended(reason)`. Ending is IDEMPOTENT — an event that
// arrives after the session ended is ignored, so a double-tap on End, or an
// interruption landing while the sign-off is already queued, cannot double-fire
// audio deactivation.
//
// Two rules inherited from the CarPlay session and kept identical on purpose:
//
//   1. An empty transcript is retried ONCE before the session signs off,
//      because a throat-clear or a provider that trimmed a short answer to
//      nothing should not end a live conversation (`maxConsecutiveEmptyTurns`).
//   2. The cold-start silence window and the follow-up silence window are the
//      same timeout shape but different reasons: the cold window covers "still
//      deciding what to ask", the follow-up window covers "done talking". The
//      reason matters because the sign-off line differs.

import Foundation

/// Where the in-app voice conversation loop is.
enum VoiceConversationPhase: Equatable, Sendable {
    /// Session not started. The sheet may be visible; nothing is armed.
    case idle
    /// Audio session activating and the capture engine starting. No microphone
    /// is hot yet; the user cannot be heard.
    case arming
    /// Microphone hot, waiting for corroborated speech and then trailing
    /// silence (end-of-speech).
    case listening
    /// End-of-speech fired. Recording is stopped and the audio is on its way to
    /// speech-to-text.
    case transcribing
    /// Transcript sent to the agent. Waiting for the reply.
    case thinking
    /// The reply is being read aloud. The microphone stays hot in a barge-in
    /// monitor (corroborated speech only — see `SpeechCorroborationGate`) so a
    /// single echo blip cannot cut the reply, but real speech can: a `bargeIn`
    /// event stops the synthesizer and returns to `listening`.
    case speaking
    /// Terminal. The session is over; audio is deactivated exactly once.
    case ended(VoiceConversationEndReason)
}

/// Why a voice conversation session ended.
enum VoiceConversationEndReason: Equatable, Sendable {
    /// The user ended the session deliberately.
    case userEnded
    /// No corroborated speech inside the cold-start window — the session never
    /// got off the ground.
    case coldSilence
    /// The microphone was re-armed after a spoken reply but no further speech
    /// arrived inside the follow-up window — the conversation is assumed done.
    case followUpSilence
    /// The microphone or capture pipeline failed.
    case captureFailure
    /// Speech-to-text or the agent round-trip failed.
    case gatewayFailure
    /// A system interruption: call, route loss, lock, or backgrounding.
    case interrupted
}

/// Events the session reacts to. Everything the outside world can do to the
/// loop.
enum VoiceConversationEvent: Equatable, Sendable {
    /// The user opened the session.
    case start
    /// The audio session is armed and the capture engine is running.
    case audioArmed
    /// Corroborated speech was followed by trailing silence: end-of-speech.
    case endOfSpeech
    /// Speech-to-text returned a transcript (possibly empty).
    case transcriptReady(String)
    /// Speech-to-text failed.
    case transcriptFailed(String)
    /// The agent replied.
    case replyReady(String)
    /// The agent round-trip failed.
    case replyFailed(String)
    /// The reply finished being read aloud.
    case speechFinished
    /// Corroborated speech was detected while the reply was being read aloud:
    /// the user is interrupting. Cut the playback and listen again.
    case bargeIn
    /// The user ended the session.
    case userEnded
    /// A silence window (cold or follow-up) expired with no corroborated
    /// speech.
    case silenceTimeout
    /// The microphone or capture pipeline failed to start or died mid-session.
    case captureFailed(String)
    /// A system interruption ended capture.
    case interrupted
}

/// Effects the controller must perform. The session emits them; it never
/// performs them itself.
enum VoiceConversationEffect: Equatable, Sendable {
    /// Activate the audio session and start the capture engine.
    case armAudioAndCapture
    /// Stop recording and hand the audio to speech-to-text.
    case stopCaptureAndTranscribe
    /// Send the transcript to the agent.
    case sendTranscriptToAgent(String)
    /// Read the given text aloud.
    case speak(String)
    /// Re-arm the microphone after a spoken reply (after the route-settle
    /// delay).
    case rearmMicrophone
    /// Stop the synthesizer mid-utterance (the user barged in).
    case interruptSpeech
    /// The session is over: deactivate the audio session. Emitted EXACTLY ONCE
    /// per session on every terminal path.
    case deactivateAudioSession
}

/// The pure phase machine.
struct VoiceConversationSession {

    /// Folds one event into the machine, returning the next phase plus the
    /// effects the controller must perform.
    mutating func handle(_ event: VoiceConversationEvent) -> (VoiceConversationPhase, [VoiceConversationEffect]) {
        switch (phase, event) {

        // ---- Starting ----------------------------------------------------
        case (.idle, .start):
            phase = .arming
            return (.arming, [.armAudioAndCapture])

        case (.arming, .audioArmed):
            phase = .listening
            return (.listening, [.rearmMicrophone])

        // ---- Listening → a turn -----------------------------------------
        case (.listening, .endOfSpeech):
            phase = .transcribing
            return (.transcribing, [.stopCaptureAndTranscribe])

        // ---- Transcribing → thinking ------------------------------------
        case (.transcribing, .transcriptReady(let text)):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyTurnsInARow += 1
                if emptyTurnsInARow >= Self.maxConsecutiveEmptyTurns {
                    phase = .ended(.followUpSilence)
                    return (.ended(.followUpSilence), [.deactivateAudioSession])
                }
                // Retry once: re-arm and listen again.
                phase = .listening
                return (.listening, [.rearmMicrophone])
            }
            emptyTurnsInARow = 0
            phase = .thinking
            return (.thinking, [.sendTranscriptToAgent(text)])

        // ---- Thinking → speaking ----------------------------------------
        case (.thinking, .replyReady(let text)):
            hasCompletedFirstExchange = true
            phase = .speaking
            return (.speaking, [.speak(text)])

        case (.speaking, .speechFinished):
            phase = .listening
            return (.listening, [.rearmMicrophone])

        // ---- Barge-in: the user talks over the reply ---------------------
        // Corroborated speech during playback cuts the reply and hands the
        // floor back. The microphone re-arms so the interruption itself is
        // captured and transcribed as its own turn.
        case (.speaking, .bargeIn):
            phase = .listening
            return (.listening, [.interruptSpeech, .rearmMicrophone])

        // ---- Silence windows ---------------------------------------------
        case (.listening, .silenceTimeout):
            let reason: VoiceConversationEndReason = hasCompletedFirstExchange ? .followUpSilence : .coldSilence
            phase = .ended(reason)
            return (.ended(reason), [.deactivateAudioSession])

        // ---- Failures ------------------------------------------------------
        case (.transcribing, .transcriptFailed), (.thinking, .replyFailed):
            phase = .ended(.gatewayFailure)
            return (.ended(.gatewayFailure), [.deactivateAudioSession])

        case (.arming, .captureFailed), (.listening, .captureFailed),
             (.transcribing, .captureFailed), (.thinking, .captureFailed),
             (.speaking, .captureFailed):
            phase = .ended(.captureFailure)
            return (.ended(.captureFailure), [.deactivateAudioSession])

        case (.listening, .interrupted), (.arming, .interrupted),
             (.transcribing, .interrupted), (.thinking, .interrupted),
             (.speaking, .interrupted):
            phase = .ended(.interrupted)
            return (.ended(.interrupted), [.deactivateAudioSession])

        // ---- User ends ------------------------------------------------------
        case (.idle, .userEnded), (.arming, .userEnded), (.listening, .userEnded),
             (.transcribing, .userEnded), (.thinking, .userEnded), (.speaking, .userEnded):
            phase = .ended(.userEnded)
            return (.ended(.userEnded), [.deactivateAudioSession])

        // ---- Everything else is ignored ------------------------------------
        default:
            return (phase, [])
        }
    }

    /// Current phase. Starts idle.
    private(set) var phase: VoiceConversationPhase = .idle

    /// Consecutive empty transcripts in this session. Reset by any non-empty
    /// transcript.
    private var emptyTurnsInARow = 0

    /// Whether the session has completed at least one exchange. Decides
    /// whether a silence timeout is a cold start or a finished conversation.
    private var hasCompletedFirstExchange = false

    /// Attempts allowed for a consecutive run of empty transcripts before the
    /// session signs off. Two: the first empty turn retries, the second ends —
    /// mirroring `CarPlayEmptyTurnPolicy`.
    static let maxConsecutiveEmptyTurns = 2
}