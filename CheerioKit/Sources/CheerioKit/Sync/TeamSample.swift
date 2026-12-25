import AVFoundation
import Foundation

/// The wire representation contains just 16 kHz mono signed little-endian PCM.
/// Your own sample always comes from the voice recorder. A guest's may come from
/// a meeting, once the person sharing has heard it and confirmed the guest agreed.
public enum TeamSample {
    public static let directory = "TeamVoices/"
    public static let maximumBytes = 60 * 32_000

    public static func path(_ id: UUID) -> String { directory + id.uuidString + ".caf" }

    /// Only the exact spelling emitted by this client belongs to the cache.
    public static func id(for path: String) -> UUID? {
        guard path.hasPrefix(directory), path.hasSuffix(".caf"),
            let id = UUID(uuidString: String(path.dropFirst(directory.count).dropLast(4))),
            path == Self.path(id)
        else { return nil }
        return id
    }

    public static func removeWithdrawnFiles(keeping ids: Set<UUID>) throws {
        try removeWithdrawnFiles(in: AudioStorage.url(forRelativePath: directory), keeping: ids)
    }

    static func removeWithdrawnFiles(in folder: URL, keeping ids: Set<UUID>) throws {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            // Not everyone has downloaded a team sample.
            return
        }
        // Never follow a link to another library or recursively remove a folder.
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw SyncError.storage }
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard let id = id(for: directory + file.lastPathComponent), !ids.contains(id) else { continue }
            let type = try manager.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard type == .typeRegular else { throw SyncError.storage }
            try manager.removeItem(at: file)
        }
    }

    public static func validate(_ data: Data) throws {
        guard (5 * 32_000...maximumBytes).contains(data.count), data.count.isMultiple(of: 2) else {
            throw SyncError.voice
        }
    }

    private static func format() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)
        else { throw SyncError.voice }
        return format
    }

    /// With `trimming`, a longer recording gives its first 60 seconds. Callers must
    /// then let the person hear what will be sent.
    public static func encode(recording: URL, trimming: Bool = false) throws -> Data {
        let file = try AVAudioFile(forReading: recording)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard duration >= 5, trimming || duration <= 60 else { throw SyncError.voice }
        let converter = AnalyzerAudioConverter(channel: .me, target: try format())
        var pcm = Data()
        func append(_ buffer: AVAudioPCMBuffer) throws {
            guard let samples = buffer.int16ChannelData else { throw SyncError.voice }
            pcm.append(Data(bytes: samples[0], count: Int(buffer.frameLength) * 2))
        }
        // Stop reading once a trimmed sample is full. The source can be a long excerpt.
        while !trimming || pcm.count < maximumBytes, let input = try ChunkedAudioReader.nextWindow(from: file) {
            guard let buffer = converter.convert(input) else { throw SyncError.voice }
            try append(buffer)
        }
        try converter.drain(append)
        if trimming { pcm = pcm.prefix(maximumBytes) }
        try validate(pcm)
        return pcm
    }

    public static func save(_ data: Data, to url: URL) throws {
        try validate(data)
        let format = try format()
        let frames = AVAudioFrameCount(data.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let samples = buffer.int16ChannelData
        else { throw SyncError.voice }
        buffer.frameLength = frames
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples[0], count: data.count))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
        try file.write(from: buffer)
    }
}

extension EnrolledSpeaker {
    public var isTeamSample: Bool { audioPath.hasPrefix(TeamSample.directory) }
}
