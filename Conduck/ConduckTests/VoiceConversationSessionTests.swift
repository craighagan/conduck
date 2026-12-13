// SPDX-License-Identifier: Apache-2.0

// Conduck
// VoiceConversationSessionTests.swift
//
// Locks the phase machine of the in-app voice conversation loop. The machine
// is the whole decision-making surface of the feature: the controller only
// performs the effects these tests assert, so every rule that matters — arm
// before listen, retry-once on an empty transcript, cold vs. follow-up silence
// reasons, idempotent ending, events-after-end ignored — is pinned here rather
// than in a UI test on a device with a microphone.
//
// The happy-path sequence test doubles as the contract for the controller: it
// walks one complete exchange and back, asserting the phase and the effect
// list at every step.

import XCTest
@testable import Conduck

final class VoiceConversationSessionTests: XCTestCase {

    // MARK: - Starting

    func testStartArmsTheSession() {
        var session = VoiceConversationSession()
        let (phase, effects) = session.handle(.start)
        XCTAssertEqual(phase, .arming)
        XCTAssertEqual(effects, [.armAudioAndCapture])
    }

    func testAudioArmedOpensTheMicrophone() {
        var session = VoiceConversationSession()
        session.handle(.start)
        let (phase, effects) = session.handle(.audioArmed)
        XCTAssertEqual(phase, .listening)
        XCTAssertEqual(effects, [.rearmMicrophone])
    }

    // MARK: - One complete exchange

    func testOneCompleteExchange() {
        var session = VoiceConversationSession()
        XCTAssertEqual(session.handle(.start).0, .arming)

        session.handle(.audioArmed)

        let (_, captureEffects) = session.handle(.endOfSpeech)
        XCTAssertEqual(session.phase, .transcribing)
        XCTAssertEqual(captureEffects, [.stopCaptureAndTranscribe])

        let (_, sendEffects) = session.handle(.transcriptReady("what time is it"))
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(sendEffects, [.sendTranscriptToAgent("what time is it")])

        let (_, speakEffects) = session.handle(.replyReady("It is three o'clock."))
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(speakEffects, [.speak("It is three o'clock.")])

        // The reply ends; the microphone re-arms for a follow-up.
        let (_, rearmEffects) = session.handle(.speechFinished)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(rearmEffects, [.rearmMicrophone])
    }

    // MARK: - The loop closes

    func testASecondExchangeRunsOnTheSameSession() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("first"))
        session.handle(.replyReady("first reply"))
        session.handle(.speechFinished)

        // Back in listening: a follow-up turn starts exactly like the first.
        session.handle(.endOfSpeech)
        XCTAssertEqual(session.phase, .transcribing)
        session.handle(.transcriptReady("second"))
        XCTAssertEqual(session.phase, .thinking)
        session.handle(.replyReady("second reply"))
        XCTAssertEqual(session.phase, .speaking)
    }

    // MARK: - Empty transcript retries once, then signs off

    func testFirstEmptyTranscriptRetries() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        let (phase, effects) = session.handle(.transcriptReady("   "))
        XCTAssertEqual(phase, .listening)
        XCTAssertEqual(effects, [.rearmMicrophone])
    }

    func testTwoEmptyTranscriptsInARowEndTheSession() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady(""))
        session.handle(.endOfSpeech)
        let (phase, effects) = session.handle(.transcriptReady(""))
        XCTAssertEqual(phase, .ended(.followUpSilence))
        XCTAssertEqual(effects, [.deactivateAudioSession])
    }

    func testAWorkedTurnResetsTheEmptyRun() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady(""))   // empty #1
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("ok")) // a real turn resets the run
        session.handle(.replyReady("reply"))
        session.handle(.speechFinished)
        session.handle(.endOfSpeech)
        // This empty is the FIRST of its run again — it must retry, not end.
        let (phase, _) = session.handle(.transcriptReady(""))
        XCTAssertEqual(phase, .listening)
    }

    func testAnEmptyTranscriptOfOnlyWhitespaceIsStillEmpty() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        let (phase, _) = session.handle(.transcriptReady("\n\t "))
        XCTAssertEqual(phase, .listening)
    }

    // MARK: - Silence windows

    func testSilenceBeforeAnyExchangeIsAColdSilence() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        let (phase, effects) = session.handle(.silenceTimeout)
        XCTAssertEqual(phase, .ended(.coldSilence))
        XCTAssertEqual(effects, [.deactivateAudioSession])
    }

    func testSilenceAfterACompletedExchangeIsAFollowUpSilence() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("hi"))
        session.handle(.replyReady("hello"))
        session.handle(.speechFinished)
        let (phase, _) = session.handle(.silenceTimeout)
        XCTAssertEqual(phase, .ended(.followUpSilence))
    }

    // MARK: - Failures end the session exactly once

    func testTranscriptFailureEndsTheSession() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        let (phase, effects) = session.handle(.transcriptFailed("stt down"))
        XCTAssertEqual(phase, .ended(.gatewayFailure))
        XCTAssertEqual(effects, [.deactivateAudioSession])
    }

    func testReplyFailureEndsTheSession() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("hi"))
        let (phase, effects) = session.handle(.replyFailed("agent down"))
        XCTAssertEqual(phase, .ended(.gatewayFailure))
        XCTAssertEqual(effects, [.deactivateAudioSession])
    }

    // MARK: - Interruption from every active phase

    func testInterruptionFromEveryActivePhaseEndsTheSession() {
        // arming
        var s1 = VoiceConversationSession()
        s1.handle(.start)
        XCTAssertEqual(s1.handle(.interrupted).0, .ended(.interrupted))

        // listening
        var s2 = VoiceConversationSession()
        s2.handle(.start)
        s2.handle(.audioArmed)
        XCTAssertEqual(s2.handle(.interrupted).0, .ended(.interrupted))

        // transcribing
        var s3 = VoiceConversationSession()
        s3.handle(.start)
        s3.handle(.audioArmed)
        s3.handle(.endOfSpeech)
        XCTAssertEqual(s3.handle(.interrupted).0, .ended(.interrupted))

        // thinking
        var s4 = VoiceConversationSession()
        s4.handle(.start)
        s4.handle(.audioArmed)
        s4.handle(.endOfSpeech)
        s4.handle(.transcriptReady("hi"))
        XCTAssertEqual(s4.handle(.interrupted).0, .ended(.interrupted))

        // speaking
        var s5 = VoiceConversationSession()
        s5.handle(.start)
        s5.handle(.audioArmed)
        s5.handle(.endOfSpeech)
        s5.handle(.transcriptReady("hi"))
        s5.handle(.replyReady("yo"))
        XCTAssertEqual(s5.handle(.interrupted).0, .ended(.interrupted))
    }

    // MARK: - User ends from every active phase, and ending is idempotent

    func testUserEndFromEveryActivePhase() {
        var s1 = VoiceConversationSession()
        s1.handle(.start)
        XCTAssertEqual(s1.handle(.userEnded).0, .ended(.userEnded))

        var s2 = VoiceConversationSession()
        s2.handle(.start)
        s2.handle(.audioArmed)
        XCTAssertEqual(s2.handle(.userEnded).0, .ended(.userEnded))

        var s3 = VoiceConversationSession()
        s3.handle(.start)
        s3.handle(.audioArmed)
        s3.handle(.endOfSpeech)
        s3.handle(.transcriptReady("hi"))
        s3.handle(.replyReady("yo"))
        XCTAssertEqual(s3.handle(.userEnded).0, .ended(.userEnded))
    }

    func testEventsAfterEndAreIgnored() {
        var session = VoiceConversationSession()
        session.handle(.start)
        let (ended, effects) = session.handle(.userEnded)
        XCTAssertEqual(ended, .ended(.userEnded))
        XCTAssertEqual(effects, [.deactivateAudioSession])

        // A second End, or an interruption landing after the session closed,
        // must not emit another deactivation.
        for event in [VoiceConversationEvent.userEnded, .interrupted, .start, .silenceTimeout] {
            let (phase, lateEffects) = session.handle(event)
            XCTAssertEqual(phase, .ended(.userEnded))
            XCTAssertEqual(lateEffects, [])
        }
    }

    // MARK: - Irrelevant events are ignored

    func testIrrelevantEventsDoNothing() {
        var session = VoiceConversationSession()
        // Nothing started: an end-of-speech cannot happen.
        let (phase, effects) = session.handle(.endOfSpeech)
        XCTAssertEqual(phase, .idle)
        XCTAssertEqual(effects, [])

        // Mid-flight: a reply while listening is not something that occurs.
        session.handle(.start)
        session.handle(.audioArmed)
        let (listening, lateEffects) = session.handle(.transcriptReady("hi"))
        XCTAssertEqual(listening, .listening)
        XCTAssertEqual(lateEffects, [])
    }

    // MARK: - Barge-in

    func testBargeInDuringSpeechCutsPlaybackAndRearms() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("stop"))
        session.handle(.replyReady("ok, stopping"))
        XCTAssertEqual(session.phase, .speaking)

        // The user talks over the reply: playback is cut and the mic re-arms so
        // the interruption is captured as its own turn.
        let (phase, effects) = session.handle(.bargeIn)
        XCTAssertEqual(phase, .listening)
        XCTAssertEqual(effects, [.interruptSpeech, .rearmMicrophone])
    }

    func testABargedInTurnRunsToCompletionOnTheSameSession() {
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("first"))
        session.handle(.replyReady("first reply"))
        session.handle(.bargeIn)

        // The interruption is a normal turn from here: end-of-speech, transcript,
        // reply, and the loop closes again.
        session.handle(.endOfSpeech)
        XCTAssertEqual(session.phase, .transcribing)
        session.handle(.transcriptReady("actually wait"))
        XCTAssertEqual(session.phase, .thinking)
        session.handle(.replyReady("what?"))
        XCTAssertEqual(session.phase, .speaking)
    }

    func testBargeInIsIgnoredOutsideSpeech() {
        var session = VoiceConversationSession()
        // Before the session starts there is nothing to interrupt.
        let (idle, idleEffects) = session.handle(.bargeIn)
        XCTAssertEqual(idle, .idle)
        XCTAssertEqual(idleEffects, [])

        // While listening, the system is already listening — a barge-in is not a
        // meaningful event and must not cut anything.
        session.handle(.start)
        session.handle(.audioArmed)
        let (listening, listeningEffects) = session.handle(.bargeIn)
        XCTAssertEqual(listening, .listening)
        XCTAssertEqual(listeningEffects, [])

        // While thinking, the reply has not been spoken yet — nothing to cut.
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("hi"))
        XCTAssertEqual(session.phase, .thinking)
        let (thinking, thinkingEffects) = session.handle(.bargeIn)
        XCTAssertEqual(thinking, .thinking)
        XCTAssertEqual(thinkingEffects, [])
    }

    func testBargeInThenInterruptionStillEndsTheSession() {
        // A barge-in returns to listening; a subsequent system interruption from
        // listening must still end the session exactly once.
        var session = VoiceConversationSession()
        session.handle(.start)
        session.handle(.audioArmed)
        session.handle(.endOfSpeech)
        session.handle(.transcriptReady("stop"))
        session.handle(.replyReady("ok"))
        session.handle(.bargeIn)
        XCTAssertEqual(session.phase, .listening)

        let (phase, effects) = session.handle(.interrupted)
        XCTAssertEqual(phase, .ended(.interrupted))
        XCTAssertEqual(effects, [.deactivateAudioSession])
    }
}