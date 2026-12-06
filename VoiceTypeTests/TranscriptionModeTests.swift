import Foundation
import Testing
@testable import VoiceType

// Uploads run against an in-process URLProtocol stub: nothing reaches the network or the service.
@Suite(.serialized)
@MainActor
struct TranscriptionModeTests {
    private static let pendingDetail = "This recording is still being transcribed. Retry in up to 30 seconds."

    // MARK: Upload while an earlier attempt is still running

    @Test func anUploadWaitsForTheEarlierAttemptToFinish() async throws {
        let id = UUID()
        let file = try Self.recordingFile()
        let session = Self.stubSession()
        defer {
            session.invalidateAndCancel()
            PendingUploadStub.shared.clear(id)
            try? FileManager.default.removeItem(at: file)
        }
        let pending = try JSONSerialization.data(withJSONObject: ["detail": Self.pendingDetail])
        let finished = try Data(Self.transcriptJSON(id: "earlier-finished", transcript: "Finished earlier.").utf8)
        PendingUploadStub.shared.stub(id, [
            .init(status: 409, retryAfter: "1", body: pending),
            .init(status: 200, retryAfter: nil, body: finished),
        ])

        let started = Date()
        let response = try await BackendClient.transcribe(
            fileURL: file, duration: 2, token: "upload-test-token", requestID: id, patience: 5, session: session
        )
        #expect(response.id == "earlier-finished")
        #expect(response.transcript == "Finished earlier.")
        #expect(PendingUploadStub.shared.requests(for: id).count == 2)
        #expect(Date().timeIntervalSince(started) >= 0.9)
    }

    @Test func anUploadToABusyServiceIsSentAgainInsteadOfFailing() async throws {
        let id = UUID()
        let file = try Self.recordingFile()
        let session = Self.stubSession()
        defer {
            session.invalidateAndCancel()
            PendingUploadStub.shared.clear(id)
            try? FileManager.default.removeItem(at: file)
        }
        let busy = try JSONSerialization.data(withJSONObject: ["detail": "Transcription service is busy. Please retry shortly."])
        let finished = try Data(Self.transcriptJSON(id: "after-busy", transcript: "Sent again.").utf8)
        PendingUploadStub.shared.stub(id, [
            .init(status: 503, retryAfter: "1", body: busy),
            .init(status: 200, retryAfter: nil, body: finished),
        ])
        // No patience asked for: busy is not an earlier attempt, and costs nothing to ask again.
        let response = try await BackendClient.transcribe(
            fileURL: file, duration: 2, token: "upload-test-token", requestID: id, session: session
        )
        #expect(response.id == "after-busy")
        #expect(PendingUploadStub.shared.requests(for: id).count == 2)
    }

    @Test func anImpatientUploadReportsTheEarlierAttemptStillRunning() async throws {
        let id = UUID()
        let file = try Self.recordingFile()
        let session = Self.stubSession()
        defer {
            session.invalidateAndCancel()
            PendingUploadStub.shared.clear(id)
            try? FileManager.default.removeItem(at: file)
        }
        let pending = try JSONSerialization.data(withJSONObject: ["detail": Self.pendingDetail])
        PendingUploadStub.shared.stub(id, [.init(status: 409, retryAfter: "30", body: pending)])

        do {
            _ = try await BackendClient.transcribe(
                fileURL: file, duration: 2, token: "upload-test-token", requestID: id, session: session
            )
            Issue.record("A pending attempt should fail an upload without patience")
        } catch let error as BackendClientError {
            guard case let .httpError(status, message, _, _) = error else {
                Issue.record("Unexpected error \(error)")
                return
            }
            #expect(status == 409)
            #expect(message == Self.pendingDetail)
            #expect(error.localizedDescription == Self.pendingDetail)
        }
        #expect(PendingUploadStub.shared.requests(for: id).count == 1)
    }

    @Test func aConflictWithoutRetryAfterIsNotRetried() async throws {
        let id = UUID()
        let file = try Self.recordingFile()
        let session = Self.stubSession()
        defer {
            session.invalidateAndCancel()
            PendingUploadStub.shared.clear(id)
            try? FileManager.default.removeItem(at: file)
        }
        let conflict = try JSONSerialization.data(withJSONObject: ["detail": "This request key was already used."])
        PendingUploadStub.shared.stub(id, [.init(status: 409, retryAfter: nil, body: conflict)])

        await #expect(throws: BackendClientError.self) {
            _ = try await BackendClient.transcribe(
                fileURL: file, duration: 2, token: "upload-test-token", requestID: id, patience: 5, session: session
            )
        }
        #expect(PendingUploadStub.shared.requests(for: id).count == 1)
    }

    // MARK: Preferences

    @Test func savedModeDecodesSafely() throws {
        let unknown = try JSONDecoder().decode(
            DictationPreferences.self, from: Data(#"{"mode":"telepathy","liveModel":"gpt-transcribe"}"#.utf8)
        )
        #expect(unknown.mode == .streaming)
        #expect(unknown.liveModel == "gpt-transcribe")

        let live = DictationPreferences(mode: .live, liveModel: "gpt-live-transcribe")
        let liveRoundTrip = try JSONDecoder().decode(DictationPreferences.self, from: JSONEncoder().encode(live))
        #expect(liveRoundTrip == live)

        let afterRecording = DictationPreferences(mode: .afterRecording)
        let roundTrip = try JSONDecoder().decode(DictationPreferences.self, from: JSONEncoder().encode(afterRecording))
        #expect(roundTrip == afterRecording)

        #expect(DictationPreferences().mode == .streaming)
        let older = try JSONDecoder().decode(DictationPreferences.self, from: Data(#"{"languages":["en"]}"#.utf8))
        #expect(older.mode == .streaming)
        #expect(older.liveModel == nil)
        let english: [DictationLanguage] = [.english]
        #expect(older.languages == english)
    }

    @Test func catalogDecodesLiveModelsWhenPresentAndOmitsThemWhenAbsent() throws {
        let older = try JSONDecoder().decode(TranscriptionModelCatalog.self, from: Data("""
        {"default_model":"gpt-transcribe","default_model_name":"GPT Transcribe","models":[]}
        """.utf8))
        #expect(older.defaultModel == "gpt-transcribe")
        #expect(older.realtime == nil)

        let current = try JSONDecoder().decode(TranscriptionModelCatalog.self, from: Data("""
        {"default_model":"gpt-transcribe","default_model_name":"GPT Transcribe","models":[],
         "realtime":{"available":true,"default_model":"gpt-live-transcribe","models":[
           {"id":"gpt-live-transcribe","name":"GPT Live Transcribe","recommended":true,"live_only":true,
            "text_timing":"while_speaking","retires_on":null,"pricing_basis":"audio_minutes",
            "credit_units_per_minute":29144,"formatted_per_minute":"29,144 credits/min"}
         ]}}
        """.utf8))
        #expect(current.defaultModel == "gpt-transcribe")
        #expect(current.realtime?.available == true)
        #expect(current.realtime?.defaultModel == "gpt-live-transcribe")
        #expect(current.realtime?.models.map(\.id) == ["gpt-live-transcribe"])
    }

    // MARK: Settings

    @Test func settingsExplainWhenAModelCannotStream() {
        let catalog = Self.catalog()
        for mode in [TranscriptionMode.afterRecording, .streaming] {
            #expect(TranscriptionModelSettingsView.note(for: mode, model: nil, in: catalog) == nil)
            #expect(TranscriptionModelSettingsView.note(for: mode, model: nil, in: nil) == nil)
        }
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: catalog)
                == "Live is unavailable. Recordings upload when you stop.")
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: nil)
                == "Loading Live. Until then, recordings upload when you stop.")

        let whisper = TranscriptionModelOption(
            id: "whisper-1", name: "Whisper", recommended: false, streaming: false, retiresOn: nil,
            pricingBasis: "duration", creditUnitsPerMinute: 10_286, formattedPerMinute: "10,286 credits/min"
        )
        let withWhisper = TranscriptionModelCatalog(defaultModel: catalog.defaultModel, defaultModelName: catalog.defaultModelName,
                                                    models: catalog.models + [whisper])
        let noStreaming = "Whisper doesn't stream, so its text appears when it's done."
        #expect(TranscriptionModelSettingsView.note(for: .streaming, model: "whisper-1", in: withWhisper) == noStreaming)
        #expect(TranscriptionModelSettingsView.note(for: .afterRecording, model: "whisper-1", in: withWhisper) == nil)

        // Automatic follows the service default, which may not stream either.
        let whisperByDefault = TranscriptionModelCatalog(defaultModel: "whisper-1", defaultModelName: "Whisper",
                                                         models: catalog.models + [whisper])
        #expect(TranscriptionModelSettingsView.note(for: .streaming, model: nil, in: whisperByDefault) == noStreaming)
    }

    @Test func eachModeHasACaption() {
        let titles = TranscriptionMode.allCases.map(TranscriptionModelSettingsView.title(for:))
        #expect(titles == ["After recording", "Streaming", "Live"])
        for mode in TranscriptionMode.allCases {
            #expect(!TranscriptionModelSettingsView.caption(for: mode).isEmpty)
        }
        #expect(TranscriptionModelSettingsView.liveFooter.contains("30 days"))
        #expect(TranscriptionModelSettingsView.liveFooter.contains("even if you cancel"))
    }

    @Test func homeNamesTheModelNewRecordingsUse() {
        let catalog = Self.catalog()
        var preferences = DictationPreferences()
        // Automatic names the model it stands for.
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "Auto · GPT Transcribe")
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: nil) == "Automatic")

        preferences.model = "gpt-transcribe"
        #expect(TranscriptionQuickSettings.selection(preferences, in: catalog) == "gpt-transcribe")
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "GPT Transcribe")

        // A choice the service no longer lists reads as Automatic, as it records.
        preferences.model = "retired"
        #expect(TranscriptionQuickSettings.selection(preferences, in: catalog) == nil)
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "Auto · GPT Transcribe")
    }

    // MARK: Helpers

    private static func transcriptJSON(id: String, transcript: String) throws -> String {
        let object: [String: Any] = [
            "id": id,
            "transcript": transcript,
            "model": "gpt-transcribe",
            "charge": [
                "cost_usd_micros": 486, "cost_credit_units": 486,
                "formatted": "486 credits", "pricing_basis": "provider_audio_price",
            ] as [String: Any],
            "balance": [
                "balance_usd_micros": 99_514, "balance_credit_units": 99_514, "formatted": "99,514 credits",
            ] as [String: Any],
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func catalog() -> TranscriptionModelCatalog {
        TranscriptionModelCatalog(
            defaultModel: "gpt-transcribe", defaultModelName: "GPT Transcribe",
            models: [
                TranscriptionModelOption(
                    id: "gpt-transcribe", name: "GPT Transcribe", recommended: true, streaming: true, retiresOn: nil,
                    pricingBasis: "provider_audio_price", creditUnitsPerMinute: 7_715, formattedPerMinute: "About 7,715 credits"
                ),
            ]
        )
    }

    private static func recordingFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pending-upload-\(UUID().uuidString).m4a")
        try Data("inert upload audio".utf8).write(to: url)
        return url
    }

    private static func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingUploadURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

// MARK: - Doubles

/// Replies for uploads, by request key.
private final class PendingUploadStub: @unchecked Sendable {
    static let shared = PendingUploadStub()

    struct Reply {
        let status: Int
        let retryAfter: String?
        let body: Data
    }

    private let lock = NSLock()
    private var replies: [String: [Reply]] = [:]
    private var received: [String: [Date]] = [:]

    func stub(_ id: UUID, _ replies: [Reply]) {
        lock.withLock { self.replies[id.uuidString] = replies }
    }

    func requests(for id: UUID) -> [Date] {
        lock.withLock { received[id.uuidString] ?? [] }
    }

    func clear(_ id: UUID) {
        lock.withLock {
            replies[id.uuidString] = nil
            received[id.uuidString] = nil
        }
    }

    /// The last reply repeats.
    fileprivate func next(for key: String?) -> Reply? {
        guard let key else { return nil }
        return lock.withLock {
            received[key, default: []].append(Date())
            guard let reply = replies[key]?.first else { return nil }
            if (replies[key]?.count ?? 0) > 1 { replies[key]?.removeFirst() }
            return reply
        }
    }
}

private final class PendingUploadURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client else { return }
        let stubbed = PendingUploadStub.shared.next(for: request.value(forHTTPHeaderField: "Idempotency-Key"))
        var headers = ["Content-Type": "application/json"]
        if let retryAfter = stubbed?.retryAfter { headers["Retry-After"] = retryAfter }
        guard let url = request.url, let reply = stubbed,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: reply.body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
