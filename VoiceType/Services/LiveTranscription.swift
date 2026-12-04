@preconcurrency import AVFoundation
import Foundation
import os

/// What the service speaks at `/v1/realtime/transcriptions`.
enum LiveTranscriptionProtocol {
    static let name = "voicetype.realtime.v1"
    static let audioFormat = "pcm_s16le_24000_mono"
    static let sampleRate: Double = 24_000
    static let bytesPerSecond = 48_000
    /// 100 ms of audio.
    static let frameBytes = 4_800
}

enum LiveTranscriptionMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

/// A WebSocket to the service. `close()` may be called more than once, and
/// makes pending sends and receives throw.
protocol LiveTranscriptionTransport: AnyObject, Sendable {
    func send(_ message: LiveTranscriptionMessage) async throws
    func receive() async throws -> LiveTranscriptionMessage
    func close()
}

/// A WebSocket on its own URLSession, so closing it cancels nothing else.
final class URLSessionLiveTranscriptionTransport: LiveTranscriptionTransport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        let configuration = URLSessionConfiguration.default
        // Live audio is about 3 MB a minute; Low Data Mode uploads the
        // recording instead.
        configuration.allowsConstrainedNetworkAccess = false
        // Fail at once without a connection. The upload waits for one.
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1 << 20
        task.resume()
    }

    func send(_ message: LiveTranscriptionMessage) async throws {
        switch message {
        case let .text(text): try await task.send(.string(text))
        case let .data(data): try await task.send(.data(data))
        }
    }

    func receive() async throws -> LiveTranscriptionMessage {
        switch try await task.receive() {
        case let .string(text): return .text(text)
        case let .data(data): return .data(data)
        @unknown default: throw BackendClientError.invalidResponse
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}

enum LiveTranscriptionOutcome: Sendable {
    /// The service transcribed, charged and saved the recording.
    case transcribed(TranscriptionResponse)
    /// An upload would fail the same way, such as for a silent recording.
    case rejected(BackendClientError)
    /// The recording was thrown away.
    case cancelled
    /// Upload the recording with the same request ID. The service then
    /// returns the live transcript if it finished after all, or transcribes
    /// the upload and charges the live audio it already sent on. `code` is
    /// the service's reason, when it gave one.
    case upload(code: String?)
}

private enum LiveOutgoingMessage: Sendable {
    case audio(Data)
    case commit(TimeInterval)
}

/// Takes microphone frames from any thread and queues them to send. Gives
/// up once 10 seconds of audio are waiting: a connection that slow can't
/// return the transcript in time, so the recording is uploaded instead.
final class LiveAudioInput: Sendable {
    static let backlogLimit = 100

    private struct State {
        var unsent = 0
        var isOpen = true
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let outgoing: AsyncStream<LiveOutgoingMessage>.Continuation
    private let overflow: AsyncStream<Void>.Continuation

    fileprivate init(outgoing: AsyncStream<LiveOutgoingMessage>.Continuation, overflow: AsyncStream<Void>.Continuation) {
        self.outgoing = outgoing
        self.overflow = overflow
    }

    func append(_ frame: Data) {
        guard !frame.isEmpty else { return }
        let overflowed = state.withLock { state -> Bool in
            guard state.isOpen else { return false }
            guard state.unsent < Self.backlogLimit else {
                state.isOpen = false
                return true
            }
            state.unsent += 1
            // Queued under the lock, so no frame follows `close()`.
            outgoing.yield(.audio(frame))
            return false
        }
        if overflowed {
            overflow.yield()
            overflow.finish()
        }
    }

    fileprivate func didSend() {
        state.withLock { $0.unsent -= 1 }
    }

    fileprivate func close() {
        state.withLock { $0.isOpen = false }
        overflow.finish()
    }
}

/// Streams one recording to the service while it is spoken, and gets its
/// transcript soon after it stops.
@MainActor
final class LiveTranscriptionSession {
    private static let log = Logger(subsystem: "com.kyleqi.voicetype", category: "LiveTranscription")

    let requestID: UUID
    let model: String
    /// The languages and words the session was started with. An upload of
    /// the same recording must send the same ones to use its result.
    let context: DictationContext
    /// Where captured audio is delivered, from any thread.
    let audio: LiveAudioInput
    /// Whether the service was told the recording ended. It then finishes
    /// the transcript even if the keyboard goes away.
    private(set) var isCommitted = false
    private(set) var outcome: LiveTranscriptionOutcome?

    private let transport: any LiveTranscriptionTransport
    private let outgoing: AsyncStream<LiveOutgoingMessage>.Continuation
    private let resultTimeout: Duration
    private let onPartial: @MainActor (String) -> Void
    private var isCommitQueued = false
    private var tasks: [Task<Void, Never>] = []
    private var waiters: [CheckedContinuation<LiveTranscriptionOutcome, Never>] = []

    /// `onPartial` gets the text heard so far, a preview only.
    /// `resultTimeout` is how long to wait for the transcript after
    /// `commit`, before uploading the recording instead.
    init(
        requestID: UUID, model: String, context: DictationContext,
        transport: any LiveTranscriptionTransport, resultTimeout: Duration = .seconds(15),
        onPartial: @escaping @MainActor (String) -> Void
    ) {
        self.requestID = requestID
        self.model = model
        self.context = context
        self.transport = transport
        self.resultTimeout = resultTimeout
        self.onPartial = onPartial
        let (stream, outgoing) = AsyncStream.makeStream(of: LiveOutgoingMessage.self)
        let (overflow, overflowSignal) = AsyncStream.makeStream(of: Void.self)
        self.outgoing = outgoing
        audio = LiveAudioInput(outgoing: outgoing, overflow: overflowSignal)
        tasks = [
            Task { await self.sendAll(stream) },
            Task { await self.receiveAll() },
            Task {
                for await _ in overflow {
                    Self.log.notice("Live transcription fell behind the microphone")
                    self.settle(.upload(code: "backlog"))
                }
            },
        ]
    }

    /// Ends the recording. `audioSeconds` is its length as recorded, which
    /// the service checks against the audio it received.
    func commit(audioSeconds: TimeInterval) {
        guard outcome == nil, !isCommitQueued else { return }
        isCommitQueued = true
        audio.close()
        outgoing.yield(.commit(audioSeconds))
        outgoing.finish()
        let timeout = resultTimeout
        tasks.append(Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            // The service still finishes, and the upload returns its result.
            Self.log.notice("Live transcription result timed out")
            self.settle(.upload(code: "timeout"))
        })
    }

    /// Waits for the outcome. Cancelling the waiting task ends the session.
    func result() async -> LiveTranscriptionOutcome {
        if let outcome { return outcome }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let outcome {
                    continuation.resume(returning: outcome)
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.end() }
        }
    }

    /// Throws the recording away. The service stops at once and charges
    /// the audio it already sent on.
    func cancel() {
        guard outcome == nil else { return }
        settle(.cancelled, closing: false)
        let transport = transport
        Task.detached {
            // Sending can't be cancelled, so give up after two seconds.
            let deadline = Task {
                try? await Task.sleep(for: .seconds(2))
                transport.close()
            }
            try? await transport.send(.text(#"{"type":"cancel"}"#))
            deadline.cancel()
            transport.close()
        }
    }

    /// Stops the session without throwing the recording away. A committed
    /// recording still finishes on the service, and its upload returns that
    /// transcript; one still being recorded is cancelled.
    func end() {
        guard outcome == nil else { return }
        if isCommitQueued {
            settle(.upload(code: nil))
        } else {
            cancel()
        }
    }

    private func sendAll(_ messages: AsyncStream<LiveOutgoingMessage>) async {
        do {
            // Nothing more goes out once the session ends, besides a cancel.
            guard outcome == nil else { return }
            try await transport.send(.text(Self.startMessage(model: model, context: context)))
            for await message in messages {
                guard outcome == nil else { return }
                switch message {
                case let .audio(frame):
                    try await transport.send(.data(frame))
                    audio.didSend()
                case let .commit(seconds):
                    try await transport.send(.text(Self.commitMessage(audioSeconds: seconds)))
                    isCommitted = true
                }
            }
        } catch {
            guard outcome == nil else { return }
            Self.log.notice("Live transcription send failed: \(error.localizedDescription, privacy: .public)")
            settle(.upload(code: nil))
        }
    }

    private func receiveAll() async {
        do {
            while outcome == nil {
                guard case let .text(text) = try await transport.receive() else { continue }
                handle(Data(text.utf8))
            }
        } catch {
            guard outcome == nil else { return }
            Self.log.notice("Live transcription connection ended: \(error.localizedDescription, privacy: .public)")
            settle(.upload(code: nil))
        }
    }

    private func handle(_ data: Data) {
        guard outcome == nil, let event = try? JSONDecoder().decode(LiveServerEvent.self, from: data) else { return }
        switch event.type {
        case "ready":
            Self.log.info("Live transcription ready; model=\(self.model, privacy: .public)")
        case "partial":
            // The service sends all the text so far, or only its end when
            // `truncated`.
            let heard = (event.text ?? "").drop(while: \.isWhitespace)
            guard !heard.isEmpty else { return }
            onPartial(event.truncated == true ? "…" + heard : String(heard))
        case "done":
            if let response = try? JSONDecoder().decode(TranscriptionResponse.self, from: data) {
                settle(.transcribed(response))
            } else {
                settle(.upload(code: nil))
            }
        case "error":
            Self.log.notice("Live transcription ended: \(event.code ?? "unknown", privacy: .public)")
            settle(Self.outcome(code: event.code, status: event.status, detail: event.detail))
        default:
            // Events a newer service adds.
            break
        }
    }

    private func settle(_ outcome: LiveTranscriptionOutcome, closing: Bool = true) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        audio.close()
        outgoing.finish()
        for task in tasks { task.cancel() }
        tasks = []
        if closing { transport.close() }
        let waiters = waiters
        self.waiters = []
        for waiter in waiters { waiter.resume(returning: outcome) }
    }

    static func outcome(code: String?, status: Int?, detail: String?) -> LiveTranscriptionOutcome {
        switch code {
        case "no_speech":
            .rejected(.httpError(status: status ?? 422, message: detail ?? "", context: .general, code: code))
        case "cancelled":
            .cancelled
        default:
            .upload(code: code)
        }
    }

    /// Languages and words are JSON text, exactly as the upload form sends
    /// them, so an upload of the same recording matches this session.
    static func startMessage(model: String, context: DictationContext) throws -> String {
        let encoder = JSONEncoder()
        func json(_ values: [String]) throws -> String? {
            values.isEmpty ? nil : String(decoding: try encoder.encode(values), as: UTF8.self)
        }
        let message = LiveStartMessage(
            model: model,
            preferredLanguages: try json(context.languages),
            vocabulary: try json(context.vocabulary)
        )
        return String(decoding: try encoder.encode(message), as: UTF8.self)
    }

    static func commitMessage(audioSeconds: TimeInterval) -> String {
        let seconds = audioSeconds.isFinite ? min(max(audioSeconds, 0), 600) : 0
        return String(format: #"{"type":"commit","audio_seconds":%.2f}"#, locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
}

/// Converts captured audio of any format (or the keyboard's raw mono 16-bit
/// PCM) to the service's 24 kHz mono PCM and cuts it into 100 ms frames.
/// Not thread safe.
final class LivePCMConverter {
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: LiveTranscriptionProtocol.sampleRate,
        channels: 1, interleaved: true
    )!

    private static let maxPCMChunkSamples = 4_096
    private static let maxOutputChunkFrames: AVAudioFrameCount = 8_192

    private(set) var heardSignal = false
    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let onFrame: @Sendable (Data) -> Void
    private var pending: [UInt8] = []
    private var usedConverter = false
    private var isFinished = false

    init?(inputFormat: AVAudioFormat, onFrame: @escaping @Sendable (Data) -> Void) {
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inputFormat, to: Self.outputFormat) else { return nil }
        self.inputFormat = inputFormat
        self.converter = converter
        self.onFrame = onFrame
    }

    /// Creates a converter for raw mono 16-bit little-endian PCM samples at
    /// `sampleRate`, matching what the keyboard's capture delivers.
    convenience init?(pcm16MonoSampleRate sampleRate: Double, onFrame: @escaping @Sendable (Data) -> Void) {
        guard sampleRate.isFinite, (8_000...96_000).contains(sampleRate),
              let format = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true
              ) else { return nil }
        self.init(inputFormat: format, onFrame: onFrame)
    }

    func push(_ buffer: AVAudioPCMBuffer) {
        guard !isFinished, buffer.frameLength > 0 else { return }
        convert(buffer)
    }

    /// Pushes raw mono 16-bit little-endian PCM samples at the configured sample rate.
    func push(pcm16Mono samples: Data) {
        guard !isFinished else { return }
        let count = samples.count / MemoryLayout<Int16>.size
        guard count > 0, inputFormat.commonFormat == .pcmFormatInt16, inputFormat.channelCount == 1 else { return }
        if inputFormat.sampleRate == Self.outputFormat.sampleRate {
            let byteCount = count * MemoryLayout<Int16>.size
            samples.withUnsafeBytes { raw in
                if !heardSignal {
                    for index in 0..<count where raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self) != 0 {
                        heardSignal = true
                        break
                    }
                }
                appendBytes(raw.prefix(byteCount))
            }
            return
        }
        var sampleOffset = 0
        while sampleOffset < count {
            let chunkCount = min(count - sampleOffset, Self.maxPCMChunkSamples)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(chunkCount)),
                  let channel = buffer.int16ChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(chunkCount)
            samples.withUnsafeBytes { raw in
                for index in 0..<chunkCount {
                    let byteOffset = (sampleOffset + index) * MemoryLayout<Int16>.size
                    channel[index] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self))
                }
            }
            convert(buffer)
            sampleOffset += chunkCount
        }
    }

    /// Delivers the audio still in the converter, then the last frame.
    func finish() {
        guard !isFinished else { return }
        isFinished = true
        if usedConverter {
            convert(nil)
        }
        if !pending.isEmpty {
            onFrame(Data(pending))
            pending.removeAll()
        }
    }

    /// `nil` ends the stream.
    private func convert(_ buffer: AVAudioPCMBuffer?) {
        usedConverter = true
        let input = BufferCursor(buffer)
        let endsStream = buffer == nil
        let inputFrames = Double(buffer?.frameLength ?? 0)
        let desired = AVAudioFrameCount((inputFrames * Self.outputFormat.sampleRate / inputFormat.sampleRate).rounded(.up)) + 1_024
        let capacity = min(desired, Self.maxOutputChunkFrames)
        while let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) {
            let beforeOffset = input.offset
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { packetCount, inputStatus in
                if let next = input.take(maxFrames: packetCount) {
                    inputStatus.pointee = .haveData
                    return next
                }
                inputStatus.pointee = endsStream ? .endOfStream : .noDataNow
                return nil
            }
            append(output)
            let madeProgress = input.offset > beforeOffset || output.frameLength > 0
            let hasMoreInput = !input.isEmpty
            let outputFull = status == .haveData && output.frameLength == output.frameCapacity
            // Keep draining while unread input remains or a full output buffer
            // may have left converted audio behind.
            guard status != .error, madeProgress, (hasMoreInput || outputFull) else { return }
        }
    }

    private func append(_ output: AVAudioPCMBuffer) {
        let count = Int(output.frameLength)
        guard count > 0, let channel = output.int16ChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: channel, count: count)
        if !heardSignal {
            heardSignal = samples.contains { $0 != 0 }
        }
        // Already little-endian on every iPhone.
        appendBytes(UnsafeRawBufferPointer(samples))
    }

    private func appendBytes(_ bytes: some Collection<UInt8>) {
        pending.append(contentsOf: bytes)
        let frameBytes = LiveTranscriptionProtocol.frameBytes
        while pending.count >= frameBytes {
            onFrame(Data(pending[..<frameBytes]))
            pending.removeFirst(frameBytes)
        }
    }
}

/// Hands the converter frames from one buffer, respecting `inNumberOfPackets`
/// so large buffers are never truncated by `AVAudioConverter`.
private final class BufferCursor: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer?
    private(set) var offset: AVAudioFrameCount = 0

    init(_ buffer: AVAudioPCMBuffer?) {
        self.buffer = buffer
    }

    var isEmpty: Bool {
        guard let buffer else { return true }
        return offset >= buffer.frameLength
    }

    func take(maxFrames: AVAudioPacketCount) -> AVAudioPCMBuffer? {
        guard let buffer, offset < buffer.frameLength else { return nil }
        let remaining = buffer.frameLength - offset
        let limit = maxFrames > 0 ? min(remaining, maxFrames) : remaining
        if offset == 0, limit == buffer.frameLength {
            offset = buffer.frameLength
            return buffer
        }
        guard let slice = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: limit) else {
            offset = buffer.frameLength
            return nil
        }
        slice.frameLength = limit
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let byteOffset = Int(offset) * bytesPerFrame
        let byteCount = Int(limit) * bytesPerFrame
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList)
        for index in 0..<min(sourceBuffers.count, destinationBuffers.count) {
            guard let source = sourceBuffers[index].mData,
                  let destination = destinationBuffers[index].mData else { continue }
            destination.copyMemory(from: source.advanced(by: byteOffset), byteCount: byteCount)
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        offset += limit
        return slice
    }
}

private struct LiveStartMessage: Encodable {
    let type = "start"
    let format = LiveTranscriptionProtocol.audioFormat
    let model: String
    let preferredLanguages: String?
    let vocabulary: String?

    enum CodingKeys: String, CodingKey {
        case type, format, model, vocabulary
        case preferredLanguages = "preferred_languages"
    }
}

private struct LiveServerEvent: Decodable {
    let type: String
    let text: String?
    let truncated: Bool?
    let status: Int?
    let code: String?
    let detail: String?
}
