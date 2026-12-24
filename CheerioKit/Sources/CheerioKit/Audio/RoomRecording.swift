import AVFoundation
import Foundation

/// Stored alongside the draft in SwiftData. All positions refer to saved samples,
/// including after an interruption or a route change. Gaps add no synthetic silence.
public struct RoomRecording: Codable, Sendable, Equatable {
    public static let sampleRate = 16_000
    public static let filename = "room.wav"
    public enum Event: String, Codable, Sendable {
        case input, paused, interrupted, disconnected, stalled, storage, overflow, recovered, mark
    }
    public struct Point: Codable, Equatable, Sendable {
        public let event: Event
        public let frame: Int
        public let date: Date
        public let route: String?
        public let rate: Double?
        public var seconds: Double { Double(frame) / Double(sampleRate) }
    }
    public var frames = 0
    public var seconds: Double { Double(frames) / Double(Self.sampleRate) }
    public var points: [Point] = []
    public var recovered = false
    public enum Stage: String, Codable, Sendable { case speech, speakers, notes, title, complete }
    public var stage: Stage = .speech
    public var firstPass = true
    public var language: String?
    public var issue: String?
    public var completedTasks: Set<String> = []
    public init() {}

    public mutating func record(_ event: Event, route: String? = nil, rate: Double? = nil) {
        if event == .recovered { recovered = true }
        points.append(Point(event: event, frame: frames, date: .now, route: route, rate: rate))
    }
}

/// A single append-only PCM payload. The WAV header is the only mutable part.
/// A crash between checkpoints leaves complete samples readable by length, even
/// if the RIFF size fields are stale. No second full-size file during finalization.
struct RoomFile {
    private let file: FileHandle
    private(set) var frames: Int
    private var lastSync = 0
    private static let headerBytes = 44
    private static let limit = (Int(UInt32.max) - 36) / 2

    init(url: URL, create: Bool) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard create else { throw CocoaError(.fileNoSuchFile) }
            try Self.header(frames: 0).write(to: url, options: .withoutOverwriting)
        }
        file = try FileHandle(forUpdating: url)
        let count = Int(try file.seekToEnd()) - Self.headerBytes
        guard count >= 0, count / 2 <= Self.limit else { throw CocoaError(.fileReadCorruptFile) }
        frames = count / 2
        try file.seek(toOffset: 0)
        let existing = try file.read(upToCount: Self.headerBytes)
        let expected = Self.header(frames: frames)
        guard let existing, existing.count == Self.headerBytes, existing.prefix(4) == expected.prefix(4),
            existing[8..<40] == expected[8..<40]
        else { throw CocoaError(.fileReadCorruptFile) }
        if count % 2 != 0 { try file.truncate(atOffset: UInt64(count + Self.headerBytes - 1)) }
        try checkpoint()
        // The first write of a resumed recording must also be durable.
        lastSync = -1
    }

    static func header(frames: Int) -> Data {
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + frames * 2))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(RoomRecording.sampleRate))
        append(UInt32(RoomRecording.sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(UInt32(frames * 2))
        return bytes
    }

    mutating func append(_ data: Data) throws {
        guard !data.isEmpty, data.count.isMultiple(of: 2), data.count / 2 <= Self.limit - frames
        else { throw CocoaError(.fileWriteUnknown) }
        try file.write(contentsOf: data)
        frames += data.count / 2
        if lastSync < 0 || frames - lastSync >= 4 * RoomRecording.sampleRate { try checkpoint() }
    }

    mutating func checkpoint() throws {
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Self.header(frames: frames))
        try file.seekToEnd()
        try file.synchronize()
        lastSync = frames
    }

    mutating func close() throws {
        try checkpoint()
        try file.close()
    }
}

public final class RoomAudioWriter: Sendable {
    public enum Failure: Error, Sendable { case overflow, conversion, storage }
    private let input: AsyncThrowingStream<UnsafeTransfer<AVAudioPCMBuffer>, Error>.Continuation
    private let worker: Task<Int, Error>

    public static func recover(_ url: URL) throws -> Int {
        var file = try RoomFile(url: url, create: false)
        try file.close()
        return file.frames
    }

    public init(
        url: URL, create: Bool, progress: @escaping @Sendable (Int) -> Void,
        failure: @escaping @Sendable (Failure) -> Void
    ) {
        let (stream, input) = AsyncThrowingStream.makeStream(
            of: UnsafeTransfer<AVAudioPCMBuffer>.self,
            bufferingPolicy: .bufferingOldest(24))
        self.input = input
        worker = Task.detached(priority: .userInitiated) {
            do {
                var file = try RoomFile(url: url, create: create)
                guard
                    let target = AVAudioFormat(
                        commonFormat: .pcmFormatInt16, sampleRate: Double(RoomRecording.sampleRate),
                        channels: 1, interleaved: false)
                else { throw Failure.conversion }
                let converter = AnalyzerAudioConverter(channel: .me, target: target)
                func append(_ pcm: AVAudioPCMBuffer) throws {
                    guard let samples = pcm.int16ChannelData, pcm.frameLength > 0 else { throw Failure.conversion }
                    try file.append(Data(bytes: samples[0], count: Int(pcm.frameLength) * 2))
                    progress(file.frames)
                }
                do {
                    for try await chunk in stream {
                        guard let pcm = converter.convert(chunk.value) else { throw Failure.conversion }
                        try append(pcm)
                    }
                    try converter.drain(append)
                } catch {
                    try? file.close()
                    throw error
                }
                try file.close()
                return file.frames
            } catch {
                let reason = error as? Failure ?? .storage
                failure(reason)
                throw reason
            }
        }
    }

    public func submit(_ buffer: sending AVAudioPCMBuffer) {
        if case .dropped = input.yield(UnsafeTransfer(value: buffer)) { overflow() }
    }

    public func overflow() { input.finish(throwing: Failure.overflow) }

    public func finish() async throws -> Int {
        input.finish()
        return try await worker.value
    }
}
