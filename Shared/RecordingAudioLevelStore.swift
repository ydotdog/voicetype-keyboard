import Darwin
import Foundation
import os

struct RecordingAudioLevelReading: Equatable, Sendable {
    let level: Double
    let peak: Double

    static let zero = RecordingAudioLevelReading(level: 0, peak: 0)
}

/// Converts AVAudioRecorder decibel meters into responsive, speech-calibrated
/// normalized levels in 0...1.
///
/// Using both peak power (fast transient/syllable response) and average power
/// (vocal body) eliminates the sluggishness of average-only metering, while a
/// speech-tuned noise floor keeps quiet rooms cleanly at zero.
enum RecordingAudioLevelMeter {
    static let averageFloorDB: Double = -48
    static let averageCeilingDB: Double = -8
    static let peakFloorDB: Double = -42
    static let peakCeilingDB: Double = -4
    static let perceptualExponent: Double = 1.3
    static let noiseGate: Double = 0.03

    static func measure(averagePower: Float, peakPower: Float) -> RecordingAudioLevelReading {
        let averageDB = Double(averagePower)
        guard averageDB.isFinite else { return .zero }

        // Mathematically peak >= average for real audio; clamping also keeps
        // test doubles that only override averagePower consistent.
        let peakDB = peakPower.isFinite ? max(Double(peakPower), averageDB) : averageDB

        let averageNorm = normalized(averageDB, floor: averageFloorDB, ceiling: averageCeilingDB)
        let peakNorm = normalized(peakDB, floor: peakFloorDB, ceiling: peakCeilingDB)

        let averageLevel = pow(averageNorm, perceptualExponent)
        let peakLevel = pow(peakNorm, perceptualExponent)

        let combined = min(1, max(0, averageLevel * 0.4 + peakLevel * 0.6))
        let resolvedPeak = max(combined, peakLevel)
        if combined < noiseGate && resolvedPeak < noiseGate {
            return .zero
        }
        return RecordingAudioLevelReading(level: combined, peak: resolvedPeak)
    }

    private static func normalized(_ decibels: Double, floor: Double, ceiling: Double) -> Double {
        let span = ceiling - floor
        guard span > 0 else { return 0 }
        return min(1, max(0, (decibels - floor) / span))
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

/// A tiny, disposable signal separate from durable preferences and session IPC.
/// Uses a fixed-size 256-byte binary record written directly in place (no temp
/// files, atomic renames, JSON encoding, or held file locks) so the main app
/// can publish at 60 Hz and the keyboard can read at display refresh rate with
/// sub-millisecond latency and negligible CPU/I/O overhead.
enum RecordingAudioLevelStore {
    static let freshnessWindow: ClosedRange<TimeInterval> = -0.1...0.35

    private static let recordSize = 256
    private static let maxSessionBytes = 216
    private static let magic: UInt32 = 0x5654_4D32 // "VTM2"
    private static let sequenceLock = OSAllocatedUnfairLock<UInt32>(initialState: 1)

    private static let fileURL: URL? = {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppConstants.appGroup
        ) else { return nil }
        let directory = container.appendingPathComponent("Library/Caches/RecordingMeter", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent("level.bin")
        } catch { return nil }
    }()

    static func publish(
        sessionID: String,
        level: Double,
        peak: Double? = nil,
        at date: Date = Date()
    ) {
        guard let fileURL, !sessionID.isEmpty, date.timeIntervalSince1970.isFinite else { return }
        let sessionUTF8 = Array(sessionID.utf8)
        guard !sessionUTF8.isEmpty, sessionUTF8.count <= maxSessionBytes else { return }

        let clampedLevel = clampUnit(level)
        let clampedPeak = peak.map { max(clampedLevel, clampUnit($0)) } ?? clampedLevel
        let sampledAt = date.timeIntervalSince1970
        let seq = nextSequence()

        var record = [UInt8](repeating: 0, count: recordSize)
        record.withUnsafeMutableBytes { buffer in
            store(magic.littleEndian, at: 0, in: buffer)
            store(seq.littleEndian, at: 4, in: buffer)
            store(clampedLevel.bitPattern.littleEndian, at: 8, in: buffer)
            store(clampedPeak.bitPattern.littleEndian, at: 16, in: buffer)
            store(sampledAt.bitPattern.littleEndian, at: 24, in: buffer)
            store(UInt32(sessionUTF8.count).littleEndian, at: 32, in: buffer)
            for (index, byte) in sessionUTF8.enumerated() {
                buffer[36 + index] = byte
            }
            store(seq.littleEndian, at: 252, in: buffer)
        }

        let path = fileURL.path
        var fd = open(path, O_WRONLY)
        if fd < 0 {
            fd = createProtectedFile(at: fileURL)
        }
        guard fd >= 0 else { return }
        defer { close(fd) }

        _ = record.withUnsafeBytes { bytes in
            pwrite(fd, bytes.baseAddress, recordSize, 0)
        }
    }

    static func latest(for sessionID: String, at now: Date = Date()) -> RecordingAudioLevelSample? {
        guard let fileURL, !sessionID.isEmpty else { return nil }
        let fd = open(fileURL.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var record = [UInt8](repeating: 0, count: recordSize)
        let bytesRead = record.withUnsafeMutableBytes { bytes in
            pread(fd, bytes.baseAddress, recordSize, 0)
        }
        guard bytesRead == recordSize else { return nil }

        return record.withUnsafeBytes { buffer in
            let storedMagic = UInt32(littleEndian: load(UInt32.self, at: 0, in: buffer))
            let seqStart = UInt32(littleEndian: load(UInt32.self, at: 4, in: buffer))
            let seqEnd = UInt32(littleEndian: load(UInt32.self, at: 252, in: buffer))
            guard storedMagic == magic, seqStart != 0, seqStart == seqEnd else { return nil }

            let sessionLen = Int(UInt32(littleEndian: load(UInt32.self, at: 32, in: buffer)))
            guard sessionLen > 0, sessionLen <= maxSessionBytes else { return nil }

            let expectedUTF8 = sessionID.utf8
            guard sessionLen == expectedUTF8.count else { return nil }
            var offset = 36
            for byte in expectedUTF8 {
                guard buffer[offset] == byte else { return nil }
                offset += 1
            }

            let level = Double(bitPattern: UInt64(littleEndian: load(UInt64.self, at: 8, in: buffer)))
            let peak = Double(bitPattern: UInt64(littleEndian: load(UInt64.self, at: 16, in: buffer)))
            let sampledAt = Double(bitPattern: UInt64(littleEndian: load(UInt64.self, at: 24, in: buffer)))
            guard level.isFinite, (0...1).contains(level),
                  peak.isFinite, (0...1).contains(peak),
                  sampledAt.isFinite,
                  freshnessWindow.contains(now.timeIntervalSince1970 - sampledAt)
            else { return nil }

            return RecordingAudioLevelSample(
                sessionID: sessionID,
                level: level,
                peak: peak,
                sampledAt: sampledAt
            )
        }
    }

    static func clear() {
        guard let fileURL else { return }
        unlink(fileURL.path)
    }

    private static func createProtectedFile(at fileURL: URL) -> Int32 {
        let path = fileURL.path
        var fd = open(path, O_WRONLY | O_CREAT, 0o600)
        if fd < 0 {
            // iOS may purge Caches during a long mic session. Restore only this
            // disposable signal directory, without changing recording state.
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            fd = open(path, O_WRONLY | O_CREAT, 0o600)
        }
        #if os(iOS)
        if fd >= 0 {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
        }
        #endif
        return fd
    }

    private static func clampUnit(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    private static func nextSequence() -> UInt32 {
        sequenceLock.withLock { value in
            value &+= 1
            if value == 0 { value = 1 }
            return value
        }
    }

    private static func store<T>(_ value: T, at offset: Int, in buffer: UnsafeMutableRawBufferPointer) {
        var copy = value
        withUnsafeBytes(of: &copy) { src in
            buffer.baseAddress!.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: src.count)
        }
    }

    private static func load<T>(_ type: T.Type, at offset: Int, in buffer: UnsafeRawBufferPointer) -> T {
        buffer.loadUnaligned(fromByteOffset: offset, as: T.self)
    }
}
