@preconcurrency import AVFoundation
import Foundation
import UIKit

/// Whether the VoiceType keyboard may use the microphone. The keyboard cannot
/// ask for it, so the app does, once.
enum MicrophoneAccess: Equatable {
    case undetermined
    case denied
    case granted

    static var current: MicrophoneAccess {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }
}

/// The keyboard records and transcribes by itself. The app keeps what it
/// could not finish: saved recordings wait in History to be retried.
@MainActor
final class RecordingController: NSObject, ObservableObject {
    typealias PartialTranscriptHandler = @MainActor @Sendable (String) -> Void

    @Published private(set) var microphoneAccess = MicrophoneAccess.current
    @Published private(set) var hasFailedTranscription = false
    @Published private(set) var failedTranscriptions: [FailedTranscriptionSnapshot] = []
    @Published private(set) var retryingTranscriptionID: UUID?
    @Published private(set) var retryErrorMessage: String?
    @Published private(set) var lastTranscript = SharedTranscriptStore.latest
    /// What the service has heard so far in the History recording being
    /// retried. A preview only: raw provider text, never inserted or saved.
    @Published private(set) var retryPartialTranscript = ""

    private var transcriptionBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var recoveryDirectoryOverride: URL?
    private lazy var recoveryQueue = RecordingRecoveryQueue(directory: failedRecordingDirectory)
    /// Where the keyboard leaves clips it recorded.
    var keyboardClipInbox: KeyboardClipInbox? = .shared
    var recoverJournals: @Sendable (KeyboardClipInbox) -> Int = { $0.recoverJournals() }
    private var journalRecovery: Task<Void, Never>?
    private weak var recoveryAccount: AccountStore?
    private var recoverySessionID: UUID?
    private var historyRetryTask: Task<Void, Never>?
    private var historyRetryWatchdog: Task<Void, Never>?
    private var historyRetryExecutionID: UUID?
    private weak var historyRetryAccount: AccountStore?
    private var historyRetrySessionID: UUID?
    private var historyRetryToken = ""
    private var permissionRequest: (() async -> Bool)?
    private var clipExporter: ((URL, URL, TimeInterval, TimeInterval) async throws -> Void)?
    private var transcriptionRequest: ((URL, TimeInterval, String, UUID, @escaping PartialTranscriptHandler) async throws -> TranscriptionResponse)?

    var failedTranscriptionDuration: TimeInterval {
        failedTranscriptions.first?.duration ?? 0
    }

    override init() {
        super.init()
        Self.removeLeftoverRetryCopies(in: FileManager.default.temporaryDirectory)
        restoreFailedTranscription()
    }

    /// A retry works on a copy of the saved recording and removes it when it
    /// ends. An app ended mid-retry leaves the copy behind, where signing
    /// out would not reach it: none is in use when the app starts.
    static func removeLeftoverRetryCopies(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(retryCopyPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static let retryCopyPrefix = "voicetype-history-"

    init(
        recoveryDirectory: URL,
        permissionRequest: (() async -> Bool)? = nil,
        clipExporter: ((URL, URL, TimeInterval, TimeInterval) async throws -> Void)? = nil,
        transcriptionRequest: ((URL, TimeInterval, String, UUID, @escaping PartialTranscriptHandler) async throws -> TranscriptionResponse)? = nil
    ) {
        recoveryDirectoryOverride = recoveryDirectory
        self.permissionRequest = permissionRequest
        self.clipExporter = clipExporter
        self.transcriptionRequest = transcriptionRequest
        super.init()
        restoreFailedTranscription()
    }

    func refreshLatest() {
        lastTranscript = SharedTranscriptStore.latest
    }

    func refreshMicrophoneAccess() {
        let access = MicrophoneAccess.current
        if microphoneAccess != access { microphoneAccess = access }
    }

    /// Shows the system prompt the first time. The keyboard records under
    /// this permission.
    func requestMicrophoneAccess() async {
        if let permissionRequest {
            microphoneAccess = await permissionRequest() ? .granted : .denied
            return
        }
        _ = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        refreshMicrophoneAccess()
    }

    func reconcileFailedTranscription(account: AccountStore) {
        let sessionChanged = recoverySessionID != nil && recoverySessionID != account.sessionID
        recoveryAccount = account
        recoverySessionID = account.sessionID
        if sessionChanged || !account.isSignedIn {
            retryErrorMessage = nil
        }
        if let retrySession = historyRetrySessionID,
           !account.matchesSession(retrySession, token: historyRetryToken) {
            cancelHistoryRetry()
        }
        guard account.isSignedIn else {
            if account.shouldDiscardPendingRecording, discardAllFailedTranscriptions() {
                keyboardClipInbox?.removeAll()
                account.pendingRecordingDiscarded()
            }
            publishFailedTranscriptions()
            return
        }
        // After a reinstall, the Keychain token is present before `/v1/me`
        // supplies `userID`. Wait until the owner is known before removing
        // other owners' recordings or adopting keyboard clips.
        guard !account.userID.isEmpty else {
            publishFailedTranscriptions()
            return
        }
        do { try recoveryQueue.removeOtherOwners(keeping: account.userID) }
        catch { retryErrorMessage = "A previous account's saved audio could not be removed. Try again after freeing storage." }
        adoptKeyboardClips(userID: account.userID)
        publishFailedTranscriptions()
    }

    /// The account changed. Saved recordings follow the account's own rule;
    /// a retry for the previous session stops.
    func cancel(discardFailed: Bool = true) {
        retryErrorMessage = nil
        if discardFailed, let account = recoveryAccount, !account.isSignedIn, account.shouldDiscardPendingRecording {
            _ = discardAllFailedTranscriptions()
        }
        if let account = historyRetryAccount, let sessionID = historyRetrySessionID,
           !account.matchesSession(sessionID, token: historyRetryToken) { cancelHistoryRetry() }
    }

    private var failedRecordingDirectory: URL {
        recoveryDirectoryOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingTranscription", isDirectory: true)
    }

    /// Clips the keyboard recorded and could not finish, because
    /// the upload failed or iOS ended the keyboard first. They join the saved
    /// recordings in History, where a retry reuses the clip's request ID.
    private func adoptKeyboardClips(userID: String) {
        guard !userID.isEmpty, let inbox = keyboardClipInbox else { return }
        recoverJournalsInBackground(inbox)
        inbox.sweep()
        for clip in inbox.clips() where clip.userID != userID { inbox.remove(clip.requestID) }
        for clip in inbox.abandoned() where clip.userID == userID {
            let recording = RecoverableRecording(
                fileURL: inbox.audioURL(for: clip.requestID), duration: clip.duration, clipStartTime: nil,
                requestID: clip.requestID, userID: clip.userID, createdAt: clip.createdAt, context: clip.context
            )
            if recoveryQueue.save(recording) { inbox.remove(clip.requestID) }
        }
    }

    private func recoverJournalsInBackground(_ inbox: KeyboardClipInbox) {
        guard journalRecovery == nil, !inbox.journalIDs().isEmpty else { return }
        let recover = recoverJournals
        journalRecovery = Task { [weak self] in
            let recovered = await Task.detached(priority: .utility) { recover(inbox) }.value
            guard let self else { return }
            self.journalRecovery = nil
            if recovered > 0, let account = self.recoveryAccount {
                self.reconcileFailedTranscription(account: account)
            }
        }
    }

    private func publishFailedTranscriptions() {
        guard let account = recoveryAccount, account.isSignedIn else {
            failedTranscriptions = []
            hasFailedTranscription = false
            return
        }
        failedTranscriptions = recoveryQueue.orderedRecordings.filter {
            $0.userID == account.userID
        }.map { FailedTranscriptionSnapshot(id: $0.requestID, createdAt: $0.createdAt, duration: $0.duration) }
        hasFailedTranscription = !failedTranscriptions.isEmpty
    }

    func discardFailedTranscription(id: UUID) {
        if retryingTranscriptionID == id { cancelHistoryRetry() }
        do {
            try recoveryQueue.remove(id: id)
            retryErrorMessage = nil
        } catch {
            retryErrorMessage = "The saved recording could not be deleted. Free some storage and try again."
        }
        publishFailedTranscriptions()
    }

    private static func isNoSpeech(_ error: Error) -> Bool {
        (error as? BackendClientError)?.isNoSpeech == true
    }

    /// A silent clip fails the same way on every retry, and each retry pays the
    /// provider again. Delete it instead of keeping it in History. If deletion
    /// fails, the clip shows in History like any other failure.
    private func discardSilentRecording(id: UUID) {
        try? recoveryQueue.remove(id: id)
        publishFailedTranscriptions()
    }

    @discardableResult
    private func discardAllFailedTranscriptions() -> Bool {
        cancelHistoryRetry()
        defer { publishFailedTranscriptions() }
        do {
            try recoveryQueue.removeAll()
            return true
        } catch {
            retryErrorMessage = "Saved audio could not be deleted. Free some storage and try again."
            return false
        }
    }

    private func restoreFailedTranscription() {
        _ = recoveryQueue
        publishFailedTranscriptions()
    }

    private func removeAudioUnlessRetained(at url: URL) {
        guard !recoveryQueue.containsAudio(at: url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func retryFailedTranscription(account: AccountStore) async {
        reconcileFailedTranscription(account: account)
        guard let id = failedTranscriptions.first?.id else { return }
        await retryFailedTranscription(id: id, account: account)
    }

    func retryFailedTranscription(id: UUID, account: AccountStore) async {
        guard historyRetryExecutionID == nil else { return }
        reconcileFailedTranscription(account: account)
        guard account.isSignedIn else {
            retryErrorMessage = "Sign in again to retry your saved recordings."
            return
        }
        guard let recording = recoveryQueue.recordings[id], recording.userID == account.userID else { return }
        let executionID = UUID()
        let sessionID = account.sessionID
        let token = account.token
        historyRetryExecutionID = executionID
        retryingTranscriptionID = id
        historyRetryAccount = account
        historyRetrySessionID = sessionID
        historyRetryToken = token
        retryErrorMessage = nil
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "VoiceTypeHistoryRetry") { [weak self] in
            Task { @MainActor [weak self] in self?.handleBackgroundTimeExpiration(for: executionID) }
        }
        transcriptionBackgroundTasks[executionID] = backgroundTask
        historyRetryWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.maximumTranscriptionWait))
            guard !Task.isCancelled, let self, self.historyRetryExecutionID == executionID else { return }
            self.cancelHistoryRetry()
            self.retryErrorMessage = "Retry timed out. The recording is still saved in History."
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finishHistoryRetry(recording: recording, executionID: executionID,
                                          account: account, sessionID: sessionID, token: token)
        }
        historyRetryTask = task
        await task.value
    }

    private func finishHistoryRetry(recording: RecoverableRecording, executionID: UUID,
                                    account: AccountStore, sessionID: UUID, token: String) async {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.retryCopyPrefix)source-\(UUID().uuidString).m4a")
        var preparedURL = sourceURL
        defer {
            endTranscriptionBackgroundTask(for: executionID)
            removeAudioUnlessRetained(at: sourceURL)
            if preparedURL != sourceURL { removeAudioUnlessRetained(at: preparedURL) }
            if historyRetryExecutionID == executionID {
                historyRetryTask = nil
                historyRetryExecutionID = nil
                retryingTranscriptionID = nil
                historyRetryWatchdog?.cancel()
                historyRetryWatchdog = nil
                historyRetryAccount = nil
                historyRetrySessionID = nil
                historyRetryToken = ""
                retryPartialTranscript = ""
                publishFailedTranscriptions()
            }
        }
        do {
            guard isCurrentHistoryRetry(executionID, account: account, sessionID: sessionID, token: token) else { return }
            try FileManager.default.copyItem(at: recording.fileURL, to: sourceURL)
            if let start = recording.clipStartTime {
                preparedURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.retryCopyPrefix)clip-\(UUID().uuidString).m4a")
                try await exportClip(sourceURL: sourceURL, outputURL: preparedURL, start: start, duration: recording.duration)
            }
            guard isCurrentHistoryRetry(executionID, account: account, sessionID: sessionID, token: token) else { return }
            let prepared = RecoverableRecording(fileURL: preparedURL, duration: recording.duration, clipStartTime: nil,
                                               requestID: recording.requestID, userID: recording.userID, createdAt: recording.createdAt, context: recording.context)
            guard recoveryQueue.save(prepared) else { throw RecorderError.failedToSaveAudio }
            let response = try await transcribe(fileURL: preparedURL, duration: recording.duration, token: token,
                                                requestID: recording.requestID) { [weak self] text in
                guard let self, self.historyRetryExecutionID == executionID else { return }
                self.retryPartialTranscript = text
            }
            guard isCurrentHistoryRetry(executionID, account: account, sessionID: sessionID, token: token) else { return }
            // A retried clip belongs in History, not in the field the keyboard
            // is typing into now.
            let text = DictationPreferencesStore.applyingCorrections(to: response.transcript, userID: recording.userID)
            SharedTranscriptStore.appendHistory(TranscriptSnapshot(id: response.id, text: text,
                createdAt: recording.createdAt, chargeText: response.charge.formatted))
            account.scheduleBalanceRefresh()
            do { try recoveryQueue.remove(id: recording.requestID) }
            catch { retryErrorMessage = "Transcription finished, but its saved audio could not be removed." }
        } catch {
            guard isCurrentHistoryRetry(executionID, account: account, sessionID: sessionID, token: token) else { return }
            if case BackendClientError.httpError(status: 401, message: _, context: .general, code: _) = error {
                // Keep the saved recording and return to Sign In so the user
                // does not tap Sign out in Settings and discard saved audio.
                account.signOut(preservePendingRecording: true)
                account.errorMessage = error.localizedDescription
                return
            }
            if Self.isNoSpeech(error) {
                discardSilentRecording(id: recording.requestID)
                // A silent clip is still charged, so the balance shown has changed.
                account.scheduleBalanceRefresh()
            }
            retryErrorMessage = error.localizedDescription
        }
    }

    private func isCurrentHistoryRetry(_ id: UUID, account: AccountStore, sessionID: UUID, token: String) -> Bool {
        historyRetryExecutionID == id && !Task.isCancelled && account.matchesSession(sessionID, token: token)
    }

    private func cancelHistoryRetry() {
        if let id = historyRetryExecutionID { endTranscriptionBackgroundTask(for: id) }
        historyRetryTask?.cancel()
        historyRetryTask = nil
        historyRetryWatchdog?.cancel()
        historyRetryWatchdog = nil
        historyRetryExecutionID = nil
        retryingTranscriptionID = nil
        historyRetryAccount = nil
        historyRetrySessionID = nil
        historyRetryToken = ""
        retryPartialTranscript = ""
    }

    /// Streams partial text to `onPartial` when the selected model and mode
    /// support it. Waits while the service finishes an earlier upload of the
    /// same recording, and then returns its transcript.
    private func transcribe(fileURL: URL, duration: TimeInterval, token: String, requestID: UUID,
                            onPartial: @escaping PartialTranscriptHandler) async throws -> TranscriptionResponse {
        if let transcriptionRequest { return try await transcriptionRequest(fileURL, duration, token, requestID, onPartial) }
        let recording = recoveryQueue.recordings[requestID]
        let context = recording?.context ?? .empty
        if DictationPreferencesStore.load(userID: recording?.userID ?? "").mode == .afterRecording {
            return try await BackendClient.transcribe(
                fileURL: fileURL, duration: duration, token: token, requestID: requestID, context: context,
                patience: Self.earlierAttemptPatience
            )
        }
        return try await BackendClient.transcribeStreaming(
            fileURL: fileURL, duration: duration, token: token, requestID: requestID, context: context,
            catalog: TranscriptionModelCatalogStore.load(), patience: Self.earlierAttemptPatience, onPartial: onPartial
        )
    }

    private func endTranscriptionBackgroundTask(for id: UUID) {
        guard let task = transcriptionBackgroundTasks.removeValue(forKey: id), task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
    }

    private func handleBackgroundTimeExpiration(for id: UUID) {
        endTranscriptionBackgroundTask(for: id)
        guard historyRetryExecutionID == id else { return }
        cancelHistoryRetry()
        retryErrorMessage = "Retry could not finish in the background. The recording is still saved in History."
    }

    private static let maximumTranscriptionWait: TimeInterval = 600
    /// How long a retry waits for an earlier upload of the same recording
    /// that the service is still finishing.
    private static let earlierAttemptPatience: TimeInterval = 40

    private func exportClip(sourceURL: URL, outputURL: URL, start: TimeInterval, duration: TimeInterval) async throws {
        if let clipExporter {
            try await clipExporter(sourceURL, outputURL, start, duration)
            return
        }
        let asset = AVURLAsset(url: sourceURL)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw RecorderError.failedToExport
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        let startTime = CMTime(seconds: start, preferredTimescale: 600)
        let endTime = CMTime(seconds: start + duration, preferredTimescale: 600)
        exportSession.timeRange = CMTimeRangeFromTimeToTime(start: startTime, end: endTime)

        let exportBox = ExportSessionBox(exportSession)
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                exportBox.session.exportAsynchronously {
                    switch exportBox.session.status {
                    case .completed:
                        continuation.resume()
                    case .failed, .cancelled:
                        continuation.resume(throwing: exportBox.session.error ?? RecorderError.failedToExport)
                    default:
                        continuation.resume(throwing: RecorderError.failedToExport)
                    }
                }
            }
        } onCancel: {
            exportBox.session.cancelExport()
        }
    }
}

private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(_ session: AVAssetExportSession) {
        self.session = session
    }
}

enum RecorderError: LocalizedError {
    case failedToExport
    case failedToSaveAudio

    var errorDescription: String? {
        switch self {
        case .failedToExport:
            "Recording could not be prepared for transcription."
        case .failedToSaveAudio:
            "The audio is retained while VoiceType stays open. Free storage before retrying from History."
        }
    }
}
