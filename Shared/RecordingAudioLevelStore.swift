import Foundation

struct RecordingAudioLevelReading: Equatable, Sendable {
    let level: Double
    let peak: Double

    static let zero = RecordingAudioLevelReading(level: 0, peak: 0)
}

struct RecordingAudioLevelAutoRange {
    static let settlingTime: TimeInterval = 0.15
    static let noiseGate: Double = 0.03

    private var roomDB: Double = -60
    private var speechDB: Double = -30
    private var elapsed: TimeInterval = 0

    mutating func measure(averageDB: Double, peakDB: Double, duration: TimeInterval) -> RecordingAudioLevelReading {
        guard averageDB.isFinite, duration > 0 else { return .zero }
        let average = max(averageDB, -90)
        let peak = max(peakDB.isFinite ? peakDB : average, average)
        elapsed += duration

        roomDB = average < roomDB ? average : min(roomDB + 3 * duration, average, -30)
        let floor = roomDB + 8
        if elapsed > Self.settlingTime, peak > speechDB {
            speechDB = min(peak, -3)
        } else {
            speechDB = max(speechDB - 6 * duration, floor + 18)
        }
        let ceiling = speechDB - 2

        func normalized(_ value: Double, from low: Double, to high: Double) -> Double {
            high > low ? min(1, max(0, (value - low) / (high - low))) : 0
        }
        let peakLevel = normalized(peak, from: floor + 6, to: ceiling)
        let averageLevel = normalized(average, from: floor, to: ceiling - 6)
        let combined = averageLevel * 0.4 + peakLevel * 0.6
        guard combined >= Self.noiseGate else { return .zero }
        return RecordingAudioLevelReading(level: combined, peak: max(combined, peakLevel))
    }
}

struct RecordingAudioLevelSample: Codable, Equatable, Sendable {
    let sessionID: String
    let level: Double
    let peak: Double
    let sampledAt: TimeInterval

    init(sessionID: String, level: Double, peak: Double? = nil, sampledAt: TimeInterval) {
        self.sessionID = sessionID
        self.level = level
        self.peak = peak ?? level
        self.sampledAt = sampledAt
    }
}

enum RecordingAudioLevelStore {
    static let freshnessWindow: ClosedRange<TimeInterval> = -0.1...0.35
}
