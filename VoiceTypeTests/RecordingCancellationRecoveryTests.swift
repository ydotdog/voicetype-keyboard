import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VoiceType

@Suite(.serialized)
@MainActor
struct RecordingCancellationRecoveryTests {
    private let ownerID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

    private func auth(_ userID: String) -> AuthResponse {
        AuthResponse(token: "capture-test-\(userID)", user: UserProfile(id: userID, email: nil),
                     balance: BalancePayload(balanceUSDMicros: 100, balanceCreditUnits: 100, formatted: "100 credits"))
    }

    private func waitUntil(
        _ condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<5_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition(), "The expected controller transition did not occur", sourceLocation: sourceLocation)
    }

    private func result(_ id: UUID, transcript: String? = nil) -> TranscriptionResponse {
        TranscriptionResponse(id: id.uuidString, transcript: transcript ?? "Recovered \(id)", model: "test",
            charge: ChargePayload(costUSDMicros: 1, costCreditUnits: 1, formatted: "1 credit", pricingBasis: "test"),
            balance: BalancePayload(balanceUSDMicros: 99, balanceCreditUnits: 99, formatted: "99 credits"))
    }

    /// What the backend returns for a silent clip.
    private let noSpeech = BackendClientError.httpError(
        status: 422, message: "No speech was detected in this recording. The audio was still processed and charged.",
        context: .general, code: "no_speech")
    /// The same response from a backend that predates `code`.
    private let uncodedSilence = BackendClientError.httpError(
        status: 422, message: "No speech was detected in this recording. The audio was still processed and charged.", context: .general)

    @Test func aRetryCopyLeftByAnAppThatWasEndedIsRemovedAtTheNextStart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("retry-copies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copies = ["voicetype-history-source-1.m4a", "voicetype-history-clip-2.m4a"].map(directory.appendingPathComponent)
        let other = directory.appendingPathComponent("something-else.m4a")
        for file in copies + [other] { try Data("audio".utf8).write(to: file) }

        RecordingController.removeLeftoverRetryCopies(in: directory)

        #expect(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func theAppAsksForTheMicrophoneOnBehalfOfTheKeyboard() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        var answer = false
        var prompts = 0
        let controller = fixture.controller(permissionRequest: { prompts += 1; return answer })
        await controller.requestMicrophoneAccess()
        #expect(controller.microphoneAccess == .denied)
        answer = true
        await controller.requestMicrophoneAccess()
        #expect(controller.microphoneAccess == .granted)
        #expect(prompts == 2)
    }

    @Test func historyRetryGoesToHistoryWithoutReplacingTheLatestTranscript() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let ids = try fixture.seedFailures(owner: ownerID, count: 2)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        // What the keyboard typed last. A retried clip must not take its place.
        let baseline = TranscriptSnapshot(id: "baseline", text: "Latest dictated text", createdAt: Date(timeIntervalSince1970: 1_700_000_000), chargeText: nil)
        SharedTranscriptStore.latest = baseline
        let controller = fixture.controller()
        defer { controller.cancel() }
        controller.reconcileFailedTranscription(account: account)
        let retry = Task { await controller.retryFailedTranscription(id: ids[0], account: account) }
        try await waitUntil { fixture.pendingTranscriptions.contains { $0.id == ids[0] } }
        #expect(controller.retryingTranscriptionID == ids[0])
        // A second tap while the first is in flight sends nothing more.
        await controller.retryFailedTranscription(id: ids[0], account: account)
        #expect(fixture.transcriptionCalls == [ids[0]])

        fixture.respond(to: ids[0], with: .success(result(ids[0])))
        await retry.value
        #expect(controller.retryingTranscriptionID == nil)
        #expect(SharedTranscriptStore.latest == baseline)
        #expect(SharedTranscriptStore.history.contains { $0.id == ids[0].uuidString })
        #expect(Set(controller.failedTranscriptions.map(\.id)) == [ids[1]])
    }

    @Test func aFailedRetryKeepsTheClipAndADeletedClipCannotComeBack() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let id = try #require(fixture.seedFailures(owner: ownerID, count: 1).first)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        let controller = fixture.controller()
        defer { controller.cancel() }
        let first = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        fixture.respond(to: id, with: .failure(BackendClientError.invalidResponse))
        await first.value
        #expect(controller.retryErrorMessage != nil)
        #expect(controller.failedTranscriptions.map(\.id) == [id])

        let second = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        controller.discardFailedTranscription(id: id)
        fixture.respond(to: id, with: .success(result(id)))
        await second.value
        #expect(controller.failedTranscriptions.isEmpty)
        #expect(controller.retryingTranscriptionID == nil)
        #expect(!SharedTranscriptStore.history.contains { $0.id == id.uuidString })
    }

    @Test func aRetryShowsHeardTextAndALostConnectionKeepsTheClipForASameKeyRetry() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let id = try #require(fixture.seedFailures(owner: ownerID, count: 1).first)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        let controller = fixture.controller()
        defer { controller.cancel() }
        let first = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        fixture.hear("Hello wor", in: id)
        #expect(controller.retryPartialTranscript == "Hello wor")
        fixture.respond(to: id, with: .failure(URLError(.networkConnectionLost)))
        await first.value
        #expect(controller.retryPartialTranscript.isEmpty)
        #expect(controller.failedTranscriptions.map(\.id) == [id])
        #expect(RecordingRecoveryQueue(directory: fixture.recoveryDirectory).recordings[id] != nil)

        // The service finished that clip; the same key returns it without a second charge.
        let retry = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { fixture.transcriptionCalls.count == 2 }
        #expect(fixture.transcriptionCalls == [id, id])
        fixture.hear("Hello", in: id)
        #expect(controller.retryPartialTranscript == "Hello")
        fixture.respond(to: id, with: .success(result(id, transcript: "Hello world.")))
        await retry.value
        #expect(controller.retryPartialTranscript.isEmpty)
        #expect(controller.failedTranscriptions.isEmpty)
        #expect(SharedTranscriptStore.history.contains { $0.id == id.uuidString && $0.text == "Hello world." })
    }

    @Test func silentHistoryRetryDeletesOnlyThatClip() async throws {
        for (error, keepsClip) in [(noSpeech, false), (uncodedSilence, true)] {
            let fixture = try CaptureFixture()
            defer { fixture.cleanUp() }
            let ids = try fixture.seedFailures(owner: ownerID, count: 2)
            let account = AccountStore(backend: CaptureAccountBackend())
            defer { account.signOut() }
            account.apply(auth: auth(ownerID))
            let controller = fixture.controller()
            defer { controller.cancel() }
            let retry = Task { await controller.retryFailedTranscription(id: ids[0], account: account) }
            try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
            fixture.respond(to: ids[0], with: .failure(error))
            await retry.value
            #expect(controller.retryingTranscriptionID == nil)
            #expect(controller.retryErrorMessage == error.localizedDescription)
            #expect(Set(controller.failedTranscriptions.map(\.id)) == (keepsClip ? Set(ids) : [ids[1]]))
            let queue = RecordingRecoveryQueue(directory: fixture.recoveryDirectory)
            #expect((queue.recordings[ids[0]] != nil) == keepsClip)
            #expect(queue.recordings[ids[1]] != nil)
        }
    }


    @Test func expiredRetryRetainsOriginalIDForSameOwnerAndRejectsLateCompletion() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let id = try #require(fixture.seedFailures(owner: ownerID, count: 1).first)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        let controller = fixture.controller()
        let first = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        account.signOut(preservePendingRecording: true)
        controller.cancel(discardFailed: false)
        controller.reconcileFailedTranscription(account: account)
        fixture.respond(to: id, with: .success(result(id)))
        await first.value
        #expect(controller.failedTranscriptions.isEmpty)
        #expect(!SharedTranscriptStore.history.contains { $0.id == id.uuidString })
        account.apply(auth: auth(ownerID))
        controller.reconcileFailedTranscription(account: account)
        #expect(controller.failedTranscriptions.first?.id == id)
        let second = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        #expect(fixture.transcriptionCalls == [id, id])
        fixture.respond(to: id, with: .failure(BackendClientError.invalidResponse))
        await second.value
        #expect(controller.failedTranscriptions.first?.id == id)
    }


    @Test func explicitLogoutDiscardsSavedClipsAndADifferentOwnerCannotRestoreThem() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let account = AccountStore()
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        _ = try fixture.seedFailures(owner: ownerID, count: 1)
        let controller = fixture.controller()
        controller.reconcileFailedTranscription(account: account)
        #expect(controller.hasFailedTranscription)
        account.signOut()
        controller.cancel(discardFailed: account.shouldDiscardPendingRecording)
        #expect(!controller.hasFailedTranscription)
        #expect(RecordingRecoveryQueue(directory: fixture.recoveryDirectory).recordings.isEmpty)

        account.apply(auth: auth(ownerID))
        _ = try fixture.seedFailures(owner: ownerID, count: 1)
        account.signOut(preservePendingRecording: true)
        controller.cancel(discardFailed: false)
        #expect(RecordingRecoveryQueue(directory: fixture.recoveryDirectory).recordings.count == 1)
        // The app is opened again and someone else signs in.
        let reopened = fixture.controller()
        account.apply(auth: auth("bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"))
        reopened.reconcileFailedTranscription(account: account)
        #expect(!reopened.hasFailedTranscription)
        #expect(RecordingRecoveryQueue(directory: fixture.recoveryDirectory).recordings.isEmpty)
    }

    @Test func historyRetry401SignsOutWhilePreservingSavedRecording() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let id = try #require(fixture.seedFailures(owner: ownerID, count: 1).first)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        let controller = fixture.controller()
        defer { controller.cancel() }
        controller.reconcileFailedTranscription(account: account)

        let retry = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        fixture.respond(to: id, with: .failure(BackendClientError.httpError(
            status: 401, message: "Your session expired. Sign in again.", context: .general
        )))
        await retry.value

        #expect(!account.isSignedIn)
        #expect(!account.shouldDiscardPendingRecording)
        #expect(account.errorMessage == "Your session expired. Sign in again.")
        // Reconciling the expired sign-out keeps the audio on disk for the owner.
        controller.reconcileFailedTranscription(account: account)
        #expect(RecordingRecoveryQueue(directory: fixture.recoveryDirectory).recordings[id] != nil)
    }

    @Test func retryErrorMessageClearsOnSignOutAndAccountSwitch() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanUp() }
        let id = try #require(fixture.seedFailures(owner: ownerID, count: 1).first)
        let account = AccountStore(backend: CaptureAccountBackend())
        defer { account.signOut() }
        account.apply(auth: auth(ownerID))
        let controller = fixture.controller()
        defer { controller.cancel() }
        controller.reconcileFailedTranscription(account: account)

        let retry = Task { await controller.retryFailedTranscription(id: id, account: account) }
        try await waitUntil { !fixture.pendingTranscriptions.isEmpty }
        fixture.respond(to: id, with: .failure(BackendClientError.invalidResponse))
        await retry.value
        #expect(controller.retryErrorMessage != nil)

        // Switching to another account clears the previous account's retry error.
        account.apply(auth: auth("bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"))
        controller.reconcileFailedTranscription(account: account)
        #expect(controller.retryErrorMessage == nil)
    }

    @Test func voiceHeroHandlesNegativeTimeWithoutCrashing() {
        let host = UIHostingController(rootView: VoiceHero(time: -12.0))
        host.view.frame = CGRect(x: 0, y: 0, width: 360, height: 220)
        host.view.layoutIfNeeded()
        #expect(host.view.bounds.width == 360)
    }
}

@MainActor
private final class CaptureFixture {
    static let audioBytes = Data("finalized captured audio prefix".utf8)
    let directory: URL
    let recoveryDirectory: URL
    var transcriptionCalls: [UUID] = []
    var pendingTranscriptions: [(id: UUID, continuation: CheckedContinuation<TranscriptionResponse, Error>)] = []
    var partialHandlers: [UUID: RecordingController.PartialTranscriptHandler] = [:]

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("capture-recovery-\(UUID().uuidString)")
        recoveryDirectory = directory.appendingPathComponent("pending", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func controller(permissionRequest: @escaping () async -> Bool = { true }) -> RecordingController {
        let controller = RecordingController(
            recoveryDirectory: recoveryDirectory,
            permissionRequest: permissionRequest,
            transcriptionRequest: { [self] _, _, _, id, onPartial in
                transcriptionCalls.append(id)
                partialHandlers[id] = onPartial
                return try await withCheckedThrowingContinuation { pendingTranscriptions.append((id, $0)) }
            }
        )
        // Clips a keyboard on this simulator left behind are not part of these tests.
        controller.keyboardClipInbox = nil
        return controller
    }

    func seedFailures(owner: String, count: Int) throws -> [UUID] {
        let queue = RecordingRecoveryQueue(directory: recoveryDirectory)
        return try (0..<count).map { _ in
            let id = UUID()
            let file = directory.appendingPathComponent("failed-\(id).m4a")
            try Self.audioBytes.write(to: file)
            try #require(queue.save(RecoverableRecording(fileURL: file, duration: 5, clipStartTime: nil,
                                                        requestID: id, userID: owner)))
            return id
        }
    }

    /// Reports the text heard so far, as a streaming response does.
    func hear(_ text: String, in id: UUID) {
        partialHandlers[id]?(text)
    }

    func respond(to id: UUID, with result: Result<TranscriptionResponse, Error>) {
        guard let index = pendingTranscriptions.firstIndex(where: { $0.id == id }) else { return }
        pendingTranscriptions.remove(at: index).continuation.resume(with: result)
    }

    func cleanUp() {
        pendingTranscriptions.forEach { $0.continuation.resume(throwing: CancellationError()) }
        pendingTranscriptions = []
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private struct CaptureAccountBackend: AccountBackend {
    func signInWithApple(identityToken: String, authorizationCode: String?, email: String?, fullName: String?) async throws -> AuthResponse {
        throw BackendClientError.invalidResponse
    }
    func me(token: String) async throws -> MeResponse { throw BackendClientError.invalidResponse }
    func deleteAccount(token: String) async throws { throw BackendClientError.invalidResponse }
}
