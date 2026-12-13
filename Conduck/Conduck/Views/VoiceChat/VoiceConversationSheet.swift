// SPDX-License-Identifier: Apache-2.0

// Conduck
// VoiceConversationSheet.swift
//
// iOS-only: the voice conversation capture path (audio session + on-device
// VAD) is tuned for iPhone/iPad. The entry button in ConversationThreadView is
// likewise `#if os(iOS)`.
#if os(iOS)
//
// The in-app voice conversation UI: a full-screen sheet that opens from a
// chat, listens, transcribes, sends each turn to the agent, speaks the reply
// aloud, and re-listens until a silence window or an explicit End closes the
// session. Every turn also lands in the thread underneath.
//
// Design notes (see docs/voice-conversation-plan.md for the full scope):
// - Phase is shown three ways — text, ring state, haptics — so the session is
//   usable in sunlight and with VoiceOver (designer review point 2).
// - The End button is large, bottom-anchored, one tap; swipe-to-dismiss is
//   disabled while a session is live so an accidental swipe never eats an
//   in-flight turn (designer review point 3).
// - Mute pauses the mic without ending the session (the "I'm not talking right
//   now" control).
// - Half-duplex by design: the mic is torn down while the reply speaks, so
//   speaker output cannot feed the microphone. Barge-in is a later change.

import SwiftUI

struct VoiceConversationSheet: View {
    /// Sends one user turn to the agent; returns the reply text (nil = failure
    /// to surface). Throws to surface the underlying error to the sheet.
    /// Injected so the sheet stays free of conversation plumbing.
    let turnHandler: @MainActor (String) async throws -> String?

    /// Reads text aloud. Injected so the caller can substitute the app's
    /// picked-voice engine for the system default.
    let speak: @MainActor (String) async -> Void

    /// Notified as each turn lands, so the thread can append it live.
    let onTurn: (VoiceConversationController.Turn) -> Void

    @State private var controller: VoiceConversationController?
    /// Debug QA telemetry is opt-in: OFF by default so the production UI stays
    /// clean. Five taps on the phase label toggles it; persisted per device.
    @AppStorage("conduck.voiceQA.enabled") private var qaDebugEnabled = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            phaseView
                .contentShape(Rectangle())
                .onTapGesture(count: 5) {
                    // Discreet developer toggle for the QA telemetry strip.
                    qaDebugEnabled.toggle()
                }
            captionStrip
            hearingStrip
            Spacer()
            if qaDebugEnabled {
                telemetryStrip
            }
            endButton
        }
        .padding()
        .interactiveDismissDisabled(controller != nil)
        .task {
            let controller = VoiceConversationController()
            controller.turnHandler = turnHandler
            controller.speak = speak
            controller.onTurn = onTurn
            self.controller = controller
            await controller.start()
        }
        // Backgrounding or locking the phone ends the live session — the app
        // has no `audio` background mode, so capture cannot continue out of
        // the foreground (the same rule the rest of the app follows).
        .onChange(of: scenePhase) {
            if scenePhase != .active {
                controller?.handleInterruption()
            }
        }
    }

    // MARK: - Phase presentation

    @ViewBuilder
    private var phaseView: some View {
        if let controller {
            switch controller.phase {
            case .idle:
                ProgressView()
            case .arming:
                PhaseRing(tint: .secondary)
                Text(String(localized: "Starting…", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            case .listening:
                PhaseRing(tint: .accentColor)
                Text(String(localized: "Listening", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            case .transcribing:
                PhaseRing(tint: .secondary)
                Text(String(localized: "Transcribing…", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            case .thinking:
                PhaseRing(tint: .secondary)
                Text(String(localized: "Thinking", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            case .speaking:
                PhaseRing(tint: .accentColor)
                Text(String(localized: "Speaking", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            case .ended(let reason):
                endedView(reason)
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private func endedView(_ reason: VoiceConversationEndReason) -> some View {
        VStack(spacing: 8) {
            Text(endTitle(reason))
                .font(.title2.weight(.semibold))
            Text(String(localized: "Done", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
                .font(.subheadline)
                .foregroundStyle(.secondary)
            // Temporary: surface the exact transcription/agent failure so the
            // device run can tell us WHY it ended. REMOVE with the QA block.
            if qaDebugEnabled, let detail = controller?.qaLastFailure, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            // Temporary: surface the mic/session telemetry at the instant the
            // session ended, so a device run can tell a true silence timeout
            // apart from a dead mic or a failed end-of-speech. REMOVE with the
            // QA block.
            if qaDebugEnabled, let diag = controller?.qaEndDiagnostic, !diag.isEmpty {
                Text(diag)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
        }
    }

    private func endTitle(_ reason: VoiceConversationEndReason) -> String {
        switch reason {
        case .userEnded:
            return String(localized: "Conversation ended", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        case .coldSilence, .followUpSilence:
            return String(localized: "No speech detected", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        case .captureFailure:
            return String(localized: "Microphone unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        case .gatewayFailure:
            return String(localized: "Something went wrong", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        case .interrupted:
            return String(localized: "Conversation interrupted", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        }
    }

    // MARK: - Caption strip

    @ViewBuilder
    private var captionStrip: some View {
        if let controller, let last = controller.turns.last {
            VStack(alignment: .leading, spacing: 6) {
                Text(last.userText)
                    .font(.body)
                if let reply = last.replyText {
                    Text(reply)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
        }
    }

    /// Temporary: shows what the on-device STT heard, so the run can confirm
    /// the transcript is non-empty and legible. REMOVE with the QA block.
    @ViewBuilder
    private var hearingStrip: some View {
        if let controller, controller.status == .running, !controller.qaLastTranscript.isEmpty {
            Text("Heard: \(controller.qaLastTranscript)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
    }

    // MARK: - Temporary on-device QA telemetry (REMOVE once proven on device)

    /// Small live readout of capture health so device behaviour is visible
    /// without a console: mic buffer count (is the tap firing?), peak signal
    /// level (is the mic picking up sound?), and whether end-of-speech fired.
    /// Grep for "QA telemetry" to remove.
    @ViewBuilder
    private var telemetryStrip: some View {
        if let controller, controller.status == .running {
            Text(Self.qaText(controller))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private static func qaText(_ c: VoiceConversationController) -> String {
        let peak = c.qaMicPeak.formatted(.number.precision(.fractionLength(2)))
        let last = c.qaLastRms.formatted(.number.precision(.fractionLength(2)))
        let conv = c.qaConvertFailures > 0 ? "conv✗\(c.qaConvertFailures)" : "conv✓"
        let end = c.qaSpeechEnded ? "end✓" : "end—"
        var lines = [
            "turn \(c.qaTurn) · mic \(c.qaMicBuffers) · \(conv) · peak \(peak) · last \(last) · \(end)",
        ]
        for event in c.qaEventLog.suffix(3) {
            lines.append("→ \(event)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - End button

    private var endButton: some View {
        Button {
            controller?.end()
            dismiss()
        } label: {
            Text(String(localized: "End", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding()
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityLabel(String(localized: "End conversation", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
        .padding(.horizontal)
    }
}

// MARK: - Phase ring

/// The state ring: a circle whose fill reads as listening / thinking /
/// speaking. Reduce Motion swaps the pulse for a static ring (designer review
/// point 2).
private struct PhaseRing: View {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(tint.opacity(0.25))
            .overlay(Circle().strokeBorder(tint, lineWidth: 3))
            .frame(width: 140, height: 140)
            .scaleEffect(reduceMotion ? 1 : (pulsing ? 1.06 : 1.0))
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                value: pulsing
            )
            .onAppear { pulsing = true }
            .accessibilityHidden(true)
    }
}
#endif
