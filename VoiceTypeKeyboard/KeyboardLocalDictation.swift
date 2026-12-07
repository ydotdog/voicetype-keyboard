import AVFoundation
import UIKit

@MainActor
final class KeyboardLocalDictation {
    enum Phase: Equatable {
        case idle
        case starting
        case recording
        case transcribing
    }

    enum Outcome: Equatable {
        case transcript(String, as: String)
        case discarded
        case tooShort
        case noSpeech
        case failed(String, keepsDraft: Bool = false)
        case captureUnavailable
    }

    struct Upload {
        let fileURL: URL
        let duration: TimeInterval
        let requestID: UUID
        let credential: KeyboardCredential
        let context: DictationContext
        var patience: TimeInterval = 0
    }

    struct Environment {
        var microphoneGranted: @MainActor () -> Bool
        var credential: @MainActor () -> KeyboardCredential?
        var makeCapture: @MainActor (UIView) -> (any KeyboardVoiceCapturing)?
        var context: @MainActor (_ userID: String) -> DictationContext
        var transcribe: @MainActor (Upload, @escaping @MainActor @Sendable (String) -> Void) async throws -> TranscriptionResponse
        var corrected: @MainActor (_ text: String, _ userID: String) -> String
        var publish: @MainActor (TranscriptSnapshot, _ balance: String, _ userID: String) -> Void
        var retract: @MainActor (TranscriptSnapshot, _ balance: String, _ userID: String) -> Void = { _, _, _ in }
        var account: @MainActor () -> String? = { KeyboardCredentialStore.owner }
        var inbox: KeyboardClipInbox?
        var liveModel: @MainActor (_ userID: String) -> String? = { _ in nil }
        var makeLiveTransport: (@MainActor (_ token: String, _ requestID: UUID) throws -> any LiveTranscriptionTransport)? = nil
        var liveResultTimeout: Duration = .seconds(15)
        var fallbackPatience: TimeInterval = 40
        var availabilityLifetime: TimeInterval = 2
        var stopTail: TimeInterval = 0.15
        var minimumDuration: TimeInterval = KeyboardClipInbox.shortestClip
        var stopWaitingAfter: TimeInterval = 8
        var maximumDuration: TimeInterval = RecordingSessionPolicy.maximumClipDuration
        var append: @MainActor (KeyboardClipWriter, Data) throws -> RecordingAudioLevelReading = { try $0.append($1) }
        var recordingDirectory: URL = FileManager.default.temporaryDirectory

        static var unavailable: Environment {
            Environment(
                microphoneGranted: { false }, credential: { nil }, makeCapture: { _ in nil },
                context: { _ in .empty }, transcribe: { _, _ in throw BackendClientError.invalidResponse },
                corrected: { text, _ in text }, publish: { _, _, _ in }, inbox: nil
            )
        }

        static var live: Environment {
            @MainActor func shared() -> UserDefaults { UserDefaults(suiteName: AppConstants.appGroup) ?? UserDefaults() }
            return Environment(
                microphoneGranted: { AVAudioApplication.shared.recordPermission == .granted },
                credential: { KeyboardCredentialStore.current() },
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
                publish: { snapshot, balance, userID in KeyboardLocalDictation.publish(snapshot, balance: balance, userID: userID) },
                retract: { snapshot, balance, userID in
                    SharedTranscriptStore.remove(id: snapshot.id, for: userID)
                    KeyboardPresenceStore.notifyChanged()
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
    var partialText: String {
        guard let clip, environment.account() == clip.credential.userID else { return "" }
        return heardText
    }
    private var heardText = ""

    func isCurrentAccount(_ userID: String) -> Bool {
        environment.account() == userID
    }

    private func hear(_ text: String, as userID: String) {
        guard environment.account() == userID else { return }
        heardText = text
        onChange?()
    }

    static func publish(_ snapshot: TranscriptSnapshot, balance: String, userID: String) {
        SharedTranscriptStore.publish(snapshot, for: userID)
        KeyboardPresenceStore.notifyChanged()
    }
    weak var hostView: UIView?
    var onChange: (() -> Void)?
    var onOutcome: ((Outcome) -> Void)?

    private let environment: Environment
    private var capture: (any KeyboardVoiceCapturing)?
    private var writer: KeyboardClipWriter?
    private var journal: KeyboardClipJournal?
    private var liveStream: LiveStream?
    private var liveUnavailableUserID: String?
    private var clip: Clip?
    private var level: RecordingAudioLevelSample?
    private var levelUptime: TimeInterval = 0
    private var finishRequested = false
    private var isStopping = false
    private var availability: (value: Bool, uptime: TimeInterval)?
    private var stopTask: Task<Void, Never>?
    private var transcribingSince: TimeInterval?
    private var waitKeepsDraft = false

    init(environment: Environment) {
        self.environment = environment
    }

    isolated deinit {
        stopTask?.cancel()
        liveStream?.session.end()
    }

    var isAvailable: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let availability, now >= availability.uptime, now - availability.uptime < environment.availabilityLifetime {
            return availability.value
        }
        let value = environment.microphoneGranted() && environment.credential() != nil
        availability = (value, now)
        return value
    }

    var levelSample: RecordingAudioLevelSample? {
        guard phase == .recording, let level,
              ProcessInfo.processInfo.systemUptime - levelUptime <= RecordingAudioLevelStore.freshnessWindow.upperBound
        else { return nil }
        return level
    }

    @discardableResult
    func start() -> Bool {
        availability = nil
        if phase == .idle { Self.removeAbandonedRecordings(in: environment.recordingDirectory) }
        guard phase == .idle, isAvailable, let hostView, let credential = environment.credential() else { return false }
        if capture == nil {
            capture = environment.makeCapture(hostView)
            capture?.onEvent = { [weak self] in self?.handle($0) }
        }
        guard let capture else { return false }
        clip = Clip(
            credential: credential,
            context: environment.context(credential.userID),
            recordingURL: environment.recordingDirectory
                .appendingPathComponent("\(Self.recordingPrefix)\(UUID().uuidString).m4a")
        )
        finishRequested = false
        isStopping = false
        heardText = ""
        level = nil
        setPhase(.starting)
        capture.start()
        return true
    }

    private static let recordingPrefix = "keyboard-clip-"

    static func removeAbandonedRecordings(in directory: URL, olderThan age: TimeInterval = 3600, now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where file.lastPathComponent.hasPrefix(recordingPrefix) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > age {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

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

    var canStopWaiting: Bool {
        guard phase == .transcribing, let transcribingSince else { return false }
        return ProcessInfo.processInfo.systemUptime - transcribingSince >= environment.stopWaitingAfter
    }

    func stopWaiting() {
        guard canStopWaiting else { return }
        guard let clip, isStillAccount(of: clip) else {
            conclude(.discarded)
            return
        }
        conclude(.failed("Stopped waiting — the text or the recording will be in History", keepsDraft: waitKeepsDraft))
    }

    func cancel() {
        guard phase == .starting || phase == .recording || isStopping else { return }
        stopTask?.cancel()
        capture?.cancel()
        liveStream?.session.cancel()
        liveStream = nil
        discardRecording()
        reset()
    }

    func keyboardWillDisappear() {
        if phase == .starting {
            cancel()
            return
        }
        guard phase == .recording || isStopping else { return }
        stopTask?.cancel()
        capture?.cancel()
        isStopping = true
        setPhase(.transcribing)
        transcribeRecording()
    }

    private func setPhase(_ phase: Phase) {
        guard self.phase != phase else { return }
        self.phase = phase
        onChange?()
    }

    private func reset() {
        stopTask = nil
        transcribingSince = nil
        waitKeepsDraft = false
        clip = nil
        writer = nil
        liveStream = nil
        level = nil
        heardText = ""
        finishRequested = false
        isStopping = false
        setPhase(.idle)
    }

    private func dropJournal() {
        if let journal { environment.inbox?.removeJournal(journal.requestID) }
        journal = nil
    }

    private func discardRecording() {
        dropJournal()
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
            guard isStillAccount(of: clip) else {
                abandon()
                return
            }
            do {
                writer = try KeyboardClipWriter(url: clip.recordingURL, sampleRate: sampleRate)
            } catch {
                capture?.cancel()
                discardRecording()
                conclude(.failed("Couldn't start recording — try again"))
                return
            }
            journal = try? environment.inbox?.beginJournal(for: KeyboardClip(
                requestID: clip.requestID, userID: clip.credential.userID, duration: 0,
                createdAt: clip.createdAt, context: clip.context, state: .uploading, updatedAt: clip.createdAt
            ), sampleRate: sampleRate)
            if !finishRequested {
                startLiveStream(for: clip, sampleRate: sampleRate)
            }
            setPhase(.recording)
            if finishRequested { beginStopping() }
        case let .samples(data):
            guard phase == .recording || isStopping, let writer, let clip else { return }
            guard isStillAccount(of: clip) else {
                abandon()
                return
            }
            guard writer.duration < environment.maximumDuration else { return }
            let reading: RecordingAudioLevelReading
            do {
                reading = try environment.append(writer, data)
            } catch {
                stopTask?.cancel()
                capture?.cancel()
                if writer.duration < environment.minimumDuration {
                    liveStream?.session.cancel()
                    liveStream = nil
                    discardRecording()
                    conclude(.failed("Couldn't save the recording — try again"))
                } else {
                    isStopping = true
                    setPhase(.transcribing)
                    transcribeRecording()
                }
                return
            }
            if let journal, (try? journal.append(data)) == nil {
                dropJournal()
            }
            if let liveStream, liveStream.session.outcome == nil, writer.duration <= environment.maximumDuration {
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
                stopTask?.cancel()
                isStopping = true
                transcribeRecording()
            }
        }
    }

    private func isStillAccount(of clip: Clip) -> Bool {
        environment.account() == clip.credential.userID
    }

    private func abandon() {
        stopTask?.cancel()
        capture?.cancel()
        liveStream?.session.cancel()
        liveStream = nil
        discardRecording()
        conclude(.discarded)
    }

    private func beginStopping(tail: TimeInterval? = nil) {
        guard phase == .recording, !isStopping else { return }
        isStopping = true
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
            self.hear(text, as: clip.credential.userID)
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
        guard let clip, let writer, isStillAccount(of: clip) else {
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
            conclude(.tooShort)
            return
        }
        setPhase(.transcribing)
        transcribingSince = ProcessInfo.processInfo.systemUptime
        waitKeepsDraft = live != nil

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
        if isSaved { dropJournal() } else { journal = nil }
        if let live, live.session.outcome == nil {
            live.converter.finish()
            live.session.commit(audioSeconds: duration)
        }
        let liveSession = live?.session
        let clipCreatedAt = clip.createdAt
        let upload = Upload(
            fileURL: fileURL, duration: duration, requestID: clip.requestID,
            credential: clip.credential, context: clip.context,
            patience: liveSession != nil ? environment.fallbackPatience : 0
        )
        Task { [weak self, environment] in
            let inbox = isSaved ? environment.inbox : nil
            let heartbeat = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(KeyboardClipInbox.heartbeat))
                    guard !Task.isCancelled else { break }
                    if let inbox { inbox.update(upload.requestID) } else { environment.inbox?.touchJournal(upload.requestID) }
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
                        self.hear(text, as: upload.credential.userID)
                    }
                }
                let text = environment.corrected(response.transcript, upload.credential.userID)
                let snapshot = TranscriptSnapshot(id: response.id, text: text, createdAt: Date(), chargeText: response.charge.formatted)
                var belongs = environment.account() == upload.credential.userID
                if belongs {
                    environment.publish(snapshot, response.balance.formatted, upload.credential.userID)
                    if environment.account() != upload.credential.userID {
                        environment.retract(snapshot, response.balance.formatted, upload.credential.userID)
                        belongs = false
                    }
                }
                if belongs {
                    inbox?.remove(upload.requestID)
                } else {
                    inbox?.update(upload.requestID, state: .failed)
                }
                if !isSaved {
                    try? FileManager.default.removeItem(at: upload.fileURL)
                    if belongs { environment.inbox?.removeJournal(upload.requestID) }
                }
                outcome = !belongs || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .discarded : .transcript(text, as: upload.credential.userID)
            } catch {
                let belongs = environment.account() == upload.credential.userID
                if (error as? BackendClientError)?.isNoSpeech == true {
                    inbox?.remove(upload.requestID)
                    if !isSaved {
                        try? FileManager.default.removeItem(at: upload.fileURL)
                        environment.inbox?.removeJournal(upload.requestID)
                    }
                    outcome = belongs ? .noSpeech : .discarded
                } else if !belongs {
                    if isSaved {
                        inbox?.update(upload.requestID, state: .failed)
                    } else {
                        try? FileManager.default.removeItem(at: upload.fileURL)
                        environment.inbox?.removeJournal(upload.requestID)
                    }
                    outcome = .discarded
                } else {
                    var kept = isSaved
                    if isSaved {
                        inbox?.update(upload.requestID, state: .failed)
                    } else if let inbox = environment.inbox, (try? inbox.store(
                        audioAt: upload.fileURL, clip: KeyboardClip(
                            requestID: upload.requestID, userID: upload.credential.userID, duration: upload.duration,
                            createdAt: clipCreatedAt, context: upload.context, state: .failed, updatedAt: Date()
                        ))) != nil {
                        kept = true
                        environment.inbox?.removeJournal(upload.requestID)
                    } else {
                        try? FileManager.default.removeItem(at: upload.fileURL)
                        kept = environment.inbox?.journalIDs().contains(upload.requestID) == true
                    }
                    outcome = .failed(Self.message(for: error, isSaved: kept), keepsDraft: liveSession != nil)
                }
            }
            guard let self, self.clip?.requestID == upload.requestID else { return }
            self.conclude(outcome)
        }
    }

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
