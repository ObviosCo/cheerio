import AVFoundation
import Foundation
import Testing

@testable import CheerioKit

@Suite struct VoiceprintNamingTests {
    /// Each second of the file holds its own number, so a stretch read from the wrong
    /// place shows up as the wrong value.
    private func recording(seconds: Int, sampleRate: Double) throws -> URL {
        let url = URL(filePath: NSTemporaryDirectory()).appending(path: "voiceprint-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let frames = AVAudioFrameCount(Double(seconds) * sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try #require(buffer.floatChannelData)[0]
        for frame in 0..<Int(frames) { data[frame] = Float(frame / Int(sampleRate)) / 100 }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    @Test(arguments: [16_000.0, 48_000.0])
    func readsOnlyTheStretchesAskedFor(sampleRate: Double) throws {
        let url = try recording(seconds: 30, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        // Longest first, as the matcher returns them, and one that runs past the end.
        let (samples, spans) = try VoiceprintNaming.read([20..<23, 5..<7, 29..<40, 50..<60], from: url)

        #expect(spans.count == 3)
        #expect(spans.first?.lowerBound == 0)
        #expect(zip(spans, spans.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        #expect(try #require(spans.last).upperBound == Double(samples.count) / 16_000)
        for (span, (length, value)) in zip(spans, [(3.0, 0.2), (2.0, 0.05), (1.0, 0.29)]) {
            #expect(abs(span.upperBound - span.lowerBound - length) < 0.05)
            let inside = samples[Int((span.lowerBound + 0.4) * 16_000)]
            #expect(abs(Double(inside) - value) < 0.005)
        }
    }

    @Test(arguments: [(5, 5), (90, 60)])
    func readsNoMoreThanTheFirstMinuteOfASample(seconds: Int, read: Int) throws {
        let url = try recording(seconds: seconds, sampleRate: 16_000)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try VoiceprintNaming.read([0..<60], from: url).samples.count == read * 16_000)
    }

    /// Someone with a sample must come back under their own name, not "Speaker N".
    /// Opt-in, needs the bundled models and two recordings of the same person:
    ///   CHEERIO_MODELS=…/Cheerio/Resources/Models CHEERIO_TEST_AUDIO=… \
    ///   CHEERIO_ENROLL_AUDIO=… swift test
    @Test func namesAKnownVoice() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let models = environment["CHEERIO_MODELS"].map({ URL(fileURLWithPath: $0) }),
            let audio = environment["CHEERIO_TEST_AUDIO"].map({ URL(fileURLWithPath: $0) }),
            let sample = environment["CHEERIO_ENROLL_AUDIO"].map({ URL(fileURLWithPath: $0) })
        else { return }

        let service = SpeakerAttributionService(modelURL: models.appending(path: "Sortformer_v2.1.mlmodelc"))
        let naming = try await VoiceprintNaming(
            models: .init(
                filterbank: models.appending(path: "VoiceprintFilterbank.mlmodelc"),
                embedding: models.appending(path: "VoiceprintEmbedding.mlmodelc")))
        let turns = try await naming.name(
            service.attribute(audioFile: audio), in: audio, among: [KnownVoice(name: "Ana", sample: sample)])
        #expect(turns.contains { $0.label == "Ana" })
    }
}
