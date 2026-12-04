import AVFoundation
import Testing
import UIKit

// Dictation the keyboard does by itself, without switching to the app. The
// microphone is a test double; everything after it is the production code.
@Suite(.serialized)
@MainActor
struct KeyboardLocalDictationTests {
    // MARK: Recording file

    @Test func capturedSamplesBecomeAPlayableClipWithALevel() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try KeyboardClipWriter(url: url, sampleRate: 16_000)
        #expect(try writer.append(Self.silence(seconds: 0.5)) == .zero)
        let loud = try writer.append(Self.tone(seconds: 1))
        #expect(loud.level > 0.3)
        #expect(loud.peak >= loud.level)
        #expect(abs(writer.duration - 1.5) < 0.001)
        writer.close()

        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(abs(Double(file.length) / file.fileFormat.sampleRate - 1.5) < 0.2)
    }

    @Test func aSampleRateNoRecorderProducesIsRejected() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer-\(UUID().uuidString).m4a")
        #expect(throws: (any Error).self) { try KeyboardClipWriter(url: url, sampleRate: 0) }
    }

    // MARK: Shared session and clips

    @Test func theSessionIsSharedThroughTheAppGroupKeychain() {
        let group = AppConstants.appGroup
        let previous = KeyboardCredentialStore.load(accessGroup: group)
        defer {
            if let previous { KeyboardCredentialStore.save(previous, accessGroup: group) }
            else { KeyboardCredentialStore.clear(accessGroup: group) }
        }
        KeyboardCredentialStore.clear(accessGroup: group)
        #expect(KeyboardCredentialStore.load(accessGroup: group) == nil)
        #expect(KeyboardCredentialStore.save(KeyboardCredential(token: "token-1", userID: "user-1"), accessGroup: group))
        #expect(KeyboardCredentialStore.load(accessGroup: group) == KeyboardCredential(token: "token-1", userID: "user-1"))
        #expect(KeyboardCredentialStore.save(KeyboardCredential(token: "token-2", userID: "user-1"), accessGroup: group))
        #expect(KeyboardCredentialStore.load(accessGroup: group)?.token == "token-2")
        KeyboardCredentialStore.clear(accessGroup: group)
        #expect(KeyboardCredentialStore.load(accessGroup: group) == nil)
    }

    @Test func onlyClipsTheKeyboardStoppedWorkingOnAreHandedToTheApp() throws {
        let inbox = Self.temporaryInbox()
        defer { try? FileManager.default.removeItem(at: inbox.directory) }
        let now = Date()
        func add(state: KeyboardClip.State, updatedAt: Date) throws -> UUID {
            let id = UUID()
            let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).m4a")
            try Data([1, 2, 3]).write(to: audio)
            let stored = try inbox.store(audioAt: audio, clip: KeyboardClip(
                requestID: id, userID: "user-1", duration: 2, createdAt: now, context: .empty,
                state: state, updatedAt: updatedAt
            ))
            #expect(FileManager.default.fileExists(atPath: stored.path))
            #expect(!FileManager.default.fileExists(atPath: audio.path))
            return id
        }
        let uploading = try add(state: .uploading, updatedAt: now)
        let failed = try add(state: .failed, updatedAt: now)
        let silent = try add(state: .uploading, updatedAt: now.addingTimeInterval(-KeyboardClipInbox.staleAfter - 1))
        // A folder without a record is a leftover.
        let leftover = inbox.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

        #expect(Set(inbox.abandoned(at: now).map(\.requestID)) == [failed, silent])
        #expect(inbox.clips().count == 3)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))

        inbox.update(silent, at: now)
        #expect(inbox.abandoned(at: now).map(\.requestID) == [failed])
        inbox.update(uploading, state: .failed, at: now)
        #expect(Set(inbox.abandoned(at: now).map(\.requestID)) == [failed, uploading])
        inbox.remove(failed)
        #expect(inbox.clip(failed) == nil)
    }

    // MARK: Record, transcribe, hand back

    @Test func aClipIsRecordedTranscribedAndPublished() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let dictation = fixture.makeDictation()
        #expect(dictation.isAvailable)
        #expect(dictation.start())
        #expect(dictation.phase == .recording)
        fixture.capture.speak(seconds: 1)
        #expect(dictation.levelSample?.level ?? 0 > 0)
        dictation.finish()
        #expect(dictation.phase == .transcribing)
        #expect(fixture.capture.stopCount == 1)
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.outcomes == [.transcript("Corrected hello")])
        #expect(dictation.phase == .idle)
        let upload = try #require(fixture.uploads.first)
        #expect(upload.credential == KeyboardCredential(token: "token", userID: "user-1"))
        #expect(upload.context.languages == ["en"])
        #expect(abs(upload.duration - 1) < 0.001)
        #expect(fixture.published.map(\.text) == ["Corrected hello"])
        #expect(fixture.published.first?.id == "transcript-1")
        #expect(fixture.balances == ["5 credits"])
        // The transcript arrived, so nothing is left for the app to retry.
        #expect(fixture.inbox.clips().isEmpty)
    }

    @Test func aFailedUploadLeavesTheClipForTheApp() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.result = .failure(BackendClientError.httpError(status: 503, message: "", context: .general))
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 2)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.outcomes == [.failed("Couldn't transcribe — saved in History")])
        #expect(fixture.published.isEmpty)
        let clip = try #require(fixture.inbox.abandoned().first)
        #expect(clip.state == .failed)
        #expect(clip.userID == "user-1")
        #expect(clip.requestID == fixture.uploads.first?.requestID)
        #expect(abs(clip.duration - 2) < 0.001)
        #expect(FileManager.default.fileExists(atPath: fixture.inbox.audioURL(for: clip.requestID).path))
    }

    @Test func aSilentClipIsDroppedBecauseARetryWouldBeChargedAgain() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.result = .failure(BackendClientError.httpError(status: 422, message: "", context: .general, code: "no_speech"))
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.outcomes == [.noSpeech])
        #expect(fixture.inbox.clips().isEmpty)
    }

    @Test func aPressTooShortToHoldSpeechIsNotSent() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 0.1)
        dictation.finish()
        #expect(fixture.outcomes == [.discarded])
        #expect(fixture.uploads.isEmpty)
        #expect(dictation.phase == .idle)
    }

    @Test func aRefusedMicrophoneStopsTheKeyboardOfferingToRecord() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.capture.startResult = .failed(unavailable: true, message: "NotAllowedError: denied")
        let dictation = fixture.makeDictation()
        #expect(dictation.isAvailable)
        #expect(dictation.start())
        #expect(fixture.outcomes == [.captureUnavailable])
        #expect(dictation.phase == .idle)
        #expect(!dictation.isAvailable)
        #expect(!dictation.start())
    }

    @Test func recordingNeedsASessionAndTheMicrophonePermission() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.credential = nil
        #expect(!fixture.makeDictation().isAvailable)
        fixture.credential = KeyboardCredential(token: "token", userID: "user-1")
        fixture.microphoneGranted = false
        let dictation = fixture.makeDictation()
        #expect(!dictation.isAvailable)
        #expect(!dictation.start())
        #expect(fixture.capture.startCount == 0)
    }

    @Test func lettingGoWhileTheMicrophoneOpensFinishesOnceItIsRecording() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.capture.startResult = nil
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        #expect(dictation.phase == .starting)
        dictation.finish()
        #expect(dictation.phase == .starting)
        fixture.capture.onEvent?(.started(sampleRate: 16_000))
        // Nothing was said in that instant, so there is nothing to send.
        #expect(fixture.outcomes == [.discarded])
        #expect(fixture.capture.stopCount == 1)
    }

    @Test func speechRecordedBeforeTheKeyboardLeavesIsStillTranscribed() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.keyboardWillDisappear()
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.published.map(\.text) == ["Corrected hello"])
    }

    // MARK: The actual keyboard

    @Test func holdingTheMicAndLettingGoTypesWithoutOpeningTheApp() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)
            let link = try #require(descendant("keyboard.openApp", in: controller.view))
            #expect(!action.isHidden)
            #expect(action.isEnabled)
            #expect(link.isHidden)
            #expect(controller.keyboardActivationURL == nil)
            #expect(action.accessibilityLabel == "Tap to speak")

            action.sendActions(for: .touchDown)
            #expect(fixture.capture.startCount == 1)
            #expect(action.accessibilityLabel == "Tap to finish recording")
            #expect(action.isEnabled)
            fixture.capture.speak(seconds: 1)

            action.sendActions(for: .touchUpInside)
            #expect(fixture.capture.stopCount == 1)
            #expect(action.accessibilityLabel == "Transcribing")
            #expect(!action.isEnabled)
            try await waitUntil { !controller.proxy.insertedTexts.isEmpty }

            #expect(controller.proxy.insertedTexts == ["Corrected hello"])
            #expect(action.accessibilityLabel == "Tap to speak")
            #expect(action.isEnabled)
            // The app was never asked to record.
            #expect(RecordingBridgeStore.latestCommand == nil)
        }
    }

    @Test func aQuickTapStartsAndTheNextTapFinishes() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 60
            let action = try control("keyboard.primaryAction", in: controller)
            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)
            #expect(fixture.capture.startCount == 1)
            #expect(fixture.capture.stopCount == 0)
            #expect(action.accessibilityLabel == "Tap to finish recording")
            fixture.capture.speak(seconds: 1)

            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)
            #expect(fixture.capture.startCount == 1)
            #expect(fixture.capture.stopCount == 1)
            try await waitUntil { !controller.proxy.insertedTexts.isEmpty }
            #expect(controller.proxy.insertedTexts == ["Corrected hello"])
        }
    }

    @Test func aFingerThatSlidesOffStillFinishesAHeldClip() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            action.sendActions(for: .touchUpOutside)
            try await waitUntil { !controller.proxy.insertedTexts.isEmpty }
            #expect(controller.proxy.insertedTexts == ["Corrected hello"])
        }
    }

    @Test func textFinishedAfterTheUserMovedToAnotherFieldStaysInHistory() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            fixture.holdsResponse = true
            action.sendActions(for: .touchUpInside)
            controller.proxy.testDocumentIdentifier = UUID()
            controller.textDidChange(nil)
            fixture.holdsResponse = false
            try await waitUntil { !fixture.outcomes.isEmpty || !fixture.published.isEmpty }
            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(fixture.published.map(\.text) == ["Corrected hello"])
            #expect(controller.proxy.insertedTexts.isEmpty)
        }
    }

    @Test func aMicrophoneThatCannotOpenHereBringsBackTheLinkToTheApp() async throws {
        try await withKeyboard { controller, fixture in
            fixture.capture.startResult = .failed(unavailable: true, message: "NotAllowedError: denied")
            let action = try control("keyboard.primaryAction", in: controller)
            let link = try #require(descendant("keyboard.openApp", in: controller.view))
            #expect(link.isHidden)
            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)
            #expect(action.isHidden)
            #expect(!link.isHidden)
            #expect(controller.keyboardActivationURL != nil)
            #expect(controller.proxy.insertedTexts.isEmpty)
        }
    }

    @Test func theAppRecordsWheneverItIsHoldingTheMicrophone() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            setBridge(.keyboardReady)
            controller.textDidChange(nil)
            let action = try control("keyboard.primaryAction", in: controller)

            // Hold: the app is asked to start, and to stop once it confirms.
            action.sendActions(for: .touchDown)
            #expect(RecordingBridgeStore.latestCommand?.action == .startClip)
            #expect(action.isEnabled)
            action.sendActions(for: .touchUpInside)
            #expect(RecordingBridgeStore.latestCommand?.action == .startClip)
            setBridge(.keyboardRecording)
            controller.textDidChange(nil)
            #expect(RecordingBridgeStore.latestCommand?.action == .stopClip)
            #expect(fixture.capture.startCount == 0)
        }
    }

    // MARK: Helpers

    @MainActor
    final class FakeCapture: KeyboardVoiceCapturing {
        var onEvent: ((KeyboardVoiceCaptureEvent) -> Void)?
        var startResult: KeyboardVoiceCaptureEvent? = .started(sampleRate: 16_000)
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var cancelCount = 0

        func start() {
            startCount += 1
            if let startResult { onEvent?(startResult) }
        }

        func stop() {
            stopCount += 1
            onEvent?(.stopped)
        }

        func cancel() {
            cancelCount += 1
        }

        func speak(seconds: Double) {
            onEvent?(.samples(KeyboardLocalDictationTests.tone(seconds: seconds)))
        }
    }

    @MainActor
    final class Fixture {
        let capture = FakeCapture()
        let inbox = KeyboardLocalDictationTests.temporaryInbox()
        let host = UIView()
        var credential: KeyboardCredential? = KeyboardCredential(token: "token", userID: "user-1")
        var microphoneGranted = true
        var result: Result<TranscriptionResponse, any Error> = .success(KeyboardLocalDictationTests.response("hello"))
        var holdsResponse = false
        private(set) var uploads: [KeyboardLocalDictation.Upload] = []
        private(set) var published: [TranscriptSnapshot] = []
        private(set) var balances: [String] = []
        var outcomes: [KeyboardLocalDictation.Outcome] = []

        var environment: KeyboardLocalDictation.Environment {
            KeyboardLocalDictation.Environment(
                isSupported: { true },
                microphoneGranted: { [unowned self] in microphoneGranted },
                credential: { [unowned self] in credential },
                makeCapture: { [unowned self] _ in capture },
                context: { _ in DictationContext(languages: ["en"]) },
                transcribe: { [unowned self] upload, onPartial in
                    uploads.append(upload)
                    onPartial("hel")
                    while holdsResponse { try await Task.sleep(for: .milliseconds(5)) }
                    return try result.get()
                },
                corrected: { text, _ in "Corrected \(text)" },
                publish: { [unowned self] snapshot, balance in
                    published.append(snapshot)
                    balances.append(balance)
                },
                inbox: inbox,
                availabilityLifetime: 0,
                stopTail: 0
            )
        }

        func makeDictation() -> KeyboardLocalDictation {
            let dictation = KeyboardLocalDictation(environment: environment)
            dictation.hostView = host
            dictation.onOutcome = { [unowned self] in outcomes.append($0) }
            return dictation
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: inbox.directory)
        }
    }

    @MainActor
    final class LocalKeyboardController: KeyboardViewController {
        let proxy = KeyboardTestDocumentProxy()
        var environment = KeyboardLocalDictation.Environment.unavailable
        override var textDocumentProxy: any UITextDocumentProxy { proxy }
        override var hasFullAccess: Bool { true }
        override var needsInputModeSwitchKey: Bool { false }
        override func makeLocalDictationEnvironment() -> KeyboardLocalDictation.Environment { environment }
    }

    @MainActor
    private final class HostController: UIViewController {
        override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
    }

    private func withKeyboard(_ body: (LocalKeyboardController, Fixture) async throws -> Void) async throws {
        let keys = ["latestTranscript", "transcriptHistory", "recordingBridgeState", "recordingBridgeCommand",
                    "keyboardAutoInsertBaselineTranscriptID", "keyboardAutoInsertLastInsertedTranscriptID",
                    "keyboardFailureNotice", "keyboardFailureNoticeShownID"]
        let defaults = try #require(UserDefaults(suiteName: AppConstants.appGroup))
        let previous = keys.map { defaults.object(forKey: $0) }
        keys.forEach { defaults.removeObject(forKey: $0) }
        RecordingAudioLevelStore.clear()
        PartialTranscriptStore.clear()
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)

        let fixture = Fixture()
        let controller = LocalKeyboardController()
        controller.environment = fixture.environment
        controller.proxy.testDocumentIdentifier = UUID()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
        let host = HostController()
        window.rootViewController = host
        window.isHidden = false
        host.addChild(controller)
        controller.loadViewIfNeeded()
        host.view.addSubview(controller.view)
        controller.view.frame = host.view.bounds
        controller.didMove(toParent: host)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        defer {
            controller.beginAppearanceTransition(false, animated: false)
            controller.endAppearanceTransition()
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            fixture.cleanUp()
            UIView.setAnimationsEnabled(animationsWereEnabled)
            RecordingAudioLevelStore.clear()
            PartialTranscriptStore.clear()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        #expect(controller.view.window != nil)
        try await body(controller, fixture)
    }

    private func setBridge(_ mode: RecordingBridgeMode) {
        RecordingBridgeStore.state = RecordingBridgeState(
            sessionID: "keyboard-local-test", isRecording: mode == .keyboardRecording,
            startedAt: Date(), updatedAt: Date(), durationLimit: .fiveMinutes, mode: mode, audioLevel: 0
        )
    }

    private func control(_ identifier: String, in controller: UIViewController) throws -> UIControl {
        try #require(descendant(identifier, in: controller.view) as? UIControl, "Missing keyboard control: \(identifier)")
    }

    private func descendant(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { self.descendant(identifier, in: $0) }.first
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Timed out waiting for the keyboard")
    }

    static func temporaryInbox() -> KeyboardClipInbox {
        KeyboardClipInbox(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("keyboard-inbox-\(UUID().uuidString)", isDirectory: true))
    }

    static func tone(seconds: Double, sampleRate: Double = 16_000) -> Data {
        var data = Data(capacity: Int(seconds * sampleRate) * 2)
        for index in 0..<Int(seconds * sampleRate) {
            let sample = Int16(sin(Double(index) * 2 * .pi * 440 / sampleRate) * 0.5 * 32_767)
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func silence(seconds: Double, sampleRate: Double = 16_000) -> Data {
        Data(count: Int(seconds * sampleRate) * 2)
    }

    static func response(_ transcript: String) -> TranscriptionResponse {
        let json = """
        {"id":"transcript-1","transcript":"\(transcript)","model":"test",
         "charge":{"cost_usd_micros":1,"formatted":"1 credit","pricing_basis":"audio"},
         "balance":{"balance_usd_micros":5,"formatted":"5 credits"}}
        """
        return try! JSONDecoder().decode(TranscriptionResponse.self, from: Data(json.utf8))
    }
}
