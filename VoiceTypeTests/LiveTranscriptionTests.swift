import AVFoundation
import Foundation
import Testing
@testable import VoiceType

// Live sessions run against a fake socket: nothing reaches the network,
// the microphone or the service.
@Suite(.serialized)
@MainActor
struct LiveTranscriptionTests {
    private let ownerID = "dddddddd-1111-4444-8888-dddddddddddd"
    private static let cancelMessage = #"{"type":"cancel"}"#
    private static let noSpeechDetail = "No speech was detected in this recording. Nothing was charged."

    // MARK: Messages

    @Test func startMessageWithoutHintsNamesOnlyTheFormatAndModel() throws {
        let start = try Self.object(LiveTranscriptionSession.startMessage(model: "gpt-live-transcribe", context: .empty))
        #expect(start.keys.sorted() == ["format", "model", "type"])
        #expect(start["type"] as? String == "start")
        #expect(start["format"] as? String == "pcm_s16le_24000_mono")
        #expect(start["model"] as? String == "gpt-live-transcribe")
    }

    @Test func startMessageSendsHintsAsJSONTextLikeTheUploadForm() throws {
        let context = DictationContext(languages: ["en", "zh-Hans"], vocabulary: ["VoiceType", "衢州"])
        let start = try Self.object(LiveTranscriptionSession.startMessage(model: "gpt-transcribe", context: context))
        #expect(start["model"] as? String == "gpt-transcribe")
        #expect(start["preferred_languages"] as? String == #"["en","zh-Hans"]"#)
        #expect(start["vocabulary"] as? String == #"["VoiceType","衢州"]"#)
    }

    @Test func commitMessageClampsTheRecordedLength() {
        let cases: [(seconds: TimeInterval, expected: String)] = [
            (3.14159, "3.14"), (0, "0.00"), (-2, "0.00"), (900, "600.00"), (.nan, "0.00"), (.infinity, "0.00"),
        ]
        for (seconds, expected) in cases {
            #expect(LiveTranscriptionSession.commitMessage(audioSeconds: seconds) == #"{"type":"commit","audio_seconds":\#(expected)}"#)
        }
    }

    @Test func theLiveRequestUsesTheServiceSocketAndRequestKey() throws {
        let id = UUID()
        let request = try BackendClient.liveTranscriptionRequest(token: "live-test-token", requestID: id)
        let configured = (Bundle.main.object(forInfoDictionaryKey: "VoiceTypeBackendURL") as? String).flatMap { URL(string: $0) }
        let base = try #require(configured)
        let url = try #require(request.url)
        #expect(url.scheme == (base.scheme == "http" ? "ws" : "wss"))
        #expect(url.host() == base.host())
        #expect(url.path().hasSuffix("/v1/realtime/transcriptions"))
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == id.uuidString)
        #expect(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "voicetype.realtime.v1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer live-test-token")
        #expect(!request.allowsConstrainedNetworkAccess)
    }

    // MARK: Session

    @Test func sendsTheStartMessageThenAudioInOrderThenTheCommit() async throws {
        let transport = FakeLiveTransport()
        let session = makeSession(transport)
        defer { session.cancel() }
        session.audio.append(Data(repeating: 1, count: 4_800))
        session.audio.append(Data())
        session.audio.append(Data(repeating: 2, count: 2_400))
        session.commit(audioSeconds: 0.15)
        // Audio after the commit belongs to no recording.
        session.audio.append(Data(repeating: 3, count: 4_800))
        try await eventually { session.isCommitted }

        let first = try #require(transport.sentTexts.first)
        let start = try Self.object(first)
        #expect(start["type"] as? String == "start")
        let expected: [LiveTranscriptionMessage] = [
            .data(Data(repeating: 1, count: 4_800)),
            .data(Data(repeating: 2, count: 2_400)),
            .text(#"{"type":"commit","audio_seconds":0.15}"#),
        ]
        #expect(Array(transport.sent.dropFirst()) == expected)
        #expect(Self.summary(session.outcome) == "pending")

        try transport.deliver(Self.doneEvent(id: "live-1", transcript: "Hello world."))
        let outcome = await session.result()
        guard case let .transcribed(response) = outcome else {
            Issue.record("Expected a transcript, got \(Self.summary(outcome))")
            return
        }
        #expect(response.id == "live-1")
        #expect(response.transcript == "Hello world.")
        #expect(response.charge.costCreditUnits == 486)
        #expect(transport.isClosed)
    }

    @Test func reportsPartialTextAndIgnoresOtherEvents() async throws {
        let transport = FakeLiveTransport()
        let heard = Heard()
        let session = makeSession(transport, heard: heard)
        defer { session.cancel() }
        transport.deliver(#"{"type":"ready","session_id":"rt-1","model":"gpt-live-transcribe","text_timing":"while_speaking","credit_units_per_minute":29144}"#)
        transport.deliver(#"{"type":"partial","text":"  Hello","truncated":false}"#)
        transport.deliver(#"{"type":"partial","text":"   "}"#)
        transport.deliver(#"{"type":"partial","text":"end of a long sentence","truncated":true}"#)
        transport.deliver(#"{"type":"usage","seconds":1.2}"#)
        transport.deliver("not json")
        transport.deliverBinary(Data([0, 1, 2]))
        transport.deliver(#"{"type":"partial","text":"Last"}"#)
        try await eventually { heard.texts.count == 3 }
        #expect(heard.texts == ["Hello", "…end of a long sentence", "Last"])
        #expect(Self.summary(session.outcome) == "pending")
    }

    @Test func noSpeechIsRejectedLikeTheUploadWouldBe() async throws {
        let transport = FakeLiveTransport()
        let session = makeSession(transport)
        defer { session.cancel() }
        session.commit(audioSeconds: 1)
        try transport.deliver(Self.errorEvent(code: "no_speech", status: 422, detail: Self.noSpeechDetail))
        let outcome = await session.result()
        #expect(Self.summary(outcome) == "rejected: 422 no_speech")
        guard case let .rejected(error) = outcome else { return }
        #expect(error.isNoSpeech)
        #expect(error.localizedDescription == Self.noSpeechDetail)
        #expect(transport.isClosed)
    }

    @Test(arguments: [
        "provider_error", "busy", "timeout", "too_long", "superseded", "fallback_required", "key_used",
        "credit_exhausted", "insufficient_credit", "server_restarting", "disconnected", "realtime_unavailable",
        "unsupported_model", "invalid_request", "rate_limited", "protocol_error", "unauthorized", "internal_error",
    ])
    func otherServiceErrorsUploadTheRecording(code: String) async throws {
        let transport = FakeLiveTransport()
        let session = makeSession(transport)
        defer { session.cancel() }
        session.commit(audioSeconds: 1)
        try transport.deliver(Self.errorEvent(code: code))
        let outcome = await session.result()
        #expect(Self.summary(outcome) == "upload: \(code)")
        #expect(transport.isClosed)
    }

    @Test func aCancelledSessionAndAnUncodedErrorSettleWithoutGuessing() async throws {
        let cancelled = FakeLiveTransport()
        let first = makeSession(cancelled)
        defer { first.cancel() }
        try cancelled.deliver(Self.errorEvent(code: "cancelled", status: 499))
        let firstOutcome = await first.result()
        #expect(Self.summary(firstOutcome) == "cancelled")

        let uncoded = FakeLiveTransport()
        let second = makeSession(uncoded)
        defer { second.cancel() }
        try uncoded.deliver(Self.errorEvent(code: nil))
        let secondOutcome = await second.result()
        #expect(Self.summary(secondOutcome) == "upload: -")
        #expect(uncoded.isClosed)
    }

    @Test func cancelSendsOnlyACancelAndDropsLaterAudio() async throws {
        let transport = FakeLiveTransport()
        let session = makeSession(transport)
        try await eventually { transport.sentTexts.count == 1 }
        session.cancel()
        session.audio.append(Data(repeating: 4, count: 4_800))
        #expect(Self.summary(session.outcome) == "cancelled")
        try await eventually { transport.isClosed }
        #expect(transport.sentTexts.count == 2)
        #expect(transport.sentTexts.last == Self.cancelMessage)
        #expect(transport.sentFrames.isEmpty)
        #expect(!session.isCommitted)
    }

    @Test func endCancelsARecordingButKeepsACommittedOneForItsUpload() async throws {
        let recording = FakeLiveTransport()
        let first = makeSession(recording)
        first.end()
        #expect(Self.summary(first.outcome) == "cancelled")
        try await eventually { recording.isClosed }
        // Ended before its start message went out: only the cancel follows.
        #expect(recording.sentTexts == [Self.cancelMessage])

        let committed = FakeLiveTransport()
        let second = makeSession(committed)
        defer { second.cancel() }
        second.commit(audioSeconds: 2)
        try await eventually { second.isCommitted }
        second.end()
        #expect(Self.summary(second.outcome) == "upload: -")
        #expect(committed.isClosed)
        #expect(committed.sentTexts.last == #"{"type":"commit","audio_seconds":2.00}"#)
    }

    @Test func aSlowResultUploadsTheRecording() async throws {
        let transport = FakeLiveTransport()
        let session = makeSession(transport, resultTimeout: .milliseconds(50))
        defer { session.cancel() }
        session.commit(audioSeconds: 1)
        let outcome = await session.result()
        #expect(Self.summary(outcome) == "upload: timeout")
        #expect(transport.isClosed)
    }

    @Test func aConnectionThatFallsTenSecondsBehindUploadsTheRecording() async throws {
        let transport = FakeLiveTransport()
        transport.holdsSends = true
        let session = makeSession(transport)
        defer { session.cancel() }
        // The start message is stuck on the socket, so no audio leaves.
        try await eventually { transport.sent.count == 1 }
        for _ in 0..<LiveAudioInput.backlogLimit {
            session.audio.append(Data(repeating: 5, count: 4_800))
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.sent.count == 1)
        #expect(Self.summary(session.outcome) == "pending")

        session.audio.append(Data(repeating: 6, count: 4_800))
        try await eventually { Self.summary(session.outcome) == "upload: backlog" }
        #expect(transport.isClosed)
    }

    @Test func connectionProblemsUploadTheRecording() async throws {
        let dropped = FakeLiveTransport()
        let first = makeSession(dropped)
        defer { first.cancel() }
        dropped.fail(URLError(.networkConnectionLost))
        let firstOutcome = await first.result()
        #expect(Self.summary(firstOutcome) == "upload: -")

        let offline = FakeLiveTransport()
        offline.sendError = URLError(.notConnectedToInternet)
        let second = makeSession(offline)
        defer { second.cancel() }
        let secondOutcome = await second.result()
        #expect(Self.summary(secondOutcome) == "upload: -")
        #expect(offline.sent.isEmpty)
        #expect(offline.isClosed)

        let garbled = FakeLiveTransport()
        let third = makeSession(garbled)
        defer { third.cancel() }
        third.commit(audioSeconds: 1)
        garbled.deliver(#"{"type":"done","id":"x"}"#)
        let thirdOutcome = await third.result()
        #expect(Self.summary(thirdOutcome) == "upload: -")
    }

    @Test func cancellingTheWaitEndsTheSession() async throws {
        let committed = FakeLiveTransport()
        let first = makeSession(committed)
        defer { first.cancel() }
        first.commit(audioSeconds: 1)
        try await eventually { first.isCommitted }
        let waiter = Task { await first.result() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        let firstOutcome = await waiter.value
        #expect(Self.summary(firstOutcome) == "upload: -")

        let recording = FakeLiveTransport()
        let second = makeSession(recording)
        defer { second.cancel() }
        try await eventually { recording.sentTexts.count == 1 }
        let recordingWaiter = Task { await second.result() }
        try await Task.sleep(for: .milliseconds(20))
        recordingWaiter.cancel()
        let secondOutcome = await recordingWaiter.value
        #expect(Self.summary(secondOutcome) == "cancelled")
        try await eventually { recording.isClosed }
        #expect(recording.sentTexts.last == Self.cancelMessage)
    }

    // MARK: PCM conversion

    @Test func convertsAudioFormatsToFramesOfTheServiceAudio() throws {
        let formats: [(rate: Double, channels: AVAudioChannelCount)] = [
            (48_000, 1), (44_100, 1), (16_000, 1), (48_000, 2),
        ]
        for (rate, channels) in formats {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
            let frames = FrameCollector()
            let made = LivePCMConverter(inputFormat: format) { frames.append($0) }
            let converter = try #require(made)
            for buffer in try Self.tone(format: format, seconds: 1, amplitude: 0.3) {
                converter.push(buffer)
            }
            converter.finish()
            let sizes = frames.sizes
            let fullFrames = sizes.dropLast().allSatisfy { $0 == LiveTranscriptionProtocol.frameBytes }
            let total = sizes.reduce(0, +)
            #expect(!sizes.isEmpty, "\(rate) Hz × \(channels)")
            #expect(fullFrames, "\(rate) Hz × \(channels)")
            // One second of audio, give or take the converter's 10 ms.
            #expect(abs(total - LiveTranscriptionProtocol.bytesPerSecond) <= 960, "\(rate) Hz × \(channels): \(total) bytes")
            #expect(converter.heardSignal, "\(rate) Hz × \(channels)")

            // A finished converter takes no more audio.
            let extra = try Self.tone(format: format, seconds: 0.1, amplitude: 0.3)
            converter.push(extra[0])
            converter.finish()
            #expect(frames.sizes.count == sizes.count, "\(rate) Hz × \(channels)")
        }
    }

    @Test func silenceIsDeliveredButNotHeard() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let frames = FrameCollector()
        let made = LivePCMConverter(inputFormat: format) { frames.append($0) }
        let converter = try #require(made)
        for buffer in try Self.tone(format: format, seconds: 0.5, amplitude: 0) {
            converter.push(buffer)
        }
        converter.finish()
        #expect(!frames.sizes.isEmpty)
        #expect(!converter.heardSignal)
    }

    // MARK: Preferences

    @Test func liveModelFollowsTheChoiceAndTheCatalog() {
        let live = DictationPreferences(mode: .live)
        #expect(live.resolvedLiveModel(in: Self.catalog()) == "gpt-live-transcribe")
        let chosen = DictationPreferences(mode: .live, liveModel: "gpt-transcribe")
        #expect(chosen.resolvedLiveModel(in: Self.catalog()) == "gpt-transcribe")
        let retired = DictationPreferences(mode: .live, liveModel: "gpt-retired")
        #expect(retired.resolvedLiveModel(in: Self.catalog()) == "gpt-live-transcribe")
        let unlistedDefault = Self.catalog(defaultLive: "gpt-missing", live: ["gpt-transcribe", "gpt-live-transcribe"])
        #expect(live.resolvedLiveModel(in: unlistedDefault) == "gpt-transcribe")

        let streaming = DictationPreferences(mode: .streaming, liveModel: "gpt-transcribe")
        let afterRecording = DictationPreferences(mode: .afterRecording)
        #expect(streaming.resolvedLiveModel(in: Self.catalog()) == nil)
        #expect(afterRecording.resolvedLiveModel(in: Self.catalog()) == nil)
        #expect(live.resolvedLiveModel(in: Self.catalog(available: false)) == nil)
        #expect(live.resolvedLiveModel(in: Self.catalog(live: nil)) == nil)
        #expect(live.resolvedLiveModel(in: Self.catalog(live: [])) == nil)
        #expect(live.resolvedLiveModel(in: nil) == nil)
    }

    @Test func storedLiveModelNeedsTheSavedCatalog() throws {
        let suite = "live-transcription-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DictationPreferencesStore.liveModel(userID: ownerID, defaults: defaults) == nil)
        DictationPreferencesStore.save(DictationPreferences(mode: .live, liveModel: "gpt-transcribe"), userID: ownerID, defaults: defaults)
        #expect(DictationPreferencesStore.liveModel(userID: ownerID, defaults: defaults) == nil)
        TranscriptionModelCatalogStore.save(Self.catalog(), defaults: defaults)
        #expect(DictationPreferencesStore.liveModel(userID: ownerID, defaults: defaults) == "gpt-transcribe")
        #expect(DictationPreferencesStore.liveModel(userID: "another-user", defaults: defaults) == nil)
        #expect(DictationPreferencesStore.liveModel(userID: "", defaults: defaults) == nil)
    }

    // MARK: Settings

    @Test func settingsOfferLiveModelsOnlyWhenARecordingWouldUseThem() {
        let live = DictationPreferences(mode: .live)
        let catalogs: [TranscriptionModelCatalog?] = [
            Self.catalog(), Self.catalog(available: false), Self.catalog(live: nil), Self.catalog(live: []), nil,
        ]
        for catalog in catalogs {
            let offered = TranscriptionModelSettingsView.offeredLive(in: catalog) != nil
            let used = live.resolvedLiveModel(in: catalog) != nil
            #expect(offered == used)
        }
    }

    @Test func settingsExplainWhatHappensWhenAModeCannotWork() {
        let catalog = Self.catalog()
        for mode in TranscriptionMode.allCases {
            #expect(TranscriptionModelSettingsView.note(for: mode, model: nil, in: catalog) == nil)
        }

        let unavailable = "Live isn't available right now, so recordings upload when you stop."
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: Self.catalog(available: false)) == unavailable)
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: Self.catalog(live: nil)) == unavailable)
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: Self.catalog(live: [])) == unavailable)
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: nil)
                == "Live needs the service's model list. Until it loads, recordings upload when you stop.")
        #expect(TranscriptionModelSettingsView.note(for: .streaming, model: nil, in: nil) == nil)

        let whisper = TranscriptionModelOption(
            id: "whisper-1", name: "Whisper", recommended: false, streaming: false, retiresOn: nil,
            pricingBasis: "duration", creditUnitsPerMinute: 10_286, formattedPerMinute: "10,286 credits/min"
        )
        let withWhisper = TranscriptionModelCatalog(defaultModel: catalog.defaultModel, defaultModelName: catalog.defaultModelName,
                                                    models: catalog.models + [whisper], realtime: catalog.realtime)
        let noStreaming = "Whisper doesn't stream, so its text appears when it's done."
        #expect(TranscriptionModelSettingsView.note(for: .streaming, model: "whisper-1", in: withWhisper) == noStreaming)
        #expect(TranscriptionModelSettingsView.note(for: .afterRecording, model: "whisper-1", in: withWhisper) == nil)
        #expect(TranscriptionModelSettingsView.note(for: .live, model: "whisper-1", in: withWhisper) == nil)

        // Automatic follows the service default, which may not stream either.
        let whisperByDefault = TranscriptionModelCatalog(defaultModel: "whisper-1", defaultModelName: "Whisper",
                                                         models: catalog.models + [whisper], realtime: nil)
        #expect(TranscriptionModelSettingsView.note(for: .streaming, model: nil, in: whisperByDefault) == noStreaming)
        #expect(TranscriptionModelSettingsView.note(for: .live, model: nil, in: whisperByDefault) == unavailable + " " + noStreaming)
    }

    @Test func liveModelDetailsSayWhenTextAppearsAndWhatItCosts() {
        let live = RealtimeTranscriptionModel(
            id: "gpt-live-transcribe", name: "GPT Live Transcribe", recommended: true, liveOnly: true,
            textTiming: "while_speaking", retiresOn: nil, pricingBasis: "audio_minutes",
            creditUnitsPerMinute: 29_144, formattedPerMinute: "29,144 credits/min"
        )
        let paused = RealtimeTranscriptionModel(
            id: "gpt-transcribe", name: "GPT Transcribe", recommended: false, liveOnly: false,
            textTiming: "after_pauses", retiresOn: "2027-02-26", pricingBasis: "audio_minutes",
            creditUnitsPerMinute: 7_715, formattedPerMinute: "7,715 credits/min"
        )
        let unknown = RealtimeTranscriptionModel(
            id: "gpt-next", name: "GPT Next", recommended: false, liveOnly: true,
            textTiming: "eventually", retiresOn: nil, pricingBasis: "audio_minutes",
            creditUnitsPerMinute: 1_000, formattedPerMinute: "1,000 credits/min"
        )
        #expect(TranscriptionModelSettingsView.detail(for: live) == "Recommended · Text as you speak · About 29,144 credits/min")
        let retiring = TranscriptionModelSettingsView.detail(for: paused)
        #expect(retiring.hasPrefix("Text after each pause · About 7,715 credits/min · Retires "))
        #expect(retiring.contains("2027"))
        #expect(TranscriptionModelSettingsView.detail(for: unknown) == "About 1,000 credits/min")

        let listed = RealtimeTranscriptionCatalog(available: true, defaultModel: "gpt-live-transcribe", models: [paused, live])
        #expect(TranscriptionModelSettingsView.automaticDetail(for: listed) == "Uses the service default, currently GPT Live Transcribe.")
        // Recording uses the first model when the default isn't listed.
        let unlisted = RealtimeTranscriptionCatalog(available: true, defaultModel: "gpt-missing", models: [paused, live])
        #expect(TranscriptionModelSettingsView.automaticDetail(for: unlisted) == "Uses the service default, currently GPT Transcribe.")
        let recordingCatalog = TranscriptionModelCatalog(
            defaultModel: "gpt-transcribe", defaultModelName: "GPT Transcribe", models: [], realtime: unlisted
        )
        let recorded = DictationPreferences(mode: .live).resolvedLiveModel(in: recordingCatalog)
        #expect(recorded == "gpt-transcribe")
    }

    @Test func homeNamesTheLiveAndUploadModelsNewRecordingsUse() {
        let catalog = Self.catalog()
        var preferences = DictationPreferences()
        // Automatic names the model it stands for.
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "Auto · GPT Transcribe")
        #expect(TranscriptionQuickSettings.liveModelSummary(preferences, in: catalog) == "Auto · gpt-live-transcribe")
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: nil) == "Automatic")
        #expect(TranscriptionQuickSettings.liveModelSummary(preferences, in: Self.catalog(available: false)) == "Automatic")

        preferences.model = "gpt-transcribe"
        preferences.liveModel = "gpt-transcribe"
        #expect(TranscriptionQuickSettings.selection(preferences, in: catalog) == "gpt-transcribe")
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "GPT Transcribe")
        #expect(TranscriptionQuickSettings.liveSelection(preferences, in: catalog) == "gpt-transcribe")
        #expect(TranscriptionQuickSettings.liveModelSummary(preferences, in: catalog) == "gpt-transcribe")

        // A choice the service no longer lists reads as Automatic, as it records.
        preferences.model = "retired"
        preferences.liveModel = "retired"
        #expect(TranscriptionQuickSettings.selection(preferences, in: catalog) == nil)
        #expect(TranscriptionQuickSettings.modelSummary(preferences, in: catalog) == "Auto · GPT Transcribe")
        #expect(TranscriptionQuickSettings.liveSelection(preferences, in: catalog) == nil)
        #expect(TranscriptionQuickSettings.liveModelSummary(preferences, in: catalog) == "Auto · gpt-live-transcribe")
    }

    // MARK: Helpers

    private func eventually(
        _ condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "The expected live transition did not occur", sourceLocation: sourceLocation)
    }

    private func makeSession(
        _ transport: FakeLiveTransport, context: DictationContext = .empty,
        resultTimeout: Duration = .seconds(15), heard: Heard? = nil
    ) -> LiveTranscriptionSession {
        LiveTranscriptionSession(
            requestID: UUID(), model: "gpt-live-transcribe", context: context,
            transport: transport, resultTimeout: resultTimeout
        ) { text in
            heard?.texts.append(text)
        }
    }

    private static func transcriptJSON(id: String, transcript: String, type: String? = nil) throws -> String {
        var object: [String: Any] = [
            "id": id,
            "transcript": transcript,
            "model": "gpt-live-transcribe",
            "charge": [
                "cost_usd_micros": 486, "cost_credit_units": 486,
                "formatted": "486 credits", "pricing_basis": "provider_realtime_price",
            ] as [String: Any],
            "balance": [
                "balance_usd_micros": 99_514, "balance_credit_units": 99_514, "formatted": "99,514 credits",
            ] as [String: Any],
        ]
        if let type { object["type"] = type }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func doneEvent(id: String, transcript: String) throws -> String {
        try transcriptJSON(id: id, transcript: transcript, type: "done")
    }

    private static func errorEvent(code: String?, status: Int = 502, detail: String = "Live transcription stopped.") throws -> String {
        var object: [String: Any] = ["type": "error", "status": status, "detail": detail]
        if let code { object["code"] = code }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func object(_ json: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private static func summary(_ outcome: LiveTranscriptionOutcome?) -> String {
        switch outcome {
        case nil:
            return "pending"
        case let .transcribed(response)?:
            return "transcribed: \(response.id)"
        case let .rejected(error)?:
            if case let .httpError(status, _, _, code) = error {
                return "rejected: \(status) \(code ?? "-")"
            }
            return "rejected: \(error)"
        case .cancelled?:
            return "cancelled"
        case let .upload(code)?:
            return "upload: \(code ?? "-")"
        }
    }

    private static func catalog(
        available: Bool = true, defaultLive: String = "gpt-live-transcribe",
        live: [String]? = ["gpt-live-transcribe", "gpt-transcribe"]
    ) -> TranscriptionModelCatalog {
        TranscriptionModelCatalog(
            defaultModel: "gpt-transcribe", defaultModelName: "GPT Transcribe",
            models: [
                TranscriptionModelOption(
                    id: "gpt-transcribe", name: "GPT Transcribe", recommended: true, streaming: true, retiresOn: nil,
                    pricingBasis: "provider_audio_price", creditUnitsPerMinute: 7_715, formattedPerMinute: "About 7,715 credits"
                ),
            ],
            realtime: live.map { ids in
                RealtimeTranscriptionCatalog(available: available, defaultModel: defaultLive, models: ids.map { id in
                    RealtimeTranscriptionModel(
                        id: id, name: id, recommended: id == "gpt-live-transcribe", liveOnly: id == "gpt-live-transcribe",
                        textTiming: id == "gpt-live-transcribe" ? "while_speaking" : "after_pauses", retiresOn: nil,
                        pricingBasis: "provider_realtime_price", creditUnitsPerMinute: 29_144,
                        formattedPerMinute: "About 29,144 credits"
                    )
                })
            }
        )
    }

    /// A 440 Hz tone on every channel, in 4,096-frame buffers.
    private static func tone(format: AVAudioFormat, seconds: Double, amplitude: Float) throws -> [AVAudioPCMBuffer] {
        var remaining = Int(format.sampleRate * seconds)
        var position = 0
        var buffers: [AVAudioPCMBuffer] = []
        while remaining > 0 {
            let count = min(remaining, 4_096)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let channels = try #require(buffer.floatChannelData)
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<count {
                    let time = Double(position + frame) / format.sampleRate
                    channels[channel][frame] = amplitude * Float(sin(2 * Double.pi * 440 * time))
                }
            }
            buffers.append(buffer)
            position += count
            remaining -= count
        }
        return buffers
    }
}

// MARK: - Doubles

/// A socket that records what the session sends and delivers what a test
/// says the service sent.
private final class FakeLiveTransport: LiveTranscriptionTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [LiveTranscriptionMessage] = []
    private var inbox: [Result<LiveTranscriptionMessage, any Error>] = []
    private var receiver: CheckedContinuation<LiveTranscriptionMessage, any Error>?
    private var heldSends: [CheckedContinuation<Void, any Error>] = []
    private var _isClosed = false
    private var _holdsSends = false
    private var _sendError: (any Error)?

    /// Sends are recorded but never complete, like a stalled connection.
    var holdsSends: Bool {
        get { lock.withLock { _holdsSends } }
        set { lock.withLock { _holdsSends = newValue } }
    }

    /// Every send fails with this, before anything is recorded.
    var sendError: (any Error)? {
        get { lock.withLock { _sendError } }
        set { lock.withLock { _sendError = newValue } }
    }

    var sent: [LiveTranscriptionMessage] { lock.withLock { _sent } }

    var sentTexts: [String] {
        sent.compactMap { message -> String? in
            if case let .text(text) = message { return text }
            return nil
        }
    }

    var sentFrames: [Data] {
        sent.compactMap { message -> Data? in
            if case let .data(data) = message { return data }
            return nil
        }
    }

    var isClosed: Bool { lock.withLock { _isClosed } }

    func send(_ message: LiveTranscriptionMessage) async throws {
        enum Next {
            case fail(any Error)
            case done
            case hold
        }
        let next: Next = lock.withLock {
            if _isClosed { return .fail(URLError(.cancelled)) }
            if let error = _sendError { return .fail(error) }
            _sent.append(message)
            return _holdsSends ? .hold : .done
        }
        switch next {
        case let .fail(error):
            throw error
        case .done:
            return
        case .hold:
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let closed = lock.withLock { () -> Bool in
                    if _isClosed { return true }
                    heldSends.append(continuation)
                    return false
                }
                if closed { continuation.resume(throwing: URLError(.cancelled)) }
            }
        }
    }

    func receive() async throws -> LiveTranscriptionMessage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LiveTranscriptionMessage, any Error>) in
            let ready = lock.withLock { () -> Result<LiveTranscriptionMessage, any Error>? in
                if !inbox.isEmpty { return inbox.removeFirst() }
                if _isClosed { return .failure(URLError(.cancelled)) }
                receiver = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func close() {
        let waiting = lock.withLock { () -> (CheckedContinuation<LiveTranscriptionMessage, any Error>?, [CheckedContinuation<Void, any Error>]) in
            guard !_isClosed else { return (nil, []) }
            _isClosed = true
            let pending = (receiver, heldSends)
            receiver = nil
            heldSends = []
            return pending
        }
        waiting.0?.resume(throwing: URLError(.cancelled))
        for send in waiting.1 { send.resume(throwing: URLError(.cancelled)) }
    }

    func deliver(_ text: String) {
        enqueue(.success(.text(text)))
    }

    func deliverBinary(_ data: Data) {
        enqueue(.success(.data(data)))
    }

    func fail(_ error: any Error) {
        enqueue(.failure(error))
    }

    private func enqueue(_ result: Result<LiveTranscriptionMessage, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<LiveTranscriptionMessage, any Error>? in
            guard !_isClosed else { return nil }
            if let receiver {
                self.receiver = nil
                return receiver
            }
            inbox.append(result)
            return nil
        }
        waiting?.resume(with: result)
    }
}

private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ frame: Data) {
        lock.withLock { frames.append(frame) }
    }

    var sizes: [Int] { lock.withLock { frames.map(\.count) } }
}

@MainActor
private final class Heard {
    var texts: [String] = []
}
