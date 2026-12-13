// SPDX-License-Identifier: Apache-2.0

//
// BargeInMonitor.swift
//
// Lets the user interrupt the spoken reply by speaking, instead of waiting for
// the half-duplex "mic is muted while the reply plays" v1 behavior.
//
// The controller's main capture pipeline is half-duplex: it is torn down while
// the reply speaks, so speaker output can't feed the microphone. Barge-in needs
// the microphone hot *during* playback, so this monitor runs its own lightweight
// capture (input tap -> 16 kHz mono Float32 -> onset detector) in parallel and
// fires `onBargeIn` when a real utterance is detected.
//
// Echo cancellation is the hard part. The audio session is configured with
// `.playAndRecord` + `.voiceChat`, which enables the system's voice-processing
// echo canceller, so the TTS voice should be largely suppressed from the mic
// signal. A grace window after the reply starts plus the VAD's corroboration
// gate further reduce the chance of the reply tripping the monitor on its own
// attack transient. Whether this feels right is device-QA territory — the
// simulator has no meaningful microphone (the same caveat `CarPlayRecordingService`
// documents).
//
// The pure "should we cut off the reply?" decision lives in `BargeInPolicy`,
// which holds no audio state and is unit-testable without a microphone.
//

#if os(iOS)
import AVFoundation
import Foundation
import os.log

/// Pure decision logic for barge-in.
///
/// The controller feeds it abstract time/episode events; it owns no audio state,
/// so the whole "should a detected onset cut off the spoken reply?" question is
/// unit-testable without a microphone.
struct BargeInPolicy {
    /// Ignore speech onsets during this window after the reply starts, so the
    /// echo canceller can converge and the TTS attack transient does not trip it.
    let graceWindow: TimeInterval

    private var replyStartedAt: TimeInterval?
    private var hasFired: Bool = false

    init(graceWindow: TimeInterval) {
        self.graceWindow = graceWindow
    }

    /// Call when the spoken reply begins; starts the grace window.
    mutating func replyDidStart(at time: TimeInterval) {
        replyStartedAt = time
        hasFired = false
    }

    /// Call when the reply ends or is interrupted.
    mutating func replyDidStop() {
        replyStartedAt = nil
        hasFired = false
    }

    /// True exactly once per reply, and only after the grace window has elapsed.
    mutating func shouldBargeIn(onsetAt time: TimeInterval) -> Bool {
        guard let started = replyStartedAt else { return false }
        guard !hasFired else { return false }
        guard time - started >= graceWindow else { return false }
        hasFired = true
        return true
    }
}

/// Owns the lightweight microphone + onset detector used to interrupt the reply.
///
/// Deliberately separate from the controller's main capture path: the main
/// pipeline is half-duplex, while barge-in needs the mic hot during playback.
/// The audio session uses `.playAndRecord` + `.voiceChat`, so the system's echo
/// canceller keeps the TTS voice out of the onset detector as much as possible.
@MainActor
final class BargeInMonitor {
    /// Called once when a barge-in should fire (after the grace window and the
    /// VAD's corroboration gate have both passed).
    var onBargeIn: (() -> Void)?

    private let vadThreshold: Float
    private let minSilence: TimeInterval = 0.5
    private var policy: BargeInPolicy
    private let now: () -> TimeInterval

    private var audioEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var detector: EndOfSpeechDetector?
    private var isRunning: Bool = false

    private static let log = Logger(
        subsystem: Constants.identityNamespace,
        category: "VoiceConversation"
    )

    init(
        vadThreshold: Float = 0.5,
        graceWindow: TimeInterval = 0.35,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.vadThreshold = vadThreshold
        self.policy = BargeInPolicy(graceWindow: graceWindow)
        self.now = now
    }

    /// Starts listening for barge-in. Call when the reply begins.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        policy.replyDidStart(at: now())
        Task { @MainActor [weak self] in
            guard let self, self.isRunning else { return }
            await self.startEngine()
        }
    }

    /// Stops listening. Call when the reply ends or is interrupted.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        policy.replyDidStop()
        tearDown()
    }

    // MARK: - Onset handling

    private func handleSpeechOnset() {
        guard policy.shouldBargeIn(onsetAt: now()) else { return }
        onBargeIn?()
    }

    // MARK: - Engine

    private func startEngine() async {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            Self.log.error("Barge-in audio session activation failed: \(error.localizedDescription, privacy: .private)")
            return
        }

        let engine = AVAudioEngine()
        let nativeFormat = engine.inputNode.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            Self.log.error("Barge-in degenerate input format")
            return
        }
        guard let converter = AVAudioConverter(from: nativeFormat, to: Self.fixedFormat) else {
            Self.log.error("Barge-in converter build failed")
            return
        }

        let detector = EndOfSpeechDetector(
            threshold: vadThreshold,
            minSilence: minSilence,
            onSpeechStart: { [weak self] in
                guard let self else { return }
                self.handleSpeechOnset()
            },
            // Barge-in only cares about the start of an utterance; end-of-speech
            // is irrelevant here, so the closure is a no-op.
            onEndOfSpeech: {}
        )
        do {
            try await detector.start()
        } catch {
            Self.log.error("Barge-in VAD model load failed: \(error.localizedDescription, privacy: .private)")
            return
        }

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { buffer, _ in
            guard let converted = Self.convertToFixedFormat(buffer, using: converter) else { return }
            detector.processFixedBuffer(converted)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            detector.stop()
            Self.log.error("Barge-in engine start failed: \(error.localizedDescription, privacy: .private)")
            return
        }

        guard isRunning else {
            // Stopped while the engine was starting; tear the half-built engine down.
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            detector.stop()
            return
        }

        self.audioEngine = engine
        self.converter = converter
        self.detector = detector
    }

    private func tearDown() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        converter = nil
        detector?.stop()
        detector = nil
    }

    // MARK: - Audio format + conversion

    /// The single fixed format every captured buffer is converted to before it
    /// touches the onset detector: 16 kHz mono Float32, non-interleaved.
    nonisolated private static let fixedFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    /// Converts one tap buffer to the fixed format, or nil on any failure. The
    /// output buffer is sized for the worst-case ratio; a failed conversion
    /// drops the buffer rather than stalling the tap.
    nonisolated private static func convertToFixedFormat(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter
    ) -> AVAudioPCMBuffer? {
        let inputRatio = buffer.format.sampleRate / fixedFormat.sampleRate
        let outputFrameCapacity = AVAudioFrameCount(
            (Double(buffer.frameLength) / inputRatio).rounded(.up)
        ) + 16
        guard let output = AVAudioPCMBuffer(
            pcmFormat: fixedFormat,
            frameCapacity: outputFrameCapacity
        ) else { return nil }

        var didConvert = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, outStatus in
            if didConvert {
                outStatus.pointee = .noDataNow
                return nil
            }
            didConvert = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, output.frameLength > 0 else { return nil }
        return output
    }
}
#endif