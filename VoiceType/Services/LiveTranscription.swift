@preconcurrency import AVFoundation
import Foundation
import os

enum LiveTranscriptionProtocol {
    static let name = "voicetype.realtime.v1"
    static let audioFormat = "pcm_s16le_24000_mono"
    static let sampleRate: Double = 24_000
    static let bytesPerSecond = 48_000
    static let frameBytes = 4_800
}

enum LiveTranscriptionMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

protocol LiveTranscriptionTransport: AnyObject, Sendable {
    func send(_ message: LiveTranscriptionMessage) async throws
    func receive() async throws -> LiveTranscriptionMessage
    func close()
}

final class URLSessionLiveTranscriptionTransport: LiveTranscriptionTransport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        let configuration = URLSessionConfiguration.default
        configuration.allowsConstrainedNetworkAccess = false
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
    case transcribed(TranscriptionResponse)
    case rejected(BackendClientError)
    case cancelled
    case upload(code: String?)
}

private enum LiveOutgoingMessage: Sendable {
    case audio(Data)
    case commit(TimeInterval)
}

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

@MainActor
final class LiveTranscriptionSession {
    private static let log = Logger(subsystem: "com.kyleqi.voicetype", category: "LiveTranscription")

    let requestID: UUID
    let model: String
    let context: DictationContext
    let audio: LiveAudioInput
    private(set) var isCommitted = false
    private(set) var outcome: LiveTranscriptionOutcome?

    private let transport: any LiveTranscriptionTransport
    private let outgoing: AsyncStream<LiveOutgoingMessage>.Continuation
    private let resultTimeout: Duration
    private let onPartial: @MainActor (String) -> Void
    private var isCommitQueued = false
    private var tasks: [Task<Void, Never>] = []
    private var waiters: [CheckedContinuation<LiveTranscriptionOutcome, Never>] = []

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
            Self.log.notice("Live transcription result timed out")
            self.settle(.upload(code: "timeout"))
        })
    }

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

    func cancel() {
        guard outcome == nil else { return }
        settle(.cancelled, closing: false)
        let transport = transport
        Task.detached {
            let deadline = Task {
                try? await Task.sleep(for: .seconds(2))
                transport.close()
            }
            try? await transport.send(.text(#"{"type":"cancel"}"#))
            deadline.cancel()
            transport.close()
        }
    }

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
