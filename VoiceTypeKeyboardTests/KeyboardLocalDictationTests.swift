import AVFoundation
import Testing
import UIKit

// Dictation inside the keyboard, without switching to the app. The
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
        // Listing is read-only; the app's sweep removes the leftover.
        #expect(FileManager.default.fileExists(atPath: leftover.path))
        inbox.sweep(at: now)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(inbox.clips().count == 3)

        inbox.update(silent, at: now)
        #expect(inbox.abandoned(at: now).map(\.requestID) == [failed])
        inbox.update(uploading, state: .failed, at: now)
        #expect(Set(inbox.abandoned(at: now).map(\.requestID)) == [failed, uploading])
        inbox.remove(failed)
        #expect(inbox.clip(failed) == nil)
    }

    @Test func aClipWhoseRecordCouldNotBeReadOnceIsStillThereNextTime() throws {
        var inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let id = try Self.addClip(to: inbox)
        let audio = inbox.audioURL(for: id)

        // The device is locked, the disk is busy: the read fails this once.
        inbox.read = { _ in throw CocoaError(.fileReadNoPermission) }
        #expect(inbox.clips().isEmpty)
        #expect(inbox.clip(id) == nil)
        inbox.sweep()
        #expect(FileManager.default.fileExists(atPath: audio.path))

        inbox.read = { try Data(contentsOf: $0) }
        #expect(inbox.clips().map(\.requestID) == [id])
        #expect(try Data(contentsOf: audio) == Data([1, 2, 3]))
    }

    @Test func onlyAFolderKnownToBeUselessIsRemoved() throws {
        let inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let files = FileManager.default
        let good = try Self.addClip(to: inbox)
        let damaged = try Self.addClip(to: inbox)
        try Data("not a record".utf8).write(to: inbox.audioURL(for: damaged).deletingLastPathComponent().appendingPathComponent("clip.json"))
        let noAudio = try Self.addClip(to: inbox)
        try files.removeItem(at: inbox.audioURL(for: noAudio))

        #expect(inbox.clips().map(\.requestID) == [good])
        #expect(files.fileExists(atPath: inbox.audioURL(for: damaged).path))
        inbox.sweep()
        #expect(inbox.clips().map(\.requestID) == [good])
        #expect(Set(try files.contentsOfDirectory(atPath: inbox.directory.path)) == [good.uuidString])
    }

    @Test func aClipTheKeyboardWasEndedWhileSavingIsBroughtIn() throws {
        let inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let files = FileManager.default
        let staging = inbox.directory.deletingLastPathComponent()
            .appendingPathComponent(inbox.directory.lastPathComponent + ".staging", isDirectory: true)
        let now = Date()
        func stage(updatedAt: Date, audio: Bool) throws -> UUID {
            let id = UUID()
            let folder = staging.appendingPathComponent(id.uuidString, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(KeyboardClip(
                requestID: id, userID: "user-1", duration: 2, createdAt: updatedAt, context: .empty,
                state: .uploading, updatedAt: updatedAt
            )).write(to: folder.appendingPathComponent("clip.json"))
            if audio { try Data([7, 8, 9]).write(to: folder.appendingPathComponent("audio.m4a")) }
            return id
        }
        // Ended after the audio was moved in, some minutes ago.
        let interrupted = try stage(updatedAt: now.addingTimeInterval(-KeyboardClipInbox.staleAfter - 1), audio: true)
        // Another keyboard is saving this one right now.
        let inProgress = try stage(updatedAt: now, audio: true)
        // Ended before the audio arrived: there is nothing to keep.
        let empty = try stage(updatedAt: now.addingTimeInterval(-KeyboardClipInbox.staleAfter - 1), audio: false)

        // Saving the next clip neither loses the interrupted one nor disturbs
        // the one in progress.
        let next = try Self.addClip(to: inbox, at: now)
        #expect(Set(inbox.clips().map(\.requestID)) == [interrupted, next])
        #expect(try Data(contentsOf: inbox.audioURL(for: interrupted)) == Data([7, 8, 9]))
        #expect(inbox.abandoned(at: now).map(\.requestID) == [interrupted])
        #expect(files.fileExists(atPath: staging.appendingPathComponent(inProgress.uuidString).appendingPathComponent("audio.m4a").path))
        #expect(!files.fileExists(atPath: staging.appendingPathComponent(empty.uuidString).path))

        // Once it has gone quiet, the app's sweep brings the other one in too.
        inbox.sweep(at: now.addingTimeInterval(KeyboardClipInbox.staleAfter + 1))
        #expect(Set(inbox.clips().map(\.requestID)) == [interrupted, inProgress, next])
    }

    @Test func keyboardRecordingsAreKeptOutOfBackups() throws {
        let inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let staging = inbox.directory.deletingLastPathComponent()
            .appendingPathComponent(inbox.directory.lastPathComponent + ".staging", isDirectory: true)
        func excluded(_ url: URL) throws -> Bool? {
            // A fresh URL: resource values are cached on the instance.
            try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        // Folders from a version that did not set the flag.
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        #expect(try excluded(inbox.directory) == false)

        inbox.sweep()
        #expect(try excluded(inbox.directory) == true)
        #expect(try excluded(staging) == true)

        // And a keyboard that has never run the app's sweep sets it by saving.
        let fresh = Self.temporaryInbox()
        defer { fresh.removeAll() }
        _ = try Self.addClip(to: fresh)
        #expect(try excluded(fresh.directory) == true)
    }

    @Test func aSweepWhileAClipIsBeingSavedDoesNotLoseIt() throws {
        var inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let sweeper = inbox
        // The app sweeps after the keyboard made the clip's folder and before
        // it wrote the record.
        inbox.writeRecord = { data, url in
            sweeper.sweep()
            try data.write(to: url, options: .atomic)
        }
        let id = try Self.addClip(to: inbox)
        #expect(inbox.clips().map(\.requestID) == [id])
        #expect(try Data(contentsOf: inbox.audioURL(for: id)) == Data([1, 2, 3]))
    }

    @Test func aClipTheAppMovedInWhileTheKeyboardWasPausedIsKept() throws {
        var inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let app = inbox
        inbox.beforeMovingIn = {
            app.sweep(at: Date().addingTimeInterval(KeyboardClipInbox.staleAfter + 1))
        }
        let id = try Self.addClip(to: inbox)
        #expect(inbox.clips().map(\.requestID) == [id])
        #expect(try Data(contentsOf: inbox.audioURL(for: id)) == Data([1, 2, 3]))
    }

    @Test func aStagedFolderWithoutARecordIsRemovedOnlyOnceItIsOld() throws {
        let inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let files = FileManager.default
        let staged = inbox.directory.deletingLastPathComponent()
            .appendingPathComponent(inbox.directory.lastPathComponent + ".staging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        inbox.sweep()
        #expect(files.fileExists(atPath: staged.path))
        inbox.sweep(at: Date().addingTimeInterval(KeyboardClipInbox.staleAfter + 1))
        #expect(!files.fileExists(atPath: staged.path))
    }

    @Test func aRecordingIsNotSavedWhereItMightBeBackedUp() throws {
        var inbox = Self.temporaryInbox()
        defer { inbox.removeAll() }
        let kept = try Self.addClip(to: inbox)
        inbox.excludeFromBackup = { _ in throw CocoaError(.fileWriteNoPermission) }

        let id = UUID()
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).m4a")
        try Data([4, 5, 6]).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        #expect(throws: CocoaError.self) {
            _ = try inbox.store(audioAt: audio, clip: KeyboardClip(
                requestID: id, userID: "user-1", duration: 2, createdAt: Date(), context: .empty,
                state: .uploading, updatedAt: Date()
            ))
        }
        // The recording is still where the keyboard can upload it from.
        #expect(try Data(contentsOf: audio) == Data([4, 5, 6]))
        #expect(!FileManager.default.fileExists(atPath: inbox.audioURL(for: id).path))
        // Recordings saved earlier are kept, and the next sweep tries again.
        inbox.sweep()
        #expect(inbox.clips().map(\.requestID) == [kept])
    }

    @Test func refreshingTheSameAccountNeverTakesTheSessionFromTheKeyboard() throws {
        _ = try #require(UserDefaults(suiteName: AppConstants.appGroup))
        let previousOwner = KeyboardCredentialStore.owner
        defer { KeyboardCredentialStore.owner = previousOwner }
        let first = KeyboardCredential(token: "token-1", userID: "user-1")
        let renewed = KeyboardCredential(token: "token-2", userID: "user-1")
        var kept: KeyboardCredential? = first
        var writes = 0
        KeyboardCredentialStore.owner = "user-1"

        // The app refreshes the profile: nothing changed, nothing is written.
        KeyboardCredentialStore.share(first, stored: { kept }, save: { _ in writes += 1; return true })
        #expect(writes == 0)
        // A renewed token is written while the keyboard can still see whose
        // session it is; a result arriving at that moment is kept.
        KeyboardCredentialStore.share(renewed, stored: { kept }, save: {
            #expect(KeyboardCredentialStore.owner == "user-1")
            kept = $0
            return true
        })
        #expect(kept == renewed)
        // The Keychain refuses the write: the account keeps the session it had.
        KeyboardCredentialStore.share(first, stored: { kept }, save: { _ in false })
        #expect(KeyboardCredentialStore.owner == "user-1")
        // Another account is nobody's until its own session is stored.
        KeyboardCredentialStore.share(KeyboardCredential(token: "token-3", userID: "user-2"), stored: { kept }, save: { _ in
            #expect(KeyboardCredentialStore.owner == nil)
            return false
        })
        #expect(KeyboardCredentialStore.owner == nil)
    }

    @Test func theKeyboardUsesTheSessionOnlyWhileItIsTheAppsAccount() throws {
        let defaults = try #require(UserDefaults(suiteName: AppConstants.appGroup))
        let previousOwner = KeyboardCredentialStore.owner
        let previous = KeyboardCredentialStore.load()
        defer {
            if let previous { KeyboardCredentialStore.save(previous) } else { KeyboardCredentialStore.clear() }
            KeyboardCredentialStore.owner = previousOwner
        }
        let credential = KeyboardCredential(token: "token-1", userID: "user-1")
        KeyboardCredentialStore.share(credential)
        // The simulator's test host may have no shared Keychain group; then
        // nothing is shared at all, which is the safe outcome.
        guard KeyboardCredentialStore.load() == credential else {
            #expect(KeyboardCredentialStore.current() == nil)
            return
        }
        #expect(KeyboardCredentialStore.current() == credential)
        // The app signed out but the Keychain refused to delete the item.
        KeyboardCredentialStore.owner = nil
        #expect(KeyboardCredentialStore.load() == credential)
        #expect(KeyboardCredentialStore.current() == nil)
        // The app signed in as someone else but the Keychain refused the write.
        KeyboardCredentialStore.owner = "user-2"
        #expect(KeyboardCredentialStore.current() == nil)
        KeyboardCredentialStore.withdraw()
        #expect(KeyboardCredentialStore.load() == nil)
        #expect(defaults.string(forKey: "keyboardSessionOwner") == nil)
    }

    @Test func signingOutRemovesClipsThatCouldNotBeRead() throws {
        var inbox = Self.temporaryInbox()
        let id = try Self.addClip(to: inbox)
        inbox.read = { _ in throw CocoaError(.fileReadNoPermission) }
        inbox.removeAll()
        #expect(!FileManager.default.fileExists(atPath: inbox.audioURL(for: id).path))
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

        #expect(fixture.outcomes == [.transcript("Corrected hello", as: "user-1")])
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

    @Test func aResultThatArrivesAfterTheAccountChangedGoesNowhere() async throws {
        for next in [KeyboardCredential(token: "token-b", userID: "user-2"), nil] {
            let fixture = Fixture()
            defer { fixture.cleanUp() }
            fixture.holdsResponse = true
            let dictation = fixture.makeDictation()
            #expect(dictation.start())
            fixture.capture.speak(seconds: 1)
            dictation.finish()
            try await waitUntil { !fixture.uploads.isEmpty }
            // The app signs out, or into another account, while the request is out.
            fixture.credential = next
            fixture.holdsResponse = false
            try await waitUntil { !fixture.outcomes.isEmpty }

            #expect(fixture.uploads.first?.credential.userID == "user-1")
            #expect(fixture.published.isEmpty)
            #expect(fixture.balances.isEmpty)
            // Nothing is typed into the field either.
            #expect(fixture.outcomes == [.discarded])
            // The saved clip stays the first account's, for the app to remove
            // on a sign-out or to offer that account again after a session
            // that only expired. It is never listed for another account.
            #expect(fixture.inbox.clips().map(\.userID) == ["user-1"])
            #expect(fixture.inbox.clips().map(\.state) == [.failed])
        }
    }

    @Test func aResultWrittenAsTheAccountChangesIsTakenBack() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        // The app switches accounts in the instant the result is written.
        fixture.onPublish = { fixture.credential = KeyboardCredential(token: "token-b", userID: "user-2") }
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.published.map(\.id) == ["transcript-1"])
        #expect(fixture.retracted.map(\.id) == ["transcript-1"])
        #expect(fixture.retractedBalances == ["5 credits"])
        #expect(fixture.outcomes == [.discarded])
    }

    @Test func aResultTheKeyboardCouldNotTakeBackIsNeverReadByTheNextAccount() throws {
        let defaults = try #require(UserDefaults(suiteName: AppConstants.appGroup))
        let saved = defaults.dictionaryRepresentation().filter {
            $0.key.hasPrefix("latestTranscript") || $0.key.hasPrefix("transcriptHistory")
                || $0.key == "transcriptOwner" || $0.key == "accountBalanceText"
        }
        defer {
            SharedTranscriptStore.clear()
            SharedTranscriptStore.use(owner: nil)
            SharedAccountStore.balanceText = ""
            saved.forEach { defaults.set($0.value, forKey: $0.key) }
        }
        SharedTranscriptStore.clear()
        // The app is on B by the time the keyboard writes A's result, and the
        // keyboard is ended before it can take the result back.
        SharedTranscriptStore.use(owner: "user-2")
        SharedTranscriptStore.latest = TranscriptSnapshot(id: "b-1", text: "B's own", createdAt: Date(), chargeText: nil)
        SharedAccountStore.balanceText = "7 credits"
        KeyboardLocalDictation.publish(
            TranscriptSnapshot(id: "a-1", text: "Owner A only", createdAt: Date(), chargeText: "1 credit"),
            balance: "9 credits", userID: "user-1")

        #expect(SharedTranscriptStore.latest.id == "b-1")
        #expect(SharedTranscriptStore.history.map(\.id) == ["b-1"])
        #expect(SharedAccountStore.balanceText == "7 credits")
        // The app's next refresh removes what was left for A.
        #expect(SharedTranscriptStore.history(for: "user-1").map(\.id) == ["a-1"])
        SharedTranscriptStore.use(owner: "user-2")
        #expect(SharedTranscriptStore.history(for: "user-1").isEmpty)
        #expect(SharedTranscriptStore.latest(for: "user-1").text.isEmpty)
        #expect(SharedTranscriptStore.history.map(\.id) == ["b-1"])
    }

    @Test func aSessionThatCannotBeReadJustNowStillKeepsThePaidResult() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.holdsResponse = true
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.uploads.isEmpty }
        // The Keychain refuses the read; the app is still on the same account.
        fixture.credentialIsReadable = false
        fixture.holdsResponse = false
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.outcomes == [.transcript("Corrected hello", as: "user-1")])
        #expect(fixture.published.map(\.id) == ["transcript-1"])
        #expect(fixture.retracted.isEmpty)
    }

    @Test func wordsAlreadyHeardAreNoLongerOfferedOnceTheAccountChanges() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.holdsResponse = true
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.uploads.isEmpty }
        #expect(dictation.partialText == "hel")
        fixture.credential = KeyboardCredential(token: "token-b", userID: "user-2")
        #expect(dictation.partialText.isEmpty)
        fixture.holdsResponse = false
        try await waitUntil { !fixture.outcomes.isEmpty }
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
        #expect(fixture.outcomes == [.tooShort])
        #expect(fixture.uploads.isEmpty)
        #expect(dictation.phase == .idle)
    }

    @Test func aMicrophoneThatFailsToOpenEndsTheClipAndCanBeTriedAgain() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.capture.startResult = .failed(unavailable: true, message: "NotAllowedError: denied")
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        #expect(fixture.outcomes == [.captureUnavailable])
        #expect(dictation.phase == .idle)
        // The failure can pass, as when a call ends, so the next tap tries again.
        #expect(dictation.isAvailable)
        fixture.capture.startResult = .started(sampleRate: 16_000)
        #expect(dictation.start())
        #expect(dictation.phase == .recording)
        #expect(fixture.capture.startCount == 2)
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
        // Nothing was said in that instant, so there is nothing to send,
        // and the keyboard says why nothing was typed.
        #expect(fixture.outcomes == [.tooShort])
        #expect(fixture.capture.stopCount == 1)
    }

    @Test func storageRefusingAudioEndsTheClipAndSendsWhatWasSaved() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var refuses = false
        var environment = fixture.environment
        environment.append = { writer, data in
            if refuses { throw CocoaError(.fileWriteOutOfSpace) }
            return try writer.append(data)
        }
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host
        dictation.onOutcome = { fixture.outcomes.append($0) }

        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        refuses = true
        fixture.capture.speak(seconds: 1)
        // It does not go on looking as if it were recording.
        #expect(dictation.phase == .transcribing)
        #expect(fixture.capture.cancelCount == 1)
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.outcomes == [.transcript("Corrected hello", as: "user-1")])
        #expect(abs((fixture.uploads.first?.duration ?? 0) - 1) < 0.001)

        // Nothing could be saved at all: the user is told, nothing is sent.
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        #expect(fixture.outcomes.last == .failed("Couldn't save the recording — try again"))
        #expect(dictation.phase == .idle)
        #expect(fixture.uploads.count == 1)
        refuses = false
        #expect(dictation.start())
    }

    @Test func audioLeftByAKeyboardThatWasEndedWhileRecordingIsRemoved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("abandoned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        func file(_ name: String, age: TimeInterval) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data("audio".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            return url
        }
        let abandoned = try file("keyboard-clip-old.m4a", age: 7200)
        let inUse = try file("keyboard-clip-new.m4a", age: 600)
        let other = try file("something-else.m4a", age: 7200)

        KeyboardLocalDictation.removeAbandonedRecordings(in: directory, now: now)

        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
        #expect(FileManager.default.fileExists(atPath: inUse.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func startingAClipRemovesAudioAnEarlierKeyboardLeftBehind() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recording-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let abandoned = directory.appendingPathComponent("keyboard-clip-old.m4a")
        try Data("audio".utf8).write(to: abandoned)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: abandoned.path)
        var environment = fixture.environment
        environment.recordingDirectory = directory
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host

        #expect(dictation.start())
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
        dictation.cancel()
    }

    // MARK: A keyboard that iOS ends

    @Test func whatWasSaidBeforeIOSEndedTheKeyboardIsOfferedInHistory() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var dictation: KeyboardLocalDictation? = fixture.makeDictation()
        #expect(dictation?.start() == true)
        fixture.capture.speak(seconds: 2)
        let id = try #require(fixture.inbox.journalIDs().first)
        // iOS ends the keyboard: no stop, no disappearance, nothing sent.
        dictation = nil
        #expect(fixture.uploads.isEmpty)

        // While it may still be recording, the app leaves it alone.
        fixture.inbox.recoverJournals(at: Date().addingTimeInterval(5))
        #expect(fixture.inbox.clips().isEmpty)
        fixture.inbox.recoverJournals(at: Date().addingTimeInterval(KeyboardClipInbox.journalQuietAfter + 1))
        let clip = try #require(fixture.inbox.abandoned().first)
        #expect(clip.requestID == id)
        #expect(clip.userID == "user-1")
        #expect(abs(clip.duration - 2) < 0.01)
        #expect(fixture.inbox.journalIDs().isEmpty)
        let audio = try AVAudioFile(forReading: fixture.inbox.audioURL(for: id))
        #expect(abs(Double(audio.length) / audio.processingFormat.sampleRate - 2) < 0.05)
    }

    @Test func aClipThatEndsNormallyLeavesNoRecordingBehind() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let dictation = fixture.makeDictation()
        // Sent.
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        #expect(fixture.inbox.journalIDs().count == 1)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.inbox.journalIDs().isEmpty)
        // Cancelled.
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.cancel()
        #expect(fixture.inbox.journalIDs().isEmpty)
        // Too short.
        #expect(dictation.start())
        fixture.capture.speak(seconds: 0.1)
        dictation.finish()
        #expect(fixture.inbox.journalIDs().isEmpty)
        fixture.inbox.recoverJournals(at: Date().addingTimeInterval(3600))
        #expect(fixture.inbox.clips().isEmpty)
    }

    @Test func aRecordingStillWaitingForItsTranscriptIsNotTakenForAbandoned() async throws {
        // The inbox refuses the clip, so only the copy kept while recording
        // remains; the keyboard keeps it fresh while it waits.
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.holdsResponse = true
        var environment = fixture.environment
        let inboxName = fixture.inbox.directory.lastPathComponent
        environment.inbox = KeyboardClipInbox(directory: fixture.inbox.directory, excludeFromBackup: { url in
            if url.lastPathComponent == inboxName { throw CocoaError(.fileWriteNoPermission) }
        })
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host
        dictation.onOutcome = { fixture.outcomes.append($0) }
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { fixture.uploads.count == 1 }
        #expect(fixture.inbox.clips().isEmpty)
        #expect(fixture.inbox.journalIDs().count == 1)
        fixture.inbox.touchJournal(fixture.uploads[0].requestID, at: Date())
        fixture.inbox.recoverJournals(at: Date().addingTimeInterval(KeyboardClipInbox.journalQuietAfter - 1))
        #expect(fixture.inbox.journalIDs().count == 1)
        // The transcript arrives: the copy goes.
        fixture.holdsResponse = false
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.inbox.journalIDs().isEmpty)
    }

    @Test func aClipLeftUploadingIsOfferedEvenIfTheClockWasSetBack() throws {
        let inbox = Self.temporaryInbox()
        defer { try? FileManager.default.removeItem(at: inbox.directory) }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: source)
        let now = Date()
        let id = UUID()
        _ = try inbox.store(audioAt: source, clip: KeyboardClip(
            requestID: id, userID: "user-1", duration: 1, createdAt: now,
            context: DictationContext(languages: ["en"]), state: .uploading, updatedAt: now))
        #expect(inbox.abandoned(at: now.addingTimeInterval(10)).isEmpty)
        // The clock went back an hour after the keyboard was ended.
        #expect(inbox.abandoned(at: now.addingTimeInterval(-3600)).map(\.requestID) == [id])
    }

    @Test func aLongWaitCanBeGivenUpWithoutLosingTheText() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.holdsResponse = true
        var environment = fixture.environment
        environment.stopWaitingAfter = 0.2
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host
        dictation.onOutcome = { fixture.outcomes.append($0) }
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { fixture.uploads.count == 1 }
        // Not right after letting go.
        #expect(!dictation.canStopWaiting)
        dictation.stopWaiting()
        #expect(dictation.phase == .transcribing)
        try await Task.sleep(for: .milliseconds(250))
        #expect(dictation.canStopWaiting)
        dictation.stopWaiting()
        #expect(dictation.phase == .idle)
        #expect(fixture.outcomes == [.failed("Stopped waiting — the text or the recording will be in History")])
        // The keyboard can record again at once.
        #expect(dictation.start())
        dictation.cancel()
        // The first request finishes on its own and its text reaches History.
        fixture.holdsResponse = false
        try await waitUntil { fixture.published.count == 1 }
        #expect(fixture.outcomes.count == 1)
    }

    @Test func audioLeftBehindIsRemovedEvenWithoutASession() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recording-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let abandoned = directory.appendingPathComponent("keyboard-clip-old.m4a")
        try Data("audio".utf8).write(to: abandoned)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: abandoned.path)
        fixture.credential = nil
        var environment = fixture.environment
        environment.recordingDirectory = directory
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host

        #expect(!dictation.start())
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
    }

    @Test func aClipTheInboxRefusedIsSavedOnceItsUploadFails() async throws {
        // The inbox cannot be created while a file sits where its folder goes.
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("blocked-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let inbox = KeyboardClipInbox(directory: blocker.appendingPathComponent("inbox", isDirectory: true))
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.holdsResponse = true
        fixture.partials = []
        fixture.result = .failure(URLError(.timedOut))
        var environment = fixture.environment
        environment.inbox = inbox
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host
        dictation.onOutcome = { fixture.outcomes.append($0) }

        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { fixture.uploads.count == 1 }
        #expect(inbox.clips().isEmpty)
        // The request may have been charged before the connection was lost.
        try FileManager.default.removeItem(at: blocker)
        fixture.holdsResponse = false
        try await waitUntil { !fixture.outcomes.isEmpty }

        let saved = try #require(inbox.clips().first)
        #expect(saved.requestID == fixture.uploads[0].requestID)
        #expect(saved.state == .failed)
        #expect(FileManager.default.fileExists(atPath: inbox.audioURL(for: saved.requestID).path))
        #expect(fixture.outcomes == [.failed("Couldn't transcribe — saved in History")])
    }

    @Test func audioArrivingAfterTheLongestClipIsNotAddedToIt() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        fixture.capture.holdsStop = true
        var environment = fixture.environment
        environment.maximumDuration = 2
        let dictation = KeyboardLocalDictation(environment: environment)
        dictation.hostView = fixture.host
        dictation.onOutcome = { fixture.outcomes.append($0) }

        #expect(dictation.start())
        let live = try #require(fixture.liveTransports.first)
        fixture.capture.speak(seconds: 1.99)
        // The chunk that reaches the limit, then two the microphone had on their way.
        for _ in 0..<3 { fixture.capture.speak(seconds: 0.032) }
        #expect(fixture.capture.stopCount == 1)
        fixture.capture.onEvent?(.stopped)
        try await waitUntil { live.transport.sentTexts.contains { $0.contains("commit") } }
        let commit = try #require(live.transport.sentTexts.last)
        #expect(commit == #"{"type":"commit","audio_seconds":2.02}"#)
        let sent = live.transport.sentFrames.reduce(0) { $0 + $1.count }
        #expect(sent <= 2 * LiveTranscriptionProtocol.bytesPerSecond)
        live.transport.deliver(Self.liveDoneJSON(id: "limit", transcript: "At the limit."))
        try await waitUntil { !fixture.outcomes.isEmpty }
    }

    @Test func aClipStopsBeingRecordedAndIsNeverSentOnceItsAccountHasLeft() async throws {
        // Upload mode: signing out while the microphone is open.
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        fixture.capture.speak(seconds: 1)
        fixture.credential = nil
        fixture.capture.speak(seconds: 1)
        #expect(fixture.capture.cancelCount == 1)
        #expect(dictation.phase == .idle)
        #expect(fixture.outcomes == [.discarded])
        dictation.finish()
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.uploads.isEmpty)
        #expect(fixture.published.isEmpty)
        #expect(fixture.inbox.clips().isEmpty)

        // Live mode: nothing more is streamed and the session is cancelled, not committed.
        let live = Fixture()
        defer { live.cleanUp() }
        live.liveModel = "gpt-live-transcribe"
        let streaming = live.makeDictation()
        #expect(streaming.start())
        let session = try #require(live.liveTransports.first)
        live.capture.speak(seconds: 0.5)
        try await waitUntil { !session.transport.sentFrames.isEmpty }
        live.credential = KeyboardCredential(token: "other", userID: "user-2")
        live.capture.speak(seconds: 0.5)
        try await waitUntil { session.transport.isClosed }
        let sent = session.transport.sentFrames.reduce(0) { $0 + $1.count }
        #expect(sent <= Int(0.5 * Double(LiveTranscriptionProtocol.bytesPerSecond)))
        #expect(session.transport.sentTexts.last == #"{"type":"cancel"}"#)
        #expect(live.uploads.isEmpty)
        #expect(live.outcomes == [.discarded])

        // Signing out between the last sample and the stop.
        let late = Fixture()
        defer { late.cleanUp() }
        let stopping = late.makeDictation()
        #expect(stopping.start())
        late.capture.speak(seconds: 1)
        late.credential = nil
        stopping.finish()
        try await waitUntil { !late.outcomes.isEmpty }
        #expect(late.outcomes == [.discarded])
        #expect(late.uploads.isEmpty)
        #expect(late.inbox.clips().isEmpty)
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
            try await waitUntil { controller.proxy.documentText == "Corrected hello" }

            #expect(controller.proxy.documentText == "Corrected hello")
            #expect(action.accessibilityLabel == "Tap to speak")
            #expect(action.isEnabled)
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
            try await waitUntil { controller.proxy.documentText == "Corrected hello" }
            #expect(controller.proxy.documentText == "Corrected hello")
        }
    }

    @Test func aFingerThatSlidesOffStillFinishesAHeldClip() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            action.sendActions(for: .touchUpOutside)
            try await waitUntil { controller.proxy.documentText == "Corrected hello" }
            #expect(controller.proxy.documentText == "Corrected hello")
        }
    }

    @Test func wordsHeardAfterTheAccountChangedNeverReachTheFieldOrThePreview() async throws {
        for live in [false, true] {
            try await withKeyboard { controller, fixture in
                controller.holdToTalkThreshold = 0
                fixture.partials = []
                fixture.holdsResponse = true
                if live { fixture.liveModel = "gpt-live-transcribe" }
                let action = try control("keyboard.primaryAction", in: controller)
                let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view) as? UILabel)
                action.sendActions(for: .touchDown)
                fixture.capture.speak(seconds: 1)
                if !live {
                    action.sendActions(for: .touchUpInside)
                    try await waitUntil { fixture.sendPartial != nil }
                }
                // The app signs into another account while the clip is out.
                fixture.credential = KeyboardCredential(token: "token-b", userID: "user-2")
                if live {
                    let transport = try #require(fixture.liveTransports.first).transport
                    transport.deliver(#"{"type":"partial","text":"Owner A only"}"#)
                } else {
                    fixture.sendPartial?("Owner A only")
                }
                for _ in 0..<40 {
                    #expect(controller.proxy.documentText == "")
                    #expect((preview.text ?? "").isEmpty)
                    try await Task.sleep(for: .milliseconds(5))
                }
                // The upload's answer for A arrives last and is not typed either.
                guard !live else { return }
                fixture.holdsResponse = false
                try await waitUntil { fixture.isSettled }
                #expect(controller.proxy.documentText == "")
                #expect((preview.text ?? "").isEmpty)
            }
        }
    }

    @Test func aResultIsNotTypedOnceTheAppLeftItsAccountAfterTheLastCheck() async throws {
        try await withKeyboard { controller, fixture in
            let action = try control("keyboard.primaryAction", in: controller)
            fixture.partials = []
            fixture.accountAfterTheResultWasChecked = KeyboardCredential(token: "b", userID: "user-2")
            action.sendActions(for: .touchUpInside)
            fixture.capture.speak(seconds: 1)
            action.sendActions(for: .touchUpInside)
            try await waitUntil { fixture.account == "user-2" && action.accessibilityLabel == "Tap to speak" }
            // The result passed every check as the first account and was
            // written for it; the field now belongs to the second.
            #expect(fixture.published.map(\.text) == ["Corrected hello"])
            #expect(fixture.retracted.isEmpty)
            #expect(controller.proxy.documentText == "")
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
            // Nothing heard after the move is typed into the other field.
            #expect(controller.proxy.documentText.isEmpty)
        }
    }

    @Test func wordsAppearInTheFieldWhileTheClipIsStillBeingHeard() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Dear Ana, ")
            let action = try control("keyboard.primaryAction", in: controller)
            let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view))
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            fixture.holdsResponse = true
            fixture.partials = ["hel", "hello wor", "hello there"]
            action.sendActions(for: .touchUpInside)
            try await waitUntil { controller.proxy.documentText == "Dear Ana, hello there" }
            // Only the part that changed was retyped, and nothing sits above the keys.
            #expect(controller.proxy.deleteCount == 3)
            #expect(preview.isHidden)
            fixture.holdsResponse = false
            try await waitUntil { controller.proxy.documentText == "Dear Ana, Corrected hello" }
        }
    }

    @Test func textTheUserEditedWhileSpeakingIsLeftAlone() async throws {
        try await withKeyboard { controller, fixture in
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            fixture.holdsResponse = true
            action.sendActions(for: .touchUpInside)
            try await waitUntil { controller.proxy.documentText == "hel" }
            controller.proxy.documentText = "help!"
            fixture.holdsResponse = false
            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(controller.proxy.documentText == "help!")
            #expect(fixture.published.map(\.text) == ["Corrected hello"])
        }
    }

    @Test func aQuietMicrophoneStillDrawsSpeechAtFullHeight() {
        // Unprocessed capture: speech around -40 dBFS in a room near -70.
        var meter = RecordingAudioLevelAutoRange()
        var room: [Double] = [], speech: [Double] = []
        for _ in 0..<30 { room.append(meter.measure(averageDB: -70, peakDB: -59, duration: 0.032).level) }
        for step in 0..<90 {
            let loud = step % 6 < 4
            speech.append(meter.measure(averageDB: loud ? -40 : -52, peakDB: loud ? -28 : -42, duration: 0.032).level)
        }
        for _ in 0..<30 { room.append(meter.measure(averageDB: -70, peakDB: -59, duration: 0.032).level) }
        #expect(room.allSatisfy { $0 == 0 })
        #expect(speech.suffix(30).max() ?? 0 > 0.8)
        #expect(speech.suffix(30).min() ?? 1 < 0.6)

        // The same speech 20 dB louder draws the same way.
        var louder = RecordingAudioLevelAutoRange()
        var loudSpeech: [Double] = []
        for step in 0..<90 {
            let loud = step % 6 < 4
            loudSpeech.append(louder.measure(averageDB: loud ? -20 : -32, peakDB: loud ? -8 : -22, duration: 0.032).level)
        }
        #expect(loudSpeech.suffix(30).max() ?? 0 > 0.8)
    }

    @Test func aMicrophoneThatCannotOpenHereSaysSoAndKeepsTheMicKey() async throws {
        try await withKeyboard { controller, fixture in
            fixture.capture.startResult = .failed(unavailable: true, message: "NotAllowedError: denied")
            let action = try control("keyboard.primaryAction", in: controller)
            let link = try #require(descendant("keyboard.openApp", in: controller.view))
            let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)
            #expect(helper.text == "Couldn't record here. Try again.")
            #expect(!helper.isHidden)
            #expect(!action.isHidden && action.isEnabled)
            #expect(action.accessibilityLabel == "Tap to speak")
            #expect(link.isHidden)
            #expect(controller.proxy.insertedTexts.isEmpty)
        }
    }

    @Test func withoutASessionOrTheMicrophoneTheMicKeyBecomesTheLinkToTheApp() async throws {
        try await withKeyboard { controller, fixture in
            let action = try control("keyboard.primaryAction", in: controller)
            let link = try #require(descendant("keyboard.openApp", in: controller.view))
            #expect(link.isHidden)
            fixture.microphoneGranted = false
            controller.textDidChange(nil)
            #expect(action.isHidden)
            #expect(!link.isHidden)
            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)
            #expect(fixture.capture.startCount == 0)
            // Back from the app with the microphone allowed.
            fixture.microphoneGranted = true
            controller.textDidChange(nil)
            #expect(link.isHidden)
            #expect(!action.isHidden && action.isEnabled)
        }
    }

    // MARK: Live transcription

    @Test func resampling16kHzTo24kHzProduces100msFrames() throws {
        for (rate, chunkSamples) in [(16_000.0, 512), (24_000.0, 512), (48_000.0, 1_024)] {
            let frames = KeyboardFrameCollector()
            let converter = try #require(LivePCMConverter(pcm16MonoSampleRate: rate) { frames.append($0) })
            let full = Self.tone(seconds: 1, amplitude: 0.4, sampleRate: rate)
            let chunkBytes = chunkSamples * MemoryLayout<Int16>.size
            var offset = 0
            while offset < full.count {
                let end = min(offset + chunkBytes, full.count)
                converter.push(pcm16Mono: Data(full[offset..<end]))
                offset = end
            }
            converter.finish()

            let sizes = frames.sizes
            #expect(!sizes.isEmpty, "\(rate) Hz")
            #expect(sizes.dropLast().allSatisfy { $0 == LiveTranscriptionProtocol.frameBytes }, "\(rate) Hz: \(sizes)")
            let total = sizes.reduce(0, +)
            if rate == LiveTranscriptionProtocol.sampleRate {
                #expect(sizes == Array(repeating: LiveTranscriptionProtocol.frameBytes, count: 10))
                #expect(total == LiveTranscriptionProtocol.bytesPerSecond)
            } else {
                #expect(abs(total - LiveTranscriptionProtocol.bytesPerSecond) <= 960, "\(rate) Hz: \(total) bytes")
            }
            #expect(converter.heardSignal, "\(rate) Hz")
        }

        let wholeFrames = KeyboardFrameCollector()
        let wholeConverter = try #require(LivePCMConverter(pcm16MonoSampleRate: 16_000) { wholeFrames.append($0) })
        wholeConverter.push(pcm16Mono: Self.tone(seconds: 1, amplitude: 0.4, sampleRate: 16_000))
        #expect(wholeFrames.sizes.count >= 9)
        #expect(wholeFrames.sizes.allSatisfy { $0 == LiveTranscriptionProtocol.frameBytes })
        wholeConverter.finish()
        let wholeTotal = wholeFrames.sizes.reduce(0, +)
        #expect(abs(wholeTotal - LiveTranscriptionProtocol.bytesPerSecond) <= 960)

        let silentFrames = KeyboardFrameCollector()
        let silentConverter = try #require(LivePCMConverter(pcm16MonoSampleRate: 16_000) { silentFrames.append($0) })
        silentConverter.push(pcm16Mono: Self.silence(seconds: 0.5, sampleRate: 16_000))
        silentConverter.finish()
        #expect(!silentFrames.sizes.isEmpty)
        #expect(!silentConverter.heardSignal)
        #expect(LivePCMConverter(pcm16MonoSampleRate: 0) { _ in } == nil)
    }

    @Test func livePartialsAreTypedWhileSpeakingAndReplacedByFinalTranscript() async throws {
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Dear Ana, ")
            let action = try control("keyboard.primaryAction", in: controller)
            let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view))

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            #expect(live.token == "token")
            try await waitUntil { !live.transport.sentTexts.isEmpty }
            let start = try #require(
                JSONSerialization.jsonObject(with: Data(live.transport.sentTexts[0].utf8)) as? [String: Any]
            )
            #expect(start["type"] as? String == "start")
            #expect(start["format"] as? String == "pcm_s16le_24000_mono")
            #expect(start["model"] as? String == "gpt-live-transcribe")
            #expect(start["preferred_languages"] as? String == #"["en"]"#)

            fixture.capture.speak(seconds: 1)
            try await waitUntil { live.transport.sentFrames.count >= 9 }
            #expect(live.transport.sentFrames.allSatisfy { $0.count == LiveTranscriptionProtocol.frameBytes })

            // Partials appear straight in the field while still recording.
            live.transport.deliver(#"{"type":"partial","text":"Hello"}"#)
            try await waitUntil { controller.proxy.documentText == "Dear Ana, Hello" }
            live.transport.deliver(#"{"type":"partial","text":"Hello wor"}"#)
            try await waitUntil { controller.proxy.documentText == "Dear Ana, Hello wor" }
            live.transport.deliver(#"{"type":"partial","text":"Hello there"}"#)
            try await waitUntil { controller.proxy.documentText == "Dear Ana, Hello there" }
            #expect(preview.isHidden)
            #expect(action.accessibilityLabel == "Tap to finish recording")

            action.sendActions(for: .touchUpInside)
            try await waitUntil { live.transport.sentTexts.count == 2 }
            #expect(live.transport.sentTexts.last == #"{"type":"commit","audio_seconds":1.00}"#)
            #expect(fixture.inbox.clip(live.requestID) != nil)

            live.transport.deliver(Self.liveDoneJSON(id: "live-1", transcript: "Hello there."))
            try await waitUntil { controller.proxy.documentText == "Dear Ana, Corrected Hello there." }
            #expect(fixture.uploads.isEmpty)
            #expect(fixture.inbox.clips().isEmpty)
            #expect(fixture.published.map(\.id) == ["live-1"])
            #expect(fixture.published.map(\.text) == ["Corrected Hello there."])
            #expect(live.transport.isClosed)
            #expect(action.accessibilityLabel == "Tap to speak")
        }
    }

    @Test func liveErrorFallsBackToUploadWithTheSameRequestIDAndPatience() async throws {
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            fixture.partials = []
            controller.holdToTalkThreshold = 0
            let action = try control("keyboard.primaryAction", in: controller)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            fixture.capture.speak(seconds: 1)
            live.transport.deliver(#"{"type":"partial","text":"Draft"}"#)
            try await waitUntil { controller.proxy.documentText == "Draft" }

            live.transport.deliver(#"{"type":"error","status":502,"code":"provider_error","detail":"Upstream failed"}"#)
            try await waitUntil { live.transport.isClosed }

            action.sendActions(for: .touchUpInside)
            try await waitUntil { controller.proxy.documentText == "Corrected hello" }
            let upload = try #require(fixture.uploads.first)
            #expect(upload.requestID == live.requestID)
            #expect(upload.patience == 40)
            #expect(upload.context.languages == ["en"])
            #expect(fixture.inbox.clips().isEmpty)
        }
    }

    @Test func liveTimeoutFallsBackToUploadWithTheSameRequestIDAndPatience() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        fixture.liveResultTimeout = .milliseconds(50)
        let dictation = fixture.makeDictation()

        #expect(dictation.start())
        let live = try #require(fixture.liveTransports.first)
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.outcomes == [.transcript("Corrected hello", as: "user-1")])
        let upload = try #require(fixture.uploads.first)
        #expect(upload.requestID == live.requestID)
        #expect(upload.patience == 40)
        #expect(live.transport.isClosed)
    }

    @Test func liveUnavailableDisablesLiveForLaterClips() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        let dictation = fixture.makeDictation()

        #expect(dictation.start())
        let first = try #require(fixture.liveTransports.first)
        fixture.capture.speak(seconds: 1)
        first.transport.deliver(#"{"type":"error","status":403,"code":"realtime_unavailable","detail":"Off"}"#)
        dictation.finish()
        try await waitUntil { fixture.outcomes.count == 1 }
        #expect(fixture.uploads.first?.requestID == first.requestID)

        // Second clip skips opening a live WebSocket and uploads directly.
        #expect(dictation.start())
        #expect(fixture.liveTransports.count == 1)
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { fixture.outcomes.count == 2 }
        #expect(fixture.uploads.count == 2)
        #expect(fixture.uploads.last?.patience == 0)
    }

    @Test func liveTransportStartErrorStillRecordsAndUploads() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        fixture.liveStartError = URLError(.notConnectedToInternet)
        let dictation = fixture.makeDictation()

        #expect(dictation.start())
        #expect(dictation.phase == .recording)
        #expect(fixture.liveTransports.isEmpty)
        fixture.capture.speak(seconds: 1)
        dictation.finish()
        try await waitUntil { !fixture.outcomes.isEmpty }

        #expect(fixture.outcomes == [.transcript("Corrected hello", as: "user-1")])
        #expect(fixture.uploads.count == 1)
    }

    @Test func liveStopTailSendsLateSamplesBeforeCommitAndCancelSendsCancel() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        fixture.stopTail = 0.06
        let dictation = fixture.makeDictation()

        #expect(dictation.start())
        let live = try #require(fixture.liveTransports.first)
        fixture.capture.speak(seconds: 0.5)
        dictation.finish()
        #expect(dictation.phase == .transcribing)
        // Samples arriving during the stop tail are included before commit.
        fixture.capture.speak(seconds: 0.2)
        try await waitUntil { live.transport.sentTexts.count == 2 }
        #expect(live.transport.sentTexts.last == #"{"type":"commit","audio_seconds":0.70}"#)
        let totalSentBytes = live.transport.sentFrames.reduce(0) { $0 + $1.count }
        let expectedBytes = Int(0.7 * Double(LiveTranscriptionProtocol.bytesPerSecond))
        #expect(abs(totalSentBytes - expectedBytes) <= 1_440)
        live.transport.deliver(Self.liveDoneJSON(id: "live-tail", transcript: "Tail works."))
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.outcomes == [.transcript("Corrected Tail works.", as: "user-1")])

        // Cancelling a recording sends cancel and uploads nothing.
        #expect(dictation.start())
        let cancelled = try #require(fixture.liveTransports.last)
        try await waitUntil { !cancelled.transport.sentTexts.isEmpty }
        dictation.cancel()
        try await waitUntil { cancelled.transport.isClosed }
        #expect(cancelled.transport.sentTexts.last == #"{"type":"cancel"}"#)
        #expect(fixture.uploads.isEmpty)
    }

    @Test func dismissingKeyboardSavesLiveClipInInboxWithSameRequestID() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        let dictation = fixture.makeDictation()

        #expect(dictation.start())
        let live = try #require(fixture.liveTransports.first)
        fixture.capture.speak(seconds: 1)
        dictation.keyboardWillDisappear()
        try await waitUntil { live.transport.sentTexts.count == 2 }
        let saved = try #require(fixture.inbox.clip(live.requestID))
        #expect(saved.requestID == live.requestID)
        #expect(FileManager.default.fileExists(atPath: fixture.inbox.audioURL(for: live.requestID).path))
        live.transport.deliver(Self.liveDoneJSON(id: "live-dismiss", transcript: "Saved."))
        try await waitUntil { !fixture.outcomes.isEmpty }
        #expect(fixture.published.map(\.text) == ["Corrected Saved."])
    }

    @Test func liveTextStaysWhenAPaidClipFailsAndGoesOnNoSpeechOrDiscard() async throws {
        // 1. Live failure (socket drops + fallback upload fails) keeps the typed
        // draft: its audio was heard and is charged.
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            fixture.partials = []
            fixture.result = .failure(BackendClientError.httpError(status: 503, message: "", context: .general))
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)
            let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            fixture.capture.speak(seconds: 1)
            live.transport.deliver(#"{"type":"partial","text":"temporary words"}"#)
            try await waitUntil { controller.proxy.documentText == "Note: temporary words" }
            live.transport.fail(URLError(.networkConnectionLost))
            action.sendActions(for: .touchUpInside)

            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(controller.proxy.documentText == "Note: temporary words")
            #expect(helper.text == "Couldn't transcribe — saved in History")
            #expect(fixture.inbox.abandoned().first?.requestID == live.requestID)
        }

        // 2. Live no_speech removes typed draft and does not upload or save to History.
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)
            let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            fixture.capture.speak(seconds: 1)
            live.transport.deliver(#"{"type":"partial","text":"um"}"#)
            try await waitUntil { controller.proxy.documentText == "Note: um" }
            action.sendActions(for: .touchUpInside)
            try await waitUntil { live.transport.sentTexts.count == 2 }
            live.transport.deliver(#"{"type":"error","status":422,"code":"no_speech","detail":"No speech."}"#)

            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(controller.proxy.documentText == "Note: ")
            #expect(helper.text == "No speech detected — audio still charged")
            #expect(fixture.uploads.isEmpty)
            #expect(fixture.inbox.clips().isEmpty)
        }

        // 3. Discarded short clip removes typed draft and sends cancel.
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            try await waitUntil { !live.transport.sentTexts.isEmpty }
            fixture.capture.speak(seconds: 0.1)
            live.transport.deliver(#"{"type":"partial","text":"hi"}"#)
            try await waitUntil { controller.proxy.documentText == "Note: hi" }
            action.sendActions(for: .touchUpInside)

            try await waitUntil { live.transport.isClosed }
            #expect(controller.proxy.documentText == "Note: ")
            #expect(live.transport.sentTexts.last == #"{"type":"cancel"}"#)
            #expect(fixture.uploads.isEmpty)
        }

        // 4. Streaming-mode failure also removes typed draft, unless the user edited it.
        try await withKeyboard { controller, fixture in
            fixture.holdsResponse = true
            fixture.partials = ["partial stream"]
            fixture.result = .failure(BackendClientError.httpError(status: 503, message: "", context: .general))
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)

            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            action.sendActions(for: .touchUpInside)
            try await waitUntil { controller.proxy.documentText == "Note: partial stream" }
            fixture.holdsResponse = false
            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(controller.proxy.documentText == "Note: ")

            // If the user edited the field before failure, leave their edit alone.
            fixture.holdsResponse = true
            action.sendActions(for: .touchDown)
            fixture.capture.speak(seconds: 1)
            action.sendActions(for: .touchUpInside)
            try await waitUntil { controller.proxy.documentText == "Note: partial stream" }
            controller.proxy.documentText = "Note: my own words"
            fixture.holdsResponse = false
            try await waitUntil { action.accessibilityLabel == "Tap to speak" }
            #expect(controller.proxy.documentText == "Note: my own words")
        }
    }

    @Test func accountChangeDuringLiveFailureRemovesDraftHidesNoticeAndDoesNotRewriteInbox() async throws {
        try await withKeyboard { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            fixture.holdsResponse = true
            fixture.result = .failure(BackendClientError.httpError(status: 401, message: "Session expired", context: .general))
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)
            let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            try await waitUntil { !live.transport.sentTexts.isEmpty }
            fixture.capture.speak(seconds: 1)
            live.transport.deliver(#"{"type":"partial","text":"account A secret"}"#)
            try await waitUntil { controller.proxy.documentText == "Note: account A secret" }
            action.sendActions(for: .touchUpInside)

            // Account switches to B while live transcription fails and falls back.
            fixture.credential = KeyboardCredential(token: "token-b", userID: "user-2")
            fixture.inbox.removeAll()
            live.transport.fail(URLError(.networkConnectionLost))
            fixture.holdsResponse = false
            try await waitUntil { action.accessibilityLabel == "Tap to speak" }

            // Account A's live draft is removed and no error banner leaks to Account B.
            #expect(controller.proxy.documentText == "Note: ")
            #expect(helper.isHidden)
            #expect(fixture.inbox.clips().isEmpty)
        }
    }

    @Test func accountChangeBeforeMicrophoneStartsAbandonsWithoutJournalOrLiveStream() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.liveModel = "gpt-live-transcribe"
        fixture.capture.startResult = nil
        let dictation = fixture.makeDictation()
        #expect(dictation.start())
        #expect(dictation.phase == .starting)

        // Account signs out before the microphone emits `.started`.
        fixture.credential = nil
        fixture.capture.onEvent?(.started(sampleRate: 16_000))

        #expect(dictation.phase == .idle)
        #expect(fixture.outcomes == [.discarded])
        #expect(fixture.liveTransports.isEmpty)
        #expect(fixture.inbox.journalIDs().isEmpty)
    }

    @Test func stopWaitingAfterAccountChangeDiscardsLiveDraftInsteadOfKeepingIt() async throws {
        try await withKeyboard(configure: { $0.stopWaitingAfter = 0.02 }) { controller, fixture in
            fixture.liveModel = "gpt-live-transcribe"
            controller.holdToTalkThreshold = 0
            controller.proxy.insertText("Note: ")
            let action = try control("keyboard.primaryAction", in: controller)
            let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)

            action.sendActions(for: .touchDown)
            let live = try #require(fixture.liveTransports.first)
            try await waitUntil { !live.transport.sentTexts.isEmpty }
            fixture.capture.speak(seconds: 1)
            live.transport.deliver(#"{"type":"partial","text":"private draft"}"#)
            try await waitUntil { controller.proxy.documentText == "Note: private draft" }
            action.sendActions(for: .touchUpInside)

            // Wait past stopWaitingAfter, switch account, then tap Stop Waiting.
            try await Task.sleep(for: .milliseconds(50))
            fixture.credential = KeyboardCredential(token: "token-b", userID: "user-2")
            controller.textDidChange(nil)
            try await waitUntil { action.isEnabled && action.accessibilityLabel == "Transcribing. Tap to stop waiting" }
            action.sendActions(for: .touchDown)
            action.sendActions(for: .touchUpInside)

            #expect(controller.proxy.documentText == "Note: ")
            #expect(helper.isHidden)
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

        /// Keeps the microphone delivering after it was asked to stop, as a
        /// real one does for a moment.
        var holdsStop = false

        func stop() {
            stopCount += 1
            if !holdsStop { onEvent?(.stopped) }
        }

        func cancel() {
            cancelCount += 1
        }

        func speak(seconds: Double, amplitude: Double = 0.5) {
            onEvent?(.samples(KeyboardLocalDictationTests.tone(seconds: seconds, amplitude: amplitude)))
        }
    }

    @MainActor
    final class Fixture {
        let capture = FakeCapture()
        let inbox = KeyboardLocalDictationTests.temporaryInbox()
        let host = UIView()
        var credential: KeyboardCredential? = KeyboardCredential(token: "token", userID: "user-1")
        /// The account the app is on. Follows `credential` unless the Keychain
        /// is made unreadable on its own with `credentialIsReadable`.
        var account: String? { credential?.userID }
        /// Moves the app to this account right after the keyboard has made
        /// its last check on a result it wrote: the app is another process
        /// and can change account between that check and the typing.
        var accountAfterTheResultWasChecked: KeyboardCredential?
        private var isCheckingAPublishedResult = false

        private func readAccount() -> String? {
            let answer = account
            if isCheckingAPublishedResult, let next = accountAfterTheResultWasChecked {
                isCheckingAPublishedResult = false
                accountAfterTheResultWasChecked = nil
                credential = next
            }
            return answer
        }
        var credentialIsReadable = true
        var microphoneGranted = true
        var result: Result<TranscriptionResponse, any Error> = .success(KeyboardLocalDictationTests.response("hello"))
        var holdsResponse = false
        var partials = ["hel"]
        var liveModel: String?
        var liveStartError: (any Error)?
        var liveResultTimeout: Duration = .seconds(15)
        var stopTail: TimeInterval = 0
        var stopWaitingAfter: TimeInterval = 8
        /// Delivers more heard text while `holdsResponse` keeps the request open.
        private(set) var sendPartial: (@MainActor @Sendable (String) -> Void)?
        private(set) var uploads: [KeyboardLocalDictation.Upload] = []
        private(set) var liveTransports: [(token: String, requestID: UUID, transport: FakeKeyboardLiveTransport)] = []
        private(set) var published: [TranscriptSnapshot] = []
        private(set) var balances: [String] = []
        private(set) var retracted: [TranscriptSnapshot] = []
        private(set) var retractedBalances: [String] = []
        var onPublish: (() -> Void)?
        var outcomes: [KeyboardLocalDictation.Outcome] = []
        private var openRequests = 0
        /// Every request has answered and its result has been handed back.
        var isSettled: Bool { !uploads.isEmpty && openRequests == 0 }

        var environment: KeyboardLocalDictation.Environment {
            // An upload outlives its keyboard, and so can outlive the test that
            // started it: these closures must not assume the fixture is alive.
            KeyboardLocalDictation.Environment(
                microphoneGranted: { [weak self] in self?.microphoneGranted ?? false },
                credential: { [weak self] in self?.credentialIsReadable == true ? self?.credential : nil },
                makeCapture: { [capture] _ in capture },
                context: { _ in DictationContext(languages: ["en"]) },
                transcribe: { [weak self] upload, onPartial in
                    guard let fallback = self?.begin(upload, onPartial: onPartial) else { throw CancellationError() }
                    // Counted down after the caller has resumed with the result.
                    defer { Task { @MainActor [weak self] in self?.openRequests -= 1 } }
                    // Holds no reference across the wait, so the fixture can go away.
                    while self?.holdsResponse == true { try await Task.sleep(for: .milliseconds(5)) }
                    return try (self?.result ?? fallback).get()
                },
                corrected: { text, _ in "Corrected \(text)" },
                publish: { [weak self] snapshot, balance, _ in
                    self?.published.append(snapshot)
                    self?.balances.append(balance)
                    self?.isCheckingAPublishedResult = true
                    self?.onPublish?()
                },
                retract: { [weak self] snapshot, balance, _ in
                    self?.retracted.append(snapshot)
                    self?.retractedBalances.append(balance)
                },
                account: { [weak self] in self?.readAccount() },
                inbox: inbox,
                liveModel: { [weak self] _ in self?.liveModel },
                makeLiveTransport: { [weak self] token, requestID in
                    if let error = self?.liveStartError { throw error }
                    let transport = FakeKeyboardLiveTransport()
                    self?.liveTransports.append((token, requestID, transport))
                    return transport
                },
                liveResultTimeout: liveResultTimeout,
                availabilityLifetime: 0,
                stopTail: stopTail,
                stopWaitingAfter: stopWaitingAfter
            )
        }

        private func begin(_ upload: KeyboardLocalDictation.Upload,
                           onPartial: @escaping @MainActor @Sendable (String) -> Void) -> Result<TranscriptionResponse, any Error> {
            uploads.append(upload)
            sendPartial = onPartial
            for partial in partials { onPartial(partial) }
            openRequests += 1
            return result
        }

        func makeDictation() -> KeyboardLocalDictation {
            let dictation = KeyboardLocalDictation(environment: environment)
            dictation.hostView = host
            dictation.onOutcome = { [weak self] in self?.outcomes.append($0) }
            return dictation
        }

        func cleanUp() {
            liveTransports.forEach { $0.transport.close() }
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

    private func withKeyboard(configure: (Fixture) -> Void = { _ in }, _ body: (LocalKeyboardController, Fixture) async throws -> Void) async throws {
        let keys = ["latestTranscript", "transcriptHistory"]
        let defaults = try #require(UserDefaults(suiteName: AppConstants.appGroup))
        let previous = keys.map { defaults.object(forKey: $0) }
        keys.forEach { defaults.removeObject(forKey: $0) }
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)

        let fixture = Fixture()
        configure(fixture)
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
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        #expect(controller.view.window != nil)
        try await body(controller, fixture)
    }

    private func control(_ identifier: String, in controller: UIViewController) throws -> UIControl {
        try #require(descendant(identifier, in: controller.view) as? UIControl, "Missing keyboard control: \(identifier)")
    }

    private func descendant(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { self.descendant(identifier, in: $0) }.first
    }

    private func waitUntil(
        _ condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Timed out waiting for the keyboard", sourceLocation: sourceLocation)
    }

    @discardableResult
    static func addClip(to inbox: KeyboardClipInbox, at date: Date = Date()) throws -> UUID {
        let id = UUID()
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).m4a")
        try Data([1, 2, 3]).write(to: audio)
        _ = try inbox.store(audioAt: audio, clip: KeyboardClip(
            requestID: id, userID: "user-1", duration: 2, createdAt: date, context: .empty,
            state: .uploading, updatedAt: date
        ))
        return id
    }

    static func temporaryInbox() -> KeyboardClipInbox {
        KeyboardClipInbox(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("keyboard-inbox-\(UUID().uuidString)", isDirectory: true))
    }

    static func tone(seconds: Double, amplitude: Double = 0.5, sampleRate: Double = 16_000) -> Data {
        var data = Data(capacity: Int(seconds * sampleRate) * 2)
        for index in 0..<Int(seconds * sampleRate) {
            let sample = Int16(sin(Double(index) * 2 * .pi * 440 / sampleRate) * amplitude * 32_767)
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

    static func liveDoneJSON(id: String, transcript: String) -> String {
        """
        {"type":"done","id":"\(id)","transcript":"\(transcript)","model":"gpt-live-transcribe",
         "charge":{"cost_usd_micros":486,"cost_credit_units":486,"formatted":"486 credits","pricing_basis":"provider_realtime_price"},
         "balance":{"balance_usd_micros":99514,"balance_credit_units":99514,"formatted":"99,514 credits"}}
        """
    }
}

final class FakeKeyboardLiveTransport: LiveTranscriptionTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [LiveTranscriptionMessage] = []
    private var inbox: [Result<LiveTranscriptionMessage, any Error>] = []
    private var receiver: CheckedContinuation<LiveTranscriptionMessage, any Error>?
    private var _isClosed = false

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
        let closed = lock.withLock { () -> Bool in
            if _isClosed { return true }
            _sent.append(message)
            return false
        }
        if closed { throw URLError(.cancelled) }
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
        let waiting = lock.withLock { () -> CheckedContinuation<LiveTranscriptionMessage, any Error>? in
            guard !_isClosed else { return nil }
            _isClosed = true
            let pending = receiver
            receiver = nil
            return pending
        }
        waiting?.resume(throwing: URLError(.cancelled))
    }

    func deliver(_ text: String) {
        enqueue(.success(.text(text)))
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

private final class KeyboardFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ frame: Data) {
        lock.withLock { frames.append(frame) }
    }

    var sizes: [Int] { lock.withLock { frames.map(\.count) } }
}
