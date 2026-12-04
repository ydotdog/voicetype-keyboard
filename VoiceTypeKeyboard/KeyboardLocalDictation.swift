import AVFoundation
import UIKit

/// Dictation the keyboard does by itself: it records, sends the clip for
/// transcription and hands back the text, so the user never leaves the app
/// they are typing in. Used when the app isn't already holding the microphone
/// for the keyboard.
@MainActor
final class KeyboardLocalDictation {
    enum Phase: Equatable {
        case idle
        case starting
        case recording
        case transcribing
    }

    enum Outcome: Equatable {
        /// The final, corrected text. It is already in History.
        case transcript(String)
        /// Nothing worth transcribing was recorded.
        case discarded
        case noSpeech
        case failed(String)
        /// The microphone could not be opened from the keyboard.
        case captureUnavailable
    }

    struct Upload {
        let fileURL: URL
        let duration: TimeInterval
        let requestID: UUID
        let credential: KeyboardCredential
        let context: DictationContext
    }

    struct Environment {
        var isSupported: @MainActor () -> Bool
        var microphoneGranted: @MainActor () -> Bool
        var credential: @MainActor () -> KeyboardCredential?
        var makeCapture: @MainActor (UIView) -> (any KeyboardVoiceCapturing)?
        var context: @MainActor (_ userID: String) -> DictationContext
        var transcribe: @MainActor (Upload, @escaping @MainActor @Sendable (String) -> Void) async throws -> TranscriptionResponse
        var corrected: @MainActor (_ text: String, _ userID: String) -> String
        var publish: @MainActor (TranscriptSnapshot, _ balance: String) -> Void
        var inbox: KeyboardClipInbox?
        /// How long an answer about the session and permission is reused. The
        /// keyboard asks several times a second.
        var availabilityLifetime: TimeInterval = 2
        /// Kept after the user lets go, so the last syllable isn't clipped.
        var stopTail: TimeInterval = 0.15
        var minimumDuration: TimeInterval = 0.3
        var maximumDuration: TimeInterval = RecordingSessionPolicy.maximumClipDuration

        /// Never records. The keyboard then always dictates through the app.
        static var unavailable: Environment {
            Environment(
                isSupported: { false }, microphoneGranted: { false }, credential: { nil }, makeCapture: { _ in nil },
                context: { _ in .empty }, transcribe: { _, _ in throw BackendClientError.invalidResponse },
                corrected: { text, _ in text }, publish: { _, _ in }, inbox: nil
            )
        }

        static var live: Environment {
            // The app's copy of the settings in the shared container. Its own
            // defaults are not visible from here.
            @MainActor func shared() -> UserDefaults { UserDefaults(suiteName: AppConstants.appGroup) ?? UserDefaults() }
            return Environment(
                isSupported: {
                    if #available(iOS 26.0, *) { true } else { false }
                },
                microphoneGranted: { AVAudioApplication.shared.recordPermission == .granted },
                credential: { KeyboardCredentialStore.load() },
                makeCapture: { host in
                    if #available(iOS 26.0, *) { KeyboardWebVoiceCapture(host: host) } else { nil }
                },
                context: { DictationPreferencesStore.context(userID: $0, defaults: shared()) },
                transcribe: { upload, onPartial in
                    let defaults = shared()
                    let preferences = DictationPreferencesStore.load(userID: upload.credential.userID, defaults: defaults)
                    let catalog = TranscriptionModelCatalogStore.load(defaults: defaults)
                    if preferences.mode == .afterRecording {
                        return try await BackendClient.transcribe(
                            fileURL: upload.fileURL, duration: upload.duration, token: upload.credential.token,
                            requestID: upload.requestID, context: upload.context
                        )
                    }
                    return try await BackendClient.transcribeStreaming(
                        fileURL: upload.fileURL, duration: upload.duration, token: upload.credential.token,
                        requestID: upload.requestID, context: upload.context,
                        catalog: catalog, onPartial: onPartial
                    )
                },
                corrected: { DictationPreferencesStore.applyingCorrections(to: $0, userID: $1, defaults: shared()) },
                publish: { snapshot, balance in
                    SharedTranscriptStore.latest = snapshot
                    SharedAccountStore.balanceText = balance
                },
                inbox: .shared
            )
        }
    }

    private struct Clip {
        let requestID = UUID()
        let createdAt = Date()
        let credential: KeyboardCredential
        let context: DictationContext
        let recordingURL: URL
        var sessionID: String { "keyboard-\(requestID.uuidString)" }
    }

    private(set) var phase: Phase = .idle
    /// Raw words heard so far while the clip transcribes. A preview only.
    private(set) var partialText = ""
    /// Where the hidden recorder lives. It has to be on screen to record.
    weak var hostView: UIView?
    var onChange: (() -> Void)?
    var onOutcome: ((Outcome) -> Void)?

    private let environment: Environment
    private var capture: (any KeyboardVoiceCapturing)?
    private var writer: KeyboardClipWriter?
    private var clip: Clip?
    private var level: RecordingAudioLevelSample?
    private var levelUptime: TimeInterval = 0
    private var finishRequested = false
    private var isStopping = false
    private var captureUnavailable = false
    private var availability: (value: Bool, uptime: TimeInterval)?
    private var stopTask: Task<Void, Never>?

    init(environment: Environment) {
        self.environment = environment
    }

    /// Whether a tap can start a recording here. False sends the user through
    /// the app instead, exactly as before this existed.
    var isAvailable: Bool {
        guard !captureUnavailable else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if let availability, now >= availability.uptime, now - availability.uptime < environment.availabilityLifetime {
            return availability.value
        }
        let value = environment.isSupported() && environment.microphoneGranted() && environment.credential() != nil
        availability = (value, now)
        return value
    }

    /// The newest level of the clip being recorded, or nil once it is stale.
    var levelSample: RecordingAudioLevelSample? {
        guard phase == .recording, let level,
              ProcessInfo.processInfo.systemUptime - levelUptime <= RecordingAudioLevelStore.freshnessWindow.upperBound
        else { return nil }
        return level
    }

    @discardableResult
    func start() -> Bool {
        availability = nil
        guard phase == .idle, isAvailable, let hostView, let credential = environment.credential() else { return false }
        if capture == nil {
            capture = environment.makeCapture(hostView)
            capture?.onEvent = { [weak self] in self?.handle($0) }
        }
        guard let capture else { return false }
        clip = Clip(
            credential: credential,
            context: environment.context(credential.userID),
            recordingURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("keyboard-clip-\(UUID().uuidString).m4a")
        )
        finishRequested = false
        isStopping = false
        partialText = ""
        level = nil
        setPhase(.starting)
        capture.start()
        return true
    }

    /// Ends the recording and transcribes it. Asked while the microphone is
    /// still opening, it takes effect as soon as recording begins.
    func finish() {
        switch phase {
        case .starting:
            finishRequested = true
        case .recording:
            beginStopping()
        case .idle, .transcribing:
            break
        }
    }

    /// Drops a recording that has not been sent yet.
    func cancel() {
        guard phase == .starting || phase == .recording || isStopping else { return }
        stopTask?.cancel()
        capture?.cancel()
        discardRecording()
        reset()
    }

    /// The keyboard is leaving the screen. Speech already recorded is still
    /// transcribed and kept in History; a microphone that was only opening is
    /// closed again.
    func keyboardWillDisappear() {
        switch phase {
        case .starting: cancel()
        case .recording: beginStopping(tail: 0)
        case .idle, .transcribing: break
        }
    }

    private func setPhase(_ phase: Phase) {
        guard self.phase != phase else { return }
        self.phase = phase
        onChange?()
    }

    private func reset() {
        stopTask = nil
        clip = nil
        writer = nil
        level = nil
        partialText = ""
        finishRequested = false
        isStopping = false
        setPhase(.idle)
    }

    private func discardRecording() {
        writer?.close()
        writer = nil
        if let clip { try? FileManager.default.removeItem(at: clip.recordingURL) }
    }

    private func conclude(_ outcome: Outcome) {
        reset()
        onOutcome?(outcome)
    }

    private func handle(_ event: KeyboardVoiceCaptureEvent) {
        switch event {
        case let .started(sampleRate):
            guard phase == .starting, let clip else { return }
            do {
                writer = try KeyboardClipWriter(url: clip.recordingURL, sampleRate: sampleRate)
            } catch {
                capture?.cancel()
                discardRecording()
                conclude(.failed("Couldn't start recording — try again"))
                return
            }
            setPhase(.recording)
            if finishRequested { beginStopping() }
        case let .samples(data):
            guard phase == .recording || isStopping, let writer, let clip else { return }
            guard let reading = try? writer.append(data) else { return }
            levelUptime = ProcessInfo.processInfo.systemUptime
            level = RecordingAudioLevelSample(
                sessionID: clip.sessionID, level: reading.level, peak: reading.peak, sampledAt: levelUptime
            )
            if phase == .recording, writer.duration >= environment.maximumDuration { beginStopping(tail: 0) }
        case .stopped:
            guard isStopping else { return }
            transcribeRecording()
        case let .failed(unavailable, _):
            if phase == .starting {
                if unavailable { captureUnavailable = true }
                discardRecording()
                conclude(.captureUnavailable)
            } else if phase == .recording || isStopping {
                // The microphone was taken away, by a call for example. What
                // was said until then is still worth transcribing.
                stopTask?.cancel()
                isStopping = true
                transcribeRecording()
            }
        }
    }

    private func beginStopping(tail: TimeInterval? = nil) {
        guard phase == .recording, !isStopping else { return }
        isStopping = true
        // Show "Transcribing" the moment the user lets go.
        setPhase(.transcribing)
        let tail = tail ?? environment.stopTail
        guard tail > 0 else {
            capture?.stop()
            return
        }
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(tail))
            guard !Task.isCancelled, let self, self.isStopping else { return }
            self.capture?.stop()
        }
    }

    private func transcribeRecording() {
        isStopping = false
        stopTask = nil
        guard let clip, let writer else {
            discardRecording()
            conclude(.discarded)
            return
        }
        let duration = writer.duration
        writer.close()
        self.writer = nil
        guard duration >= environment.minimumDuration else {
            discardRecording()
            conclude(.discarded)
            return
        }
        setPhase(.transcribing)

        // From here the audio must survive this keyboard: iOS can end it
        // while the request is in flight.
        var fileURL = clip.recordingURL
        var isSaved = false
        if let inbox = environment.inbox,
           let stored = try? inbox.store(audioAt: clip.recordingURL, clip: KeyboardClip(
               requestID: clip.requestID, userID: clip.credential.userID, duration: duration,
               createdAt: clip.createdAt, context: clip.context, state: .uploading, updatedAt: Date()
           )) {
            fileURL = stored
            isSaved = true
        }
        let upload = Upload(
            fileURL: fileURL, duration: duration, requestID: clip.requestID,
            credential: clip.credential, context: clip.context
        )
        Task { [weak self, environment] in
            let inbox = isSaved ? environment.inbox : nil
            // Tells the app this keyboard is still working on the clip.
            let heartbeat = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(45))
                    if !Task.isCancelled { inbox?.update(upload.requestID) }
                }
            }
            defer { heartbeat.cancel() }
            let outcome: Outcome
            do {
                let response = try await environment.transcribe(upload) { [weak self] text in
                    guard let self, self.clip?.requestID == upload.requestID else { return }
                    self.partialText = text
                    self.onChange?()
                }
                let text = environment.corrected(response.transcript, upload.credential.userID)
                environment.publish(
                    TranscriptSnapshot(id: response.id, text: text, createdAt: Date(), chargeText: response.charge.formatted),
                    response.balance.formatted
                )
                inbox?.remove(upload.requestID)
                if !isSaved { try? FileManager.default.removeItem(at: upload.fileURL) }
                outcome = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .discarded : .transcript(text)
            } catch {
                if (error as? BackendClientError)?.isNoSpeech == true {
                    // Retrying a silent clip cannot help and would be paid for again.
                    inbox?.remove(upload.requestID)
                    if !isSaved { try? FileManager.default.removeItem(at: upload.fileURL) }
                    outcome = .noSpeech
                } else {
                    inbox?.update(upload.requestID, state: .failed)
                    if !isSaved { try? FileManager.default.removeItem(at: upload.fileURL) }
                    outcome = .failed(Self.message(for: error, isSaved: isSaved))
                }
            }
            guard let self, self.clip?.requestID == upload.requestID else { return }
            self.conclude(outcome)
        }
    }

    private static func message(for error: any Error, isSaved: Bool) -> String {
        if case let BackendClientError.httpError(status, _, _, _) = error {
            if status == 401 { return "Session expired — open VoiceType and sign in again" }
            if status == 402 { return "Out of credit — add credit in VoiceType" }
        }
        return isSaved ? "Couldn't transcribe — saved in History" : "Couldn't transcribe — try again"
    }
}
