import AVFoundation
import Foundation

/// The wire representation contains just 16 kHz mono signed little-endian PCM.
/// The only upload source is a single dedicated microphone enrollment take.
public enum TeamSample {
    public static let directory = "TeamVoices/"
    public static let maximumBytes = 60 * 32_000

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

    public static func encode(recording: URL) throws -> Data {
        let file = try AVAudioFile(forReading: recording)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard (5...60).contains(duration) else { throw SyncError.voice }
        let converter = AnalyzerAudioConverter(channel: .me, target: try format())
        var pcm = Data()
        try ChunkedAudioReader.read(file) { input in
            guard let buffer = converter.convert(input), let samples = buffer.int16ChannelData else { throw SyncError.voice }
            pcm.append(Data(bytes: samples[0], count: Int(buffer.frameLength) * 2))
        }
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
