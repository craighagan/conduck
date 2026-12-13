// SPDX-License-Identifier: Apache-2.0

// Conduck
// BargeInPolicyTests.swift
//
// Locks the pure "should we cut off the spoken reply?" decision for barge-in.
// The policy holds no audio state, so every rule — the grace window, fire-once
// per reply, and the reset on reply start/stop — is unit-testable without a
// microphone. The monitor that feeds it (BargeInMonitor) and the session
// category it triggers are device-QA territory; this is the testable core.

import XCTest
@testable import Conduck

final class BargeInPolicyTests: XCTestCase {

    // MARK: - Grace window

    func testNoBargeInBeforeAReplyHasStarted() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 5.0))
    }

    func testNoBargeInDuringTheGraceWindow() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 10.0)
        // Onset 0.30s in — inside the window, echo canceller still converging.
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 10.30))
    }

    func testBargeInAfterTheGraceWindow() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 0.0)
        // Onset 0.4s in — clearly past the 0.35s window. (Values chosen to avoid
        // floating-point boundary noise; the window is a heuristic, not an
        // exact-boundary contract.)
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 0.4))
    }

    func testBargeInWellAfterTheGraceWindow() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 10.0)
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 12.0))
    }

    // MARK: - Fires once per reply

    func testOnlyTheFirstOnsetAfterTheWindowBargesIn() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 10.0)
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 10.4))
        // A second onset during the same reply must not re-trigger.
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 10.5))
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 11.0))
    }

    // MARK: - Reset semantics

    func testReplyDidStopReArmsThePolicy() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 10.0)
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 10.4))

        policy.replyDidStop()
        // After stopping, an onset must not barge in until a new reply starts.
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 10.5))
    }

    func testANewReplyRestartsTheGraceWindow() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        policy.replyDidStart(at: 10.0)
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 10.4))
        policy.replyDidStop()

        // A brand-new reply re-arms: onset inside its own window is ignored.
        policy.replyDidStart(at: 20.0)
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 20.1))
        XCTAssertTrue(policy.shouldBargeIn(onsetAt: 20.4))
    }

    func testOnsetBeforeReplyStartIsIgnoredEvenAfterWindow() {
        var policy = BargeInPolicy(graceWindow: 0.35)
        // Onset recorded before any reply started, then a reply begins later.
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 1.0))
        policy.replyDidStart(at: 5.0)
        XCTAssertFalse(policy.shouldBargeIn(onsetAt: 5.1))
    }
}