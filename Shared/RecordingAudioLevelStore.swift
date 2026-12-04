import Foundation

struct RecordingAudioLevelReading: Equatable, Sendable {
    let level: Double
    let peak: Double

    static let zero = RecordingAudioLevelReading(level: 0, peak: 0)
}

/// A meter for a microphone whose gain is not known in advance. The keyboard's
/// capture is unprocessed and quiet, so fixed decibel bounds leave speech as a
/// row of dots. This one keeps a running estimate of the room and of the speaker's loudest recent sound and draws
/// between the two: silence is zero and ordinary speech fills the height,
/// whatever the hardware gain.
struct RecordingAudioLevelAutoRange {
    /// A finger landing on the phone is louder than any speech after it.
    static let settlingTime: TimeInterval = 0.15
    /// Below this the bar would only flicker with room noise.
    static let noiseGate: Double = 0.03

    private var roomDB: Double = -60
    private var speechDB: Double = -30
    private var elapsed: TimeInterval = 0

    mutating func measure(averageDB: Double, peakDB: Double, duration: TimeInterval) -> RecordingAudioLevelReading {
        guard averageDB.isFinite, duration > 0 else { return .zero }
        let average = max(averageDB, -90)
        let peak = max(peakDB.isFinite ? peakDB : average, average)
        elapsed += duration

        // The room is the quietest the microphone has been lately: it follows
        // a drop at once and creeps up, so pauses between words reset it.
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
        // Steady noise peaks about 11 dB over its average; start above that.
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

    var date: Date { Date(timeIntervalSince1970: sampledAt) }
}

enum RecordingAudioLevelStore {
    /// How old a level sample may be and still be drawn.
    static let freshnessWindow: ClosedRange<TimeInterval> = -0.1...0.35
}
