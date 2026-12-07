import AVFoundation
import Foundation
import OSLog

/// A clip the keyboard recorded and is transcribing by itself.
struct KeyboardClip: Codable, Equatable {
    enum State: String, Codable {
        case uploading
        case failed
    }

    let requestID: UUID
    let userID: String
    let duration: TimeInterval
    let createdAt: Date
    let context: DictationContext
    var state: State
    /// The keyboard refreshes this while it is still working on the clip.
    var updatedAt: Date
}

/// Audio the keyboard recorded stays here until its transcript arrives. iOS
/// can end a keyboard at any moment, so the app takes over clips that failed
/// or went quiet and offers them in History, where a retry uses the same
/// request ID and is never charged twice.
struct KeyboardClipInbox: Sendable {
    /// How often a keyboard still working on a clip says so.
    static let heartbeat: TimeInterval = 15
    /// Four missed heartbeats: the keyboard is gone.
    static let staleAfter: TimeInterval = 60

    let directory: URL
    /// Reads a file. Tests replace it to make a read fail.
    var read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
    /// Writes a clip's record. Tests replace it to act between the steps of `store`.
    var writeRecord: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    var beforeMovingIn: @Sendable () -> Void = {}
    /// Marks a folder as not to be backed up. Tests replace it to make it fail.
    var excludeFromBackup: @Sendable (URL) throws -> Void = { url in
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    static var shared: KeyboardClipInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroup).map {
            KeyboardClipInbox(directory: $0.appendingPathComponent("Library/Application Support/KeyboardClips", isDirectory: true))
        }
    }

    /// What a folder's record turned out to be. A record that could not be
    /// read just now is not the same as one known to be gone or broken: only
    /// the last two are ever cleaned up.
    private enum Record {
        case clip(KeyboardClip)
        case missing
        case unreadable
        case damaged
    }

    /// A clip is filled in here, next to the inbox, and moved in whole, so the
    /// app never lists one half written.
    private var staging: URL {
        directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".staging", isDirectory: true)
    }

    private func folder(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func audioURL(for id: UUID) -> URL {
        folder(id).appendingPathComponent("audio.m4a")
    }

    private func recordURL(for id: UUID) -> URL {
        folder(id).appendingPathComponent("clip.json")
    }

    /// Moves the recording in and returns where it now lives.
    func store(audioAt source: URL, clip: KeyboardClip) throws -> URL {
        let files = FileManager.default
        recoverStaged()
        let folder = folder(clip.requestID)
        let staged = staging.appendingPathComponent(clip.requestID.uuidString, isDirectory: true)
        try? files.removeItem(at: staged)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            // No recording is saved into a folder that might be backed up. If
            // the flag cannot be set, the recording stays where it is and the
            // caller uploads it from there.
            try keepOutOfBackups()
            // The record goes first: if iOS ends the keyboard right after the
            // audio arrives, the staged folder is complete and is recovered.
            try writeRecord(JSONEncoder().encode(clip), staged.appendingPathComponent("clip.json"))
            // The app may have swept between the two steps.
            try files.createDirectory(at: staged, withIntermediateDirectories: true)
            try files.moveItem(at: source, to: staged.appendingPathComponent("audio.m4a"))
            beforeMovingIn()
            try moveIn(staged, to: folder, id: clip.requestID)
        } catch {
            // Already moved in by a recovery pass: the clip is safe.
            if case .clip = record(in: folder), isPresent(audioURL(for: clip.requestID)) == true {
                return audioURL(for: clip.requestID)
            }
            // The recording goes back so the caller can still upload it.
            try? files.moveItem(at: staged.appendingPathComponent("audio.m4a"), to: source)
            try? files.removeItem(at: staged)
            throw error
        }
        return audioURL(for: clip.requestID)
    }

    private var replaced: URL {
        directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".replaced", isDirectory: true)
    }

    private func moveIn(_ staged: URL, to folder: URL, id: UUID) throws {
        let files = FileManager.default
        let aside = replaced.appendingPathComponent(id.uuidString, isDirectory: true)
        try? files.removeItem(at: aside)
        if isPresent(folder) != false {
            try files.createDirectory(at: replaced, withIntermediateDirectories: true)
            try files.moveItem(at: folder, to: aside)
        }
        do {
            try files.moveItem(at: staged, to: folder)
        } catch {
            if isPresent(folder) == false { try? files.moveItem(at: aside, to: folder) }
            try? files.removeItem(at: aside)
            throw error
        }
        try? files.removeItem(at: aside)
    }

    func clip(_ id: UUID) -> KeyboardClip? {
        if case let .clip(clip) = record(in: folder(id)), clip.requestID == id { return clip }
        return nil
    }

    func update(_ id: UUID, state: KeyboardClip.State? = nil, at date: Date = Date()) {
        guard var clip = clip(id) else { return }
        if let state { clip.state = state }
        clip.updatedAt = date
        try? write(clip)
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// Everything the keyboard saved, readable or not. For signing out.
    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.removeItem(at: journals)
        try? FileManager.default.removeItem(at: replaced)
    }

    // MARK: Recordings in progress

    /// The audio of a clip being recorded, written here as it arrives. The
    /// keyboard's own file can only be read once it is closed, and iOS can end
    /// a keyboard at any moment: what was said until then is kept here.
    private var journals: URL {
        directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".recording", isDirectory: true)
    }

    private func journalFolder(_ id: UUID) -> URL {
        journals.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private struct JournalRecord: Codable {
        let clip: KeyboardClip
        let sampleRate: Double
    }

    /// No keyboard leaves its recording unwritten this long while it records.
    static let journalQuietAfter: TimeInterval = 2 * heartbeat

    /// Starts keeping a clip's audio as it is recorded, as 16-bit mono samples.
    func beginJournal(for clip: KeyboardClip, sampleRate: Double) throws -> KeyboardClipJournal {
        let files = FileManager.default
        let folder = journalFolder(clip.requestID)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try excludeFromBackup(journals)
            try writeRecord(JSONEncoder().encode(JournalRecord(clip: clip, sampleRate: sampleRate)),
                            folder.appendingPathComponent("clip.json"))
            let audio = folder.appendingPathComponent("audio.pcm")
            guard files.createFile(atPath: audio.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            return try KeyboardClipJournal(requestID: clip.requestID, handle: FileHandle(forWritingTo: audio))
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// Tells the app a recording kept here is still in use.
    func touchJournal(_ id: UUID, at date: Date = Date()) {
        try? FileManager.default.setAttributes([.modificationDate: date],
                                               ofItemAtPath: journalFolder(id).appendingPathComponent("audio.pcm").path)
    }

    func removeJournal(_ id: UUID) {
        try? FileManager.default.removeItem(at: journalFolder(id))
    }

    /// The clips whose recording is still being kept as it was recorded.
    func journalIDs() -> [UUID] {
        folders(in: journals).compactMap { UUID(uuidString: $0.lastPathComponent) }
    }

    /// Turns the audio of clips whose keyboard was ended while recording into
    /// saved clips the app offers in History, under the clip's request ID.
    /// A recording still being written is left alone.
    @discardableResult
    func recoverJournals(at now: Date = Date()) -> Int {
        let files = FileManager.default
        var recovered = 0
        for folder in folders(in: journals) {
            guard let id = UUID(uuidString: folder.lastPathComponent) else {
                try? files.removeItem(at: folder)
                continue
            }
            let audio = folder.appendingPathComponent("audio.pcm")
            let written = (try? audio.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? created(folder)
            // A clock set back makes a recent write look like the future.
            if let written, abs(now.timeIntervalSince(written)) <= Self.journalQuietAfter { continue }
            let data: Data
            do {
                data = try read(folder.appendingPathComponent("clip.json"))
            } catch {
                if Self.isMissingFile(error) { try? files.removeItem(at: folder) }
                continue
            }
            guard let record = try? JSONDecoder().decode(JournalRecord.self, from: data), record.clip.requestID == id else {
                try? files.removeItem(at: folder)
                continue
            }
            let encoded = folder.appendingPathComponent("audio.m4a")
            let duration: TimeInterval
            do {
                duration = try Self.encode(pcmAt: audio, sampleRate: record.sampleRate, to: encoded)
            } catch {
                // Kept for the next attempt unless there is nothing to keep.
                if isPresent(audio) == false { try? files.removeItem(at: folder) }
                continue
            }
            guard duration >= Self.shortestClip else {
                try? files.removeItem(at: folder)
                continue
            }
            let clip = KeyboardClip(requestID: id, userID: record.clip.userID, duration: duration,
                                    createdAt: record.clip.createdAt, context: record.clip.context,
                                    state: .failed, updatedAt: now)
            if (try? store(audioAt: encoded, clip: clip)) != nil {
                try? files.removeItem(at: folder)
                recovered += 1
            }
        }
        return recovered
    }

    /// Shorter than this, a clip is not sent: the keyboard drops it too.
    static let shortestClip: TimeInterval = 0.3

    /// Encodes raw samples the way the keyboard encodes a clip, up to the
    /// longest clip the service accepts. Returns the length encoded.
    static func encode(pcmAt source: URL, sampleRate: Double, to destination: URL) throws -> TimeInterval {
        guard sampleRate.isFinite, (8_000...96_000).contains(sampleRate) else { throw CocoaError(.fileReadCorruptFile) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try? FileManager.default.removeItem(at: destination)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: sampleRate <= 24_000 ? 32_000 : 64_000
        ]
        var frames = 0
        do {
            let file = try AVAudioFile(forWriting: destination, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
            let limit = Int(RecordingSessionPolicy.maximumClipDuration * sampleRate)
            let chunk = Int(sampleRate)
            while frames < limit {
                let wanted = min(chunk, limit - frames)
                guard let data = try input.read(upToCount: wanted * 2), data.count >= 2 else { break }
                let count = data.count / 2
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)),
                      let channel = buffer.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
                buffer.frameLength = AVAudioFrameCount(count)
                data.withUnsafeBytes { raw in
                    for index in 0..<count {
                        channel[index] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                    }
                }
                try file.write(from: buffer)
                frames += count
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return Double(frames) / sampleRate
    }

    /// The clips that can be read right now. Listing never deletes: a folder
    /// that could not be read this time is simply left for the next.
    func clips() -> [KeyboardClip] {
        folders(in: directory).compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent), let clip = clip(id),
                  isPresent(audioURL(for: id)) == true else { return nil }
            return clip
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Clips the keyboard is no longer working on.
    func abandoned(at now: Date = Date()) -> [KeyboardClip] {
        // Measured either way: a clock set back makes a silent clip look
        // as if it were written in the future, and it must not hide there.
        clips().filter { $0.state == .failed || abs(now.timeIntervalSince($0.updatedAt)) > Self.staleAfter }
    }

    /// Housekeeping for the app: brings in clips a keyboard was ended while
    /// saving, and removes folders known to be useless. A folder is removed
    /// only when its record is certainly missing or broken, or its audio is
    /// certainly gone; anything that merely failed to read stays.
    func sweep(at now: Date = Date()) {
        recoverStaged(at: now)
        do {
            try keepOutOfBackups()
        } catch {
            // The recordings stay; the next sweep tries again.
            Self.log.error("Keyboard recordings could not be excluded from backups: \(error.localizedDescription, privacy: .public)")
        }
        for folder in folders(in: directory) {
            guard let id = UUID(uuidString: folder.lastPathComponent) else {
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            let useless: Bool
            switch record(in: folder) {
            case let .clip(clip): useless = clip.requestID != id || isPresent(audioURL(for: id)) == false
            case .missing, .damaged: useless = true
            case .unreadable: useless = false
            }
            if useless { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// A keyboard ended between saving a clip's audio and moving it into the
    /// inbox leaves the clip complete in staging. It is moved in once it is
    /// old enough that no keyboard can still be writing it.
    private func recoverStaged(at now: Date = Date()) {
        let files = FileManager.default
        for staged in folders(in: staging) {
            guard let id = UUID(uuidString: staged.lastPathComponent) else {
                try? files.removeItem(at: staged)
                continue
            }
            switch record(in: staged) {
            case let .clip(clip):
                guard abs(now.timeIntervalSince(clip.updatedAt)) > Self.staleAfter else { continue }
                if clip.requestID == id, isPresent(staged.appendingPathComponent("audio.m4a")) == true {
                    try? files.createDirectory(at: directory, withIntermediateDirectories: true)
                    if isPresent(folder(id)) == false { try? files.moveItem(at: staged, to: folder(id)) }
                } else if isPresent(staged.appendingPathComponent("audio.m4a")) == false {
                    try? files.removeItem(at: staged)
                }
            case .missing, .damaged:
                // A keyboard creates the folder a moment before it writes the
                // record, so a folder without one is removed only once it is
                // too old to be a save in progress.
                if let created = created(staged), now.timeIntervalSince(created) > Self.staleAfter {
                    try? files.removeItem(at: staged)
                }
            case .unreadable:
                continue
            }
        }
    }

    private func created(_ url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return [values?.creationDate, values?.contentModificationDate].compactMap { $0 }.max()
    }

    /// Recordings stay on this device: they are not copied into iCloud or
    /// computer backups, the same as the recordings the app saves itself.
    private func keepOutOfBackups() throws {
        for url in [directory, staging, journals] where isPresent(url) != false {
            try excludeFromBackup(url)
        }
    }

    private static let log = Logger(subsystem: "com.kyleqi.voicetype", category: "KeyboardClipInbox")

    private func folders(in parent: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
    }

    /// Whether a file is there; nil when that could not be found out.
    private func isPresent(_ url: URL) -> Bool? {
        do {
            return try url.checkResourceIsReachable()
        } catch {
            return Self.isMissingFile(error) ? false : nil
        }
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
            || (error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError)
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    private func record(in folder: URL) -> Record {
        let data: Data
        do {
            data = try read(folder.appendingPathComponent("clip.json"))
        } catch {
            return Self.isMissingFile(error) ? .missing : .unreadable
        }
        guard let clip = try? JSONDecoder().decode(KeyboardClip.self, from: data) else { return .damaged }
        return .clip(clip)
    }

    private func write(_ clip: KeyboardClip) throws {
        try JSONEncoder().encode(clip).write(to: recordURL(for: clip.requestID), options: .atomic)
    }
}


/// The raw audio of one clip, appended as it is recorded.
final class KeyboardClipJournal {
    let requestID: UUID
    private let handle: FileHandle

    init(requestID: UUID, handle: FileHandle) {
        self.requestID = requestID
        self.handle = handle
    }

    deinit {
        try? handle.close()
    }

    /// Adds 16-bit mono samples. Throws when storage refuses them.
    func append(_ samples: Data) throws {
        try handle.write(contentsOf: samples)
    }
}
