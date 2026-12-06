import Foundation

struct TranscriptSnapshot: Codable, Equatable, Identifiable {
    let id: String
    let text: String
    let createdAt: Date
    let chargeText: String?

    static let empty = TranscriptSnapshot(id: "", text: "", createdAt: .distantPast, chargeText: nil)
}

enum SharedTranscriptStore {
    private static let latestTranscriptKey = "latestTranscript"
    /// One list per account, as written before each result had its own key.
    private static let legacyHistoryKey = "transcriptHistory"
    private static let entryKey = "transcriptEntry"
    private static let ownerKey = "transcriptOwner"
    private static let maximumHistoryCount = 100
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// One result as stored. `order` places it in History, newest first.
    private struct Entry: Codable {
        let snapshot: TranscriptSnapshot
        let order: Double
    }

    /// Gives each write in this process a later place than the one before.
    private final class OrderClock: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0.0
        func next() -> Double {
            lock.lock()
            defer { lock.unlock() }
            last = max(Date().timeIntervalSinceReferenceDate, last + 0.000_001)
            return last
        }
    }

    private static let clock = OrderClock()

    // Each account's history is stored under its own keys. The keyboard
    // finishes a clip on its own, so a result for one account can be written
    // after the app has moved to another, and the keyboard can be ended before
    // it takes the result back. Kept apart, such a result is never among what
    // the app reads for the account it is on.
    //
    // Each result is stored under its own key as well. The app and the
    // keyboard both add results, and neither can see what the other is about
    // to write: one list rewritten whole by both would lose whichever result
    // was written first.
    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppConstants.appGroup) }

    private static func key(_ base: String, _ owner: String?) -> String {
        owner.map { "\(base).\($0)" } ?? base
    }

    private static func entryPrefix(_ owner: String?) -> String { "\(entryKey).\(owner ?? "")." }

    /// The account the app is on. Only the app sets it, through `use(owner:)`.
    static var owner: String? { defaults?.string(forKey: ownerKey) }

    /// Makes `owner` the account whose history is read and written, and
    /// removes what is stored for any other account. History written before
    /// accounts were kept apart becomes this account's.
    static func use(owner id: String?) {
        guard let defaults else { return }
        guard let id, !id.isEmpty else {
            defaults.removeObject(forKey: ownerKey)
            defaults.synchronize()
            return
        }
        defaults.set(id, forKey: ownerKey)
        for base in [latestTranscriptKey, legacyHistoryKey] {
            if let unowned = defaults.data(forKey: base) {
                if defaults.data(forKey: key(base, id)) == nil { defaults.set(unowned, forKey: key(base, id)) }
                defaults.removeObject(forKey: base)
            }
            let mine = key(base, id)
            for stored in defaults.dictionaryRepresentation().keys where stored.hasPrefix(base + ".") && stored != mine {
                defaults.removeObject(forKey: stored)
            }
        }
        let mine = entryPrefix(id)
        for stored in defaults.dictionaryRepresentation().keys where stored.hasPrefix(entryKey + ".") && !stored.hasPrefix(mine) {
            defaults.removeObject(forKey: stored)
        }
        // Move a list written by an earlier version to one key per result.
        let legacy = legacyEntries(for: id, defaults: defaults)
        if !legacy.isEmpty {
            for entry in legacy where defaults.data(forKey: mine + entry.snapshot.id) == nil {
                write(entry, owner: id, defaults: defaults)
            }
        }
        defaults.removeObject(forKey: key(legacyHistoryKey, id))
        defaults.synchronize()
    }

    static var latest: TranscriptSnapshot {
        get { latest(for: owner) }
        set { setLatest(newValue, for: owner) }
    }

    static var history: [TranscriptSnapshot] { history(for: owner) }

    static func latest(for owner: String?) -> TranscriptSnapshot {
        guard let data = defaults?.data(forKey: key(latestTranscriptKey, owner)),
              let snapshot = try? decoder.decode(TranscriptSnapshot.self, from: data) else { return .empty }
        return snapshot
    }

    static func history(for owner: String?) -> [TranscriptSnapshot] {
        guard let defaults else { return [] }
        return Array(entries(for: owner, defaults: defaults).prefix(maximumHistoryCount).map(\.snapshot))
    }

    /// Writes a result for the account its clip was sent as, whichever
    /// account the app is on by now.
    static func publish(_ snapshot: TranscriptSnapshot, for owner: String) {
        setLatest(snapshot, for: owner)
    }

    private static func setLatest(_ snapshot: TranscriptSnapshot, for owner: String?) {
        guard let defaults else { return }
        if snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            defaults.removeObject(forKey: key(latestTranscriptKey, owner))
        } else if let data = try? encoder.encode(snapshot) {
            defaults.set(data, forKey: key(latestTranscriptKey, owner))
            add(snapshot, owner: owner, defaults: defaults)
        }
        defaults.synchronize()
    }

    /// Removes every account's history.
    static func clear() {
        guard let defaults else { return }
        for base in [latestTranscriptKey, legacyHistoryKey, entryKey] {
            defaults.removeObject(forKey: base)
            for stored in defaults.dictionaryRepresentation().keys where stored.hasPrefix(base + ".") {
                defaults.removeObject(forKey: stored)
            }
        }
        defaults.synchronize()
    }

    /// Takes back one result written for `owner`.
    static func remove(id: String, for owner: String) {
        guard let defaults else { return }
        if latest(for: owner).id == id { defaults.removeObject(forKey: key(latestTranscriptKey, owner)) }
        defaults.removeObject(forKey: entryPrefix(owner) + id)
        let legacy = legacyEntries(for: owner, defaults: defaults).map(\.snapshot)
        if legacy.contains(where: { $0.id == id }) {
            let kept = legacy.filter { $0.id != id }
            if kept.isEmpty {
                defaults.removeObject(forKey: key(legacyHistoryKey, owner))
            } else if let data = try? encoder.encode(kept) {
                defaults.set(data, forKey: key(legacyHistoryKey, owner))
            }
        }
        defaults.synchronize()
    }

    /// A recovered older clip belongs in History, not in `latest`.
    static func appendHistory(_ snapshot: TranscriptSnapshot) {
        guard let defaults else { return }
        add(snapshot, owner: owner, defaults: defaults)
        defaults.synchronize()
    }

    /// Changes the text of a result already in History, leaving its place
    /// and every other result as they are.
    static func update(_ snapshot: TranscriptSnapshot) {
        guard let defaults else { return }
        let owner = owner
        guard let existing = entries(for: owner, defaults: defaults).first(where: { $0.snapshot.id == snapshot.id })
        else { return }
        write(Entry(snapshot: snapshot, order: existing.order), owner: owner, defaults: defaults)
        if latest(for: owner).id == snapshot.id, let data = try? encoder.encode(snapshot) {
            defaults.set(data, forKey: key(latestTranscriptKey, owner))
        }
        defaults.synchronize()
    }

    /// Puts back results kept aside, oldest last, without touching any
    /// that were written meanwhile.
    static func restore(_ snapshots: [TranscriptSnapshot]) {
        guard let defaults else { return }
        let owner = owner
        let known = Set(entries(for: owner, defaults: defaults).map(\.snapshot.id))
        for (index, snapshot) in snapshots.enumerated() where !known.contains(snapshot.id) {
            write(Entry(snapshot: snapshot, order: -Double(index) - 1), owner: owner, defaults: defaults)
        }
        defaults.synchronize()
    }

    private static func add(_ snapshot: TranscriptSnapshot, owner: String?, defaults: UserDefaults) {
        guard !snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        write(Entry(snapshot: snapshot, order: clock.next()), owner: owner, defaults: defaults)
        for old in entries(for: owner, defaults: defaults).dropFirst(maximumHistoryCount) {
            defaults.removeObject(forKey: entryPrefix(owner) + old.snapshot.id)
        }
    }

    private static func write(_ entry: Entry, owner: String?, defaults: UserDefaults) {
        guard let data = try? encoder.encode(entry) else { return }
        defaults.set(data, forKey: entryPrefix(owner) + entry.snapshot.id)
    }

    /// Every result stored for `owner`, newest first.
    private static func entries(for owner: String?, defaults: UserDefaults) -> [Entry] {
        let prefix = entryPrefix(owner)
        var found: [String: Entry] = [:]
        for (stored, value) in defaults.dictionaryRepresentation() where stored.hasPrefix(prefix) {
            guard let data = value as? Data, let entry = try? decoder.decode(Entry.self, from: data) else { continue }
            found[entry.snapshot.id] = entry
        }
        for entry in legacyEntries(for: owner, defaults: defaults) where found[entry.snapshot.id] == nil {
            found[entry.snapshot.id] = entry
        }
        return found.values.sorted { ($0.order, $0.snapshot.id) > ($1.order, $1.snapshot.id) }
    }

    /// The list an earlier version wrote, placed below everything newer.
    private static func legacyEntries(for owner: String?, defaults: UserDefaults) -> [Entry] {
        guard let data = defaults.data(forKey: key(legacyHistoryKey, owner)),
              let snapshots = try? decoder.decode([TranscriptSnapshot].self, from: data) else { return [] }
        return snapshots.enumerated().map { Entry(snapshot: $1, order: -Double($0) - 1) }
    }
}
