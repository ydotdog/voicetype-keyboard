import Foundation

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
struct KeyboardClipInbox {
    /// Longer than the keyboard's refresh interval by a wide margin.
    static let staleAfter: TimeInterval = 180

    let directory: URL

    static var shared: KeyboardClipInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroup).map {
            KeyboardClipInbox(directory: $0.appendingPathComponent("Library/Application Support/KeyboardClips", isDirectory: true))
        }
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
        let folder = folder(clip.requestID)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = audioURL(for: clip.requestID)
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            try write(clip)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return destination
    }

    func clip(_ id: UUID) -> KeyboardClip? {
        guard let data = try? Data(contentsOf: recordURL(for: id)) else { return nil }
        return try? JSONDecoder().decode(KeyboardClip.self, from: data)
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

    /// Folders without a readable record are leftovers and are removed.
    func clips() -> [KeyboardClip] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent), let clip = clip(id), clip.requestID == id,
                  FileManager.default.fileExists(atPath: audioURL(for: id).path) else {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            return clip
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Clips the keyboard is no longer working on.
    func abandoned(at now: Date = Date()) -> [KeyboardClip] {
        clips().filter { $0.state == .failed || now.timeIntervalSince($0.updatedAt) > Self.staleAfter }
    }

    private func write(_ clip: KeyboardClip) throws {
        try JSONEncoder().encode(clip).write(to: recordURL(for: clip.requestID), options: .atomic)
    }
}
