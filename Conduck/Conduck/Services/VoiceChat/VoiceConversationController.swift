// SPDX-License-Identifier: Apache-2.0

// Conduck
// VoiceConversationController.swift
//
// The controller half of the in-app voice conversation loop. It OWNS the real
// objects — audio session, capture engine, end-of-speech detector, the
// transcript hand-off, the reply speaker — and PERFORMS the effects
// `VoiceConversationSession` emits. It never re-decides a transition: every
// phase change goes through the pure machine, whose tests pin the rules (see
// VoiceConversationSessionTests).
//
// Why the split exists: the audio path cannot be unit-tested (a simulator has
// no meaningful microphone, and the session category is device-QA territory —
// the same caveat CarPlayRecordingService documents). So every decision that
// CAN be tested lives in the machine, and this file is deliberately thin:
// arm, record, detect end-of-speech, transcribe, ask, speak, re-arm.
//
// Half-duplex by design (v1): the capture pipeline is torn down while the
// reply speaks, so speaker output cannot feed the microphone. Barge-in is a
// later change.
//
// The CarPlay loop is NOT touched by this file. CarPlay keeps its own service
// because its constraints (car audio route, scene lifecycle, notification
// auto-speak competition) are not the phone's; sharing code between them would
// couple two surfaces with different failure modes. What IS shared is the
// policy vocabulary: empty-turn retry-once, silence windows, and the
// end-of-conversation reasons all mirror the CarPlay session's settled
// behaviour.
//
// iOS-only for now: the VAD model (FluidAudio/Silero) and the audio-session
// configuration are tuned for iPhone/iPad. The button that drives this
// controller is hidden on Mac until a desktop capture path exists.

#if os(iOS)
import AVFoundation
import Observation
import os.log

/// Drives one in-app voice conversation: listens, detects end-of-speech,
/// transcribes, hands the transcript to `turnHandler`, speaks the reply, and
/// re-listens until an explicit End (or a failure) closes the session.
///
/// Silence policy: the session deliberately does NOT end on its own during a
/// pause. The follow-up silence window that used to hang up after 12 seconds
/// of quiet is gone, because hanging up on a user who is merely thinking is
/// worse than waiting. The user ends the call with the End button; a capture
/// or gateway failure, or a system interruption, also ends it.
///
/// Wiring (done by the presenting view before `start()`):
/// - `turnHandler` — sends the transcript to the agent and returns the reply
///   text. Returning nil surfaces as an end-of-conversation gateway failure.
/// - `transcribeAudio` — turns a captured audio file into text. Defaults to
///   the shared on-device Apple engine; override to use a configured provider.
/// - `speak` — reads text aloud. Defaults to the system synthesizer; override
///   to use the app's picked-voice engine for consistency with the rest of the
///   spoken UI.
@MainActor
@Observable
final class VoiceConversationController {

    // MARK: - Public surface state

    enum Status: Equatable {
        case idle
        case running
        case ended(VoiceConversationEndReason)
    }

    /// One user/agent exchange, shown in the caption strip while the session
    /// runs and appended to the thread as it lands.
    struct Turn: Identifiable, Equatable {
        let id = UUID()
        let userText: String
        let replyText: String?
    }

    /// Session state, mirrored from the pure machine.
    private(set) var phase: VoiceConversationPhase = .idle
    /// Coarse lifecycle for the sheet: idle → running → ended(reason).
    private(set) var status: Status = .idle
    /// Exchanges completed in this session, newest last.
    private(set) var turns: [Turn] = []

    /// Sends one user turn to the agent. A nil reply is a failure to surface.
    /// Throwing surfaces the underlying error to the sheet.
    var turnHandler: (@MainActor (String) async throws -> String?)?

    /// Turns captured audio into text. nil = default on-device engine.
    var transcribeAudio: ((URL) async throws -> String)?

    /// Notified as each exchange lands, so the presenting view can append it
    /// to the thread live.
    var onTurn: ((Turn) -> Void)?

    /// Reads text aloud. nil = default system synthesizer.
    var speak: (@MainActor (String) async -> Void)?

    // MARK: - Temporary on-device QA telemetry
    //
    // The simulator has no meaningful microphone, so the capture path can
    // only be exercised on real hardware. These counters are surfaced in the
    // sheet so mic liveness, signal level, and end-of-speech firing are
    // visible without a console. REMOVE once the voice loop is proven on
    // device — grep for "QA telemetry".
    private(set) var qaMicBuffers = 0
    private(set) var qaMicPeak: Float = 0
    private(set) var qaConvertFailures = 0
    private(set) var qaSpeechEnded = false
    /// The most recent transcript, captured the moment STT returns it, so it
    /// can be shown even when the agent round-trip that follows fails.
    private(set) var qaLastTranscript = ""
    /// The last failure message (transcription or agent round-trip).
    private(set) var qaLastFailure = ""
    /// A live trace of the last phase transition (event → phase), so a stuck
    /// loop is visible on screen without a console. REMOVE with the QA block.
    private(set) var qaLastEvent = ""
    /// Whether the current utterance's `speak` task ran to completion (i.e.
    /// the synthesizer's completion fired and `.speechFinished` was fed).
    /// REMOVE with the QA block.
    private(set) var qaSpeakCompleted = false
    /// RMS level of the most recent audio buffer — the CURRENT mic level (as
    /// opposed to the per-turn peak). REMOVE with the QA block.
    private(set) var qaLastRms: Float = 0
    /// Which listen turn this is (1-based). Bumped every time the capture
    /// engine is armed so per-turn mic counters can be read individually.
    /// REMOVE with the QA block.
    private(set) var qaTurn = 0
    /// Audio-session route sampled at arm time; reveals a wrong/stuck route
    /// without a console. REMOVE with the QA block.
    private(set) var qaRoute = ""
    /// Rolling log of the most recent QA events (oldest → newest) so a stuck
    /// loop is visible on screen. REMOVE with the QA block.
    private(set) var qaEventLog: [String] = []
    /// One-line snapshot of the mic/session state at the moment the session
    /// ended, so a device run can tell a true silence timeout apart from a dead
    /// mic or a failed end-of-speech. REMOVE with the QA block.
    private(set) var qaEndDiagnostic = ""

    /// Appends an event to the rolling QA log, keeping the newest 10.
    private func qaRecord(_ message: String) {
        qaEventLog.append(message)
        if qaEventLog.count > 10 { qaEventLog.removeFirst(qaEventLog.count - 10) }
    }

    /// Resets per-turn mic counters; called every time the engine is armed.
    private func qaResetForNewTurn() {
        qaTurn += 1
        qaMicBuffers = 0
        qaMicPeak = 0
        qaLastRms = 0
        qaConvertFailures = 0
        qaSpeechEnded = false
    }

    /// Builds a one-line snapshot of the mic/session state at the instant the
    /// session ended. Surfaced in the sheet and the log so a device run can
    /// distinguish a true silence timeout (mic saw signal, end-of-speech never
    /// fired) from a dead mic (no buffers / peak ≈ 0) from an STT failure
    /// (end-of-speech fired but the transcript came back empty). REMOVE with
    /// the QA block.
    private func qaEndDiagnosticString(_ reason: VoiceConversationEndReason) -> String {
        var parts: [String] = ["end=\(reason)"]
        parts.append("turns=\(qaTurn)")
        if qaMicBuffers == 0 {
            parts.append("mic=NO-BUFFERS")
        } else {
            parts.append("micBuffers=\(qaMicBuffers)")
        }
        parts.append(String(format: "peak=%.3f", qaMicPeak))
        parts.append(String(format: "lastRms=%.3f", qaLastRms))
        parts.append("speechEnded=\(qaSpeechEnded)")
        parts.append("convertFail=\(qaConvertFailures)")
        if !qaRoute.isEmpty { parts.append("route=\(qaRoute)") }
        if !qaLastTranscript.isEmpty { parts.append("lastSTT=\"\(qaLastTranscript)\"") }
        return parts.joined(separator: " ")
    }

    // MARK: - Utterance cancellation

    /// Monotonic token for the in-flight utterance. Bumping it invalidates the
    /// previous utterance, so a superseded one never emits `.speechFinished`.
    private var speakGeneration: UInt64 = 0
    /// The task running the current utterance, cancelled on barge-in.
    private var activeSpeakTask: Task<Void, Never>?

    // MARK: - Pure session machine

    private var session = VoiceConversationSession()

    // MARK: - Audio plumbing

    private var audioEngine: AVAudioEngine?
    private var captureFile: AVAudioFile?
    private var captureURL: URL?
    private var detector: EndOfSpeechDetector?
    private var isListening = false
    /// Monotonic token so a late callback from a superseded listen attempt is
    /// dropped instead of acting on the conversation that replaced it.
    private var listenAttemptID: UInt64 = 0

    // MARK: - Barge-in

    /// Lightweight mic + onset detector that lets the user interrupt the reply.
    /// Lives only while the reply is being read aloud; fires `.bargeIn` when a
    /// real utterance is detected. Echo cancellation (`.voiceChat` session) plus
    /// the grace window and the VAD's corroboration gate keep the reply's own
    /// voice from tripping it.
    private var bargeInMonitor: BargeInMonitor?

    // MARK: - Lifecycle

    /// Begins a conversation. Idempotent while running.
    func start() async {
        guard status == .idle else { return }
        guard await Self.ensureMicrophonePermission() else {
            status = .ended(.captureFailure)
            return
        }
        feed(.start)
    }

    /// Ends the conversation deliberately (the End button).
    func end() {
        feed(.userEnded)
    }

    /// A call, route loss, lock, or backgrounding ended capture.
    func handleInterruption() {
        feed(.interrupted)
    }

    // MARK: - Feeding the machine

    private func feed(_ event: VoiceConversationEvent) {
        let (nextPhase, effects) = session.handle(event)
        phase = nextPhase
        qaLastEvent = "\(event) → \(nextPhase)"
        qaRecord(qaLastEvent)
        switch nextPhase {
        case .ended(let reason):
            status = .ended(reason)
            qaEndDiagnostic = qaEndDiagnosticString(reason)
            Self.log.error("Voice conversation ended: \(String(describing: reason), privacy: .public) | \(self.qaEndDiagnostic, privacy: .public)")
        case .idle:
            break
        default:
            if status != .running { status = .running }
        }
        for effect in effects {
            perform(effect)
        }
    }

    private func perform(_ effect: VoiceConversationEffect) {
        switch effect {
        case .armAudioAndCapture:
            Task { await armAudioAndCapture() }
        case .stopCaptureAndTranscribe:
            Task { await stopCaptureAndTranscribe() }
        case .sendTranscriptToAgent(let text):
            Task { await sendTranscriptToAgent(text) }
        case .speak(let text):
            speak(text)
        case .interruptSpeech:
            interruptSpeech()
        case .rearmMicrophone:
            Task { await rearmMicrophone() }
        case .deactivateAudioSession:
            tearDownAudio()
        }
    }

    // MARK: - Arm / capture

    private func armAudioAndCapture() async {
        listenAttemptID &+= 1
        let attemptID = listenAttemptID
        qaResetForNewTurn()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat,
                                    options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            qaRoute = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            let gain = session.isInputGainSettable ? String(format: " gain=%.2f", session.inputGain) : ""
            qaRecord("armed turn \(qaTurn) route=\(qaRoute)\(gain)")
        } catch {
            Self.log.error("Voice conversation audio session activation failed: \(error.localizedDescription, privacy: .private)")
            feed(.interrupted)
            return
        }

        // Leaf carries the `conduck-voicechat-` owned prefix so TempScratchSweeper
        // can reclaim an orphaned capture after a crash/jetsam strands it.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-voicechat-\(UUID().uuidString).caf")
        do {
            captureFile = try AVAudioFile(
                forWriting: url,
                settings: Self.captureFixedFormat.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            captureURL = url
        } catch {
            Self.log.error("Voice conversation capture file open failed: \(error.localizedDescription, privacy: .private)")
            feed(.interrupted)
            return
        }

        let engine = AVAudioEngine()
        let nativeFormat = engine.inputNode.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            Self.log.error("Voice conversation degenerate input format")
            feed(.interrupted)
            return
        }
        guard let converter = AVAudioConverter(from: nativeFormat, to: Self.captureFixedFormat) else {
            Self.log.error("Voice conversation converter build failed")
            feed(.interrupted)
            return
        }

        let detector = EndOfSpeechDetector(
            threshold: Tuning.voiceChatVADThreshold,
            minSilence: Tuning.voiceChatVADMinSilence,
            onEndOfSpeech: { [weak self] in
                guard let self, self.listenAttemptID == attemptID else { return }
                // Callback is already @MainActor.
                self.qaSpeechEnded = true
                self.feed(.endOfSpeech)
            }
        )
        do {
            try await detector.start()
        } catch {
            Self.log.error("Voice conversation VAD model load failed: \(error.localizedDescription, privacy: .private)")
            feed(.interrupted)
            return
        }

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { buffer, _ in
            let converted = Self.convertToFixedFormat(buffer, using: converter)
            if let converted {
                try? self.captureFile?.write(from: converted)
                detector.processFixedBuffer(converted)
            }
            // QA telemetry: mic liveness + signal level, visible on screen.
            let rms = converted.map { Self.rms(of: $0) }
            Task { @MainActor in
                self.qaMicBuffers += 1
                if converted == nil { self.qaConvertFailures += 1 }
                if let rms {
                    self.qaMicPeak = max(self.qaMicPeak, rms)
                    self.qaLastRms = rms
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            detector.stop()
            Self.log.error("Voice conversation engine start failed: \(error.localizedDescription, privacy: .private)")
            feed(.interrupted)
            return
        }

        audioEngine = engine
        self.detector = detector
        isListening = true
        Self.log.info("Voice conversation listening started")
        feed(.audioArmed)
    }

    /// Bring the microphone back up after the half-duplex reply window tore it
    /// down. The session deliberately does NOT end on silence — it stays open
    /// until the user taps End (or a failure/interruption closes it) — so there
    /// is no follow-up silence window to schedule here.
    private func rearmMicrophone() async {
        if !isListening {
            await armAudioAndCapture()
        }
    }

    private func stopCaptureAndTranscribe() async {
        isListening = false
        tearDownCapturePipeline()

        guard let url = captureURL else {
            feed(.transcriptFailed("no capture"))
            return
        }
        captureURL = nil

        do {
            let text = try await transcribe(url)
            try? FileManager.default.removeItem(at: url)
            qaLastTranscript = text
            feed(.transcriptReady(text))
        } catch {
            try? FileManager.default.removeItem(at: url)
            qaLastFailure = "Transcription failed: \(error.localizedDescription)"
            Self.log.error("Voice conversation transcription failed: \(error.localizedDescription, privacy: .private)")
            feed(.transcriptFailed("transcription error"))
        }
    }

    private func transcribe(_ url: URL) async throws -> String {
        if let transcribeAudio {
            return try await transcribeAudio(url)
        }
        // Default: the shared on-device Apple engine, matching the app's
        // default STT surface.
        return try await AppleSpeechRunner.transcribe(audioFileURL: url, language: nil).text
    }

    // MARK: - Agent round trip

    private func sendTranscriptToAgent(_ text: String) async {
        guard let turnHandler else {
            qaLastFailure = "No turn handler wired"
            feed(.replyFailed("no handler"))
            return
        }
        do {
            if let reply = try await turnHandler(text) {
                let turn = Turn(userText: text, replyText: reply)
                turns.append(turn)
                onTurn?(turn)
                feed(.replyReady(reply))
            } else {
                qaLastFailure = "Agent returned no reply"
                feed(.replyFailed("agent returned no reply"))
            }
        } catch {
            qaLastFailure = "Agent failed: \(error.localizedDescription)"
            feed(.replyFailed("agent round trip failed"))
        }
    }

    // MARK: - Speaking

    /// Starts an utterance and returns immediately; the utterance runs in a
    /// task that `interruptSpeech()` can cancel. Each utterance carries a
    /// generation token that is invalidated when a new utterance starts or an
    /// interruption happens, so a superseded utterance never emits the
    /// trailing `.speechFinished` and re-arm the loop.
    private func speak(_ text: String) {
        speakGeneration += 1
        let generation = speakGeneration
        qaSpeakCompleted = false
        startBargeInMonitor()
        activeSpeakTask = Task { @MainActor [weak self] in
            if let speak = self?.speak {
                await speak(text)
            } else {
                await Self.defaultSpeak(text)
            }
            // If the session was interrupted or ended while speaking, the
            // generation changed — do not re-arm the loop.
            guard let self, self.speakGeneration == generation else { return }
            self.qaSpeakCompleted = true
            self.stopBargeInMonitor()
            self.feed(.speechFinished)
        }
    }

    /// Stops the in-flight utterance (barge-in). Invalidates the generation so
    /// the interrupted utterance never emits `.speechFinished`, and halts the
    /// system synthesizer immediately. A custom `speak` handler owns its own
    /// cancellation.
    private func interruptSpeech() {
        speakGeneration += 1
        activeSpeakTask?.cancel()
        activeSpeakTask = nil
        stopBargeInMonitor()
        Self.stopAllUtterances()
    }

    /// Starts the barge-in monitor (idempotent) and wires its callback to emit
    /// `.bargeIn`, which cuts the reply and re-arms the microphone.
    private func startBargeInMonitor() {
        guard bargeInMonitor == nil else { return }
        let monitor = BargeInMonitor()
        monitor.onBargeIn = { [weak self] in
            self?.feed(.bargeIn)
        }
        bargeInMonitor = monitor
        monitor.start()
    }

    private func stopBargeInMonitor() {
        bargeInMonitor?.stop()
        bargeInMonitor = nil
    }

    private static func defaultSpeak(_ text: String) async {
        await withCheckedContinuation { continuation in
            let speaker = SystemSpeaker(text: text) {
                continuation.resume()
            }
            activeSpeakers.append(speaker)
            speaker.start()
        }
    }

    /// Retains in-flight system-synth speakers so they are not deallocated
    /// mid-utterance. Main-actor only; entries remove themselves on terminal
    /// delegate callbacks.
    @MainActor private static var activeSpeakers: [SystemSpeaker] = []

    /// Halts every in-flight utterance (barge-in). Copies the array first and
    /// clears it before stopping, so the `didCancel` callbacks that remove
    /// entries cannot mutate the array mid-iteration.
    @MainActor static func stopAllUtterances() {
        let speakers = activeSpeakers
        activeSpeakers.removeAll()
        for speaker in speakers {
            speaker.stop()
        }
    }

    // `@MainActor`: the synthesizer is created on the main actor, AVSpeechSynthesizer
    // delivers its delegate callbacks on the main thread, and `stop()` is called from
    // the main actor. Marking the type main-actor-isolated makes that guarantee
    // explicit and silences the Sendable/mutable-state diagnostics (a nested type does
    // not inherit the enclosing type's isolation).
    @MainActor private final class SystemSpeaker: NSObject, AVSpeechSynthesizerDelegate {
        private let synthesizer = AVSpeechSynthesizer()
        private let utterance: AVSpeechUtterance
        private let onFinish: () -> Void
        private var hasFinished = false

        init(text: String, onFinish: @escaping () -> Void) {
            self.utterance = AVSpeechUtterance(string: text)
            self.onFinish = onFinish
        }

        func start() {
            synthesizer.delegate = self
            synthesizer.speak(utterance)
        }

        /// Halts this utterance immediately. The `didCancel` delegate callback
        /// then runs `finishOnce`, which resumes the continuation.
        func stop() {
            synthesizer.stopSpeaking(at: .immediate)
        }

        nonisolated private func finishOnce() {
            // AVSpeechSynthesizer delivers its delegate callbacks on the main
            // thread (the synthesizer is created on the main actor in
            // `defaultSpeak`), so hopping to the main actor here is safe.
            MainActor.assumeIsolated {
                guard !hasFinished else { return }
                hasFinished = true
                VoiceConversationController.activeSpeakers.removeAll { $0 === self }
                onFinish()
            }
        }

        nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                           didFinish utterance: AVSpeechUtterance) {
            finishOnce()
        }

        nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                           didCancel utterance: AVSpeechUtterance) {
            finishOnce()
        }
    }

    // MARK: - Teardown

    private func tearDownAudio() {
        isListening = false
        stopBargeInMonitor()
        tearDownCapturePipeline()
        // Terminal path: nothing will transcribe this file, so remove it. The
        // transcribe path deletes its own file (success AND failure) instead,
        // because it still needs the bytes on disk when it runs.
        if let url = captureURL {
            try? FileManager.default.removeItem(at: url)
            captureURL = nil
        }
        Task.detached {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// Stops the capture engine and detector WITHOUT touching the recorded
    /// file — the caller owns the file's lifetime. `stopCaptureAndTranscribe`
    /// calls this and then transcribes the bytes, so deleting here would race
    /// the transcription and fail every turn.
    private func tearDownCapturePipeline() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        detector?.stop()
        detector = nil
    }

    /// Requests microphone access if needed. Returns true when granted.
    private static func ensureMicrophonePermission() async -> Bool {
        let status = AVAudioApplication.shared.recordPermission
        switch status {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    // MARK: - Audio format + conversion

    /// The single fixed format every captured buffer is converted to before it
    /// touches the file or the VAD: 16 kHz mono Float32, non-interleaved.
    nonisolated private static let captureFixedFormat = AVAudioFormat(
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
        let inputRatio = buffer.format.sampleRate / captureFixedFormat.sampleRate
        let outputFrameCapacity = AVAudioFrameCount(
            (Double(buffer.frameLength) / inputRatio).rounded(.up)
        ) + 16
        guard let output = AVAudioPCMBuffer(
            pcmFormat: captureFixedFormat,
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

    /// Root-mean-square level of a float PCM buffer. Used only for the
    /// on-screen QA telemetry, so a cheap monophonic approximation is fine.
    nonisolated private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let frames = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<frames { sum += channel[i] * channel[i] }
        return (sum / Float(frames)).squareRoot()
    }

    // MARK: - Logging + constants

    nonisolated private static let log = Logger(
        subsystem: Constants.identityNamespace,
        category: "VoiceConversation"
    )

    private enum Tuning {
        /// Phone-side VAD: lower than the CarPlay cabin threshold (no road
        /// noise) but still corroborated by the minimum-speech gate.
        static let voiceChatVADThreshold: Float = 0.55
        /// Handheld trailing-silence: shorter than the driver's 1.5 s.
        static let voiceChatVADMinSilence: TimeInterval = 0.9
    }
}
#endif