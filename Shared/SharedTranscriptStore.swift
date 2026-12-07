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

    private struct Entry: Codable {
        let snapshot: TranscriptSnapshot
        let order: Double
    }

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

    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppConstants.appGroup) }

    private static func key(_ base: String, _ owner: String?) -> String {
        owner.map { "\(base).\($0)" } ?? base
    }

    private static func entryPrefix(_ owner: String?) -> String { "\(entryKey).\(owner ?? "")." }

    static var owner: String? { defaults?.string(forKey: ownerKey) }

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

    static func appendHistory(_ snapshot: TranscriptSnapshot) {
        guard let defaults else { return }
        add(snapshot, owner: owner, defaults: defaults)
        defaults.synchronize()
    }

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

    private static func legacyEntries(for owner: String?, defaults: UserDefaults) -> [Entry] {
        guard let data = defaults.data(forKey: key(legacyHistoryKey, owner)),
              let snapshots = try? decoder.decode([TranscriptSnapshot].self, from: data) else { return [] }
        return snapshots.enumerated().map { Entry(snapshot: $1, order: -Double($0) - 1) }
    }
}
