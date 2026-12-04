import AVFoundation
import UIKit

/// Dictation the keyboard does by itself: it records, sends the clip for
/// transcription and hands back the text, so the user never leaves the app
/// they are typing in.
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
        /// How long to wait if the service is still finishing an earlier
        /// attempt with the same `requestID` (such as a live session).
        var patience: TimeInterval = 0
    }

    struct Environment {
        var microphoneGranted: @MainActor () -> Bool
        var credential: @MainActor () -> KeyboardCredential?
        var makeCapture: @MainActor (UIView) -> (any KeyboardVoiceCapturing)?
        var context: @MainActor (_ userID: String) -> DictationContext
        var transcribe: @MainActor (Upload, @escaping @MainActor @Sendable (String) -> Void) async throws -> TranscriptionResponse
        var corrected: @MainActor (_ text: String, _ userID: String) -> String
        var publish: @MainActor (TranscriptSnapshot, _ balance: String) -> Void
        var inbox: KeyboardClipInbox?
        /// The live model for a new clip, or nil to upload once recording ends.
        var liveModel: @MainActor (_ userID: String) -> String? = { _ in nil }
        var makeLiveTransport: (@MainActor (_ token: String, _ requestID: UUID) throws -> any LiveTranscriptionTransport)? = nil
        /// How long to wait for the live transcript after `commit` before
        /// falling back to uploading the clip.
        var liveResultTimeout: Duration = .seconds(15)
        /// How long a fallback upload waits for a still-running live session
        /// with the same `requestID`.
        var fallbackPatience: TimeInterval = 40
        /// How long an answer about the session and permission is reused. The
        /// keyboard asks several times a second.
        var availabilityLifetime: TimeInterval = 2
        /// Kept after the user lets go, so the last syllable isn't clipped.
        var stopTail: TimeInterval = 0.15
        var minimumDuration: TimeInterval = 0.3
        var maximumDuration: TimeInterval = RecordingSessionPolicy.maximumClipDuration

        /// Never records. The keyboard then only links to the app.
        static var unavailable: Environment {
            Environment(
                microphoneGranted: { false }, credential: { nil }, makeCapture: { _ in nil },
                context: { _ in .empty }, transcribe: { _, _ in throw BackendClientError.invalidResponse },
                corrected: { text, _ in text }, publish: { _, _ in }, inbox: nil
            )
        }

        static var live: Environment {
            // The app's copy of the settings in the shared container. Its own
            // defaults are not visible from here.
            @MainActor func shared() -> UserDefaults { UserDefaults(suiteName: AppConstants.appGroup) ?? UserDefaults() }
            return Environment(
                microphoneGranted: { AVAudioApplication.shared.recordPermission == .granted },
                credential: { KeyboardCredentialStore.load() },
                makeCapture: { KeyboardWebVoiceCapture(host: $0) },
                context: { DictationPreferencesStore.context(userID: $0, defaults: shared()) },
                transcribe: { upload, onPartial in
                    let defaults = shared()
                    let preferences = DictationPreferencesStore.load(userID: upload.credential.userID, defaults: defaults)
                    let catalog = TranscriptionModelCatalogStore.load(defaults: defaults)
                    if preferences.mode == .afterRecording {
                        return try await BackendClient.transcribe(
                            fileURL: upload.fileURL, duration: upload.duration, token: upload.credential.token,
                            requestID: upload.requestID, context: upload.context, patience: upload.patience
                        )
                    }
                    return try await BackendClient.transcribeStreaming(
                        fileURL: upload.fileURL, duration: upload.duration, token: upload.credential.token,
                        requestID: upload.requestID, context: upload.context,
                        catalog: catalog, patience: upload.patience, onPartial: onPartial
                    )
                },
                corrected: { DictationPreferencesStore.applyingCorrections(to: $0, userID: $1, defaults: shared()) },
                publish: { snapshot, balance in
                    SharedTranscriptStore.latest = snapshot
                    SharedAccountStore.balanceText = balance
                },
                inbox: .shared,
                liveModel: { DictationPreferencesStore.liveModel(userID: $0, defaults: shared()) },
                makeLiveTransport: { token, requestID in
                    URLSessionLiveTranscriptionTransport(
                        request: try BackendClient.liveTranscriptionRequest(token: token, requestID: requestID)
                    )
                }
            )
        }
    }

    private struct LiveStream {
        let session: LiveTranscriptionSession
        let converter: LivePCMConverter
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
    private var liveStream: LiveStream?
    private var liveUnavailableUserID: String?
    private var clip: Clip?
    private var level: RecordingAudioLevelSample?
    private var levelUptime: TimeInterval = 0
    private var finishRequested = false
    private var isStopping = false
    private var availability: (value: Bool, uptime: TimeInterval)?
    private var stopTask: Task<Void, Never>?

    init(environment: Environment) {
        self.environment = environment
    }

    isolated deinit {
        stopTask?.cancel()
        liveStream?.session.end()
    }

    /// Whether a tap can start a recording here. False links to the app,
    /// where the user signs in and allows the microphone.
    var isAvailable: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let availability, now >= availability.uptime, now - availability.uptime < environment.availabilityLifetime {
            return availability.value
        }
        let value = environment.microphoneGranted() && environment.credential() != nil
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
        liveStream?.session.cancel()
        liveStream = nil
        discardRecording()
        reset()
    }

    /// The keyboard is leaving the screen. Speech already recorded is still
    /// transcribed and kept in History; a microphone that was only opening is
    /// closed again.
    func keyboardWillDisappear() {
        if let stopTask {
            stopTask.cancel()
            self.stopTask = nil
            capture?.stop()
            return
        }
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
        liveStream = nil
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
            if !finishRequested {
                startLiveStream(for: clip, sampleRate: sampleRate)
            }
            setPhase(.recording)
            if finishRequested { beginStopping() }
        case let .samples(data):
            guard phase == .recording || isStopping, let writer, let clip else { return }
            guard let reading = try? writer.append(data) else { return }
            if let liveStream, liveStream.session.outcome == nil {
                liveStream.converter.push(pcm16Mono: data)
            }
            levelUptime = ProcessInfo.processInfo.systemUptime
            level = RecordingAudioLevelSample(
                sessionID: clip.sessionID, level: reading.level, peak: reading.peak, sampledAt: levelUptime
            )
            if phase == .recording, writer.duration >= environment.maximumDuration { beginStopping(tail: 0) }
        case .stopped:
            guard isStopping else { return }
            transcribeRecording()
        case .failed:
            if phase == .starting {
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

    /// Opens a live WebSocket session alongside the local clip writer when the
    /// user chose Live mode. Failure to start leaves the clip to upload on stop.
    private func startLiveStream(for clip: Clip, sampleRate: Double) {
        guard let makeLiveTransport = environment.makeLiveTransport,
              liveUnavailableUserID != clip.credential.userID,
              let model = environment.liveModel(clip.credential.userID) else { return }
        let transport: any LiveTranscriptionTransport
        do {
            transport = try makeLiveTransport(clip.credential.token, clip.requestID)
        } catch {
            return
        }
        let requestID = clip.requestID
        let session = LiveTranscriptionSession(
            requestID: requestID,
            model: model,
            context: clip.context,
            transport: transport,
            resultTimeout: environment.liveResultTimeout
        ) { [weak self] text in
            guard let self, self.clip?.requestID == requestID else { return }
            self.partialText = text
            self.onChange?()
        }
        let input = session.audio
        guard let converter = LivePCMConverter(pcm16MonoSampleRate: sampleRate, onFrame: { input.append($0) }) else {
            session.cancel()
            return
        }
        liveStream = LiveStream(session: session, converter: converter)
    }

    private func transcribeRecording() {
        isStopping = false
        stopTask = nil
        let live = liveStream
        liveStream = nil
        guard let clip, let writer else {
            live?.session.cancel()
            discardRecording()
            conclude(.discarded)
            return
        }
        let duration = writer.duration
        writer.close()
        self.writer = nil
        guard duration >= environment.minimumDuration else {
            live?.session.cancel()
            discardRecording()
            conclude(.discarded)
            return
        }
        setPhase(.transcribing)

        // From here the audio must survive this keyboard: iOS can end it
        // while the request is in flight. Store it before committing the live
        // session so the app can adopt and retry with the same request ID even
        // if iOS stops the keyboard before the commit finishes.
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
        if let live, live.session.outcome == nil {
            live.converter.finish()
            live.session.commit(audioSeconds: duration)
        }
        // Drop the PCM converter now so only the session stays alive while
        // waiting for the result or falling back to upload.
        let liveSession = live?.session
        let upload = Upload(
            fileURL: fileURL, duration: duration, requestID: clip.requestID,
            credential: clip.credential, context: clip.context,
            patience: liveSession != nil ? environment.fallbackPatience : 0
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
                let response: TranscriptionResponse
                if let liveSession, let liveResponse = try await Self.liveTranscript(
                    from: liveSession,
                    onUnavailable: { [weak self] in self?.liveUnavailableUserID = upload.credential.userID }
                ) {
                    response = liveResponse
                } else {
                    response = try await environment.transcribe(upload) { [weak self] text in
                        guard let self, self.clip?.requestID == upload.requestID else { return }
                        self.partialText = text
                        self.onChange?()
                    }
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

    /// The live transcript of a clip, or nil to upload the saved recording instead.
    private static func liveTranscript(
        from session: LiveTranscriptionSession,
        onUnavailable: @MainActor () -> Void
    ) async throws -> TranscriptionResponse? {
        switch await session.result() {
        case let .transcribed(response):
            return response
        case let .rejected(error):
            throw error
        case .cancelled:
            return nil
        case let .upload(code):
            if code == "realtime_unavailable" || code == "unsupported_model" {
                onUnavailable()
            }
            return nil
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
