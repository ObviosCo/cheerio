import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import OSLog

/// A person whose voice may be in a recording.
public struct KnownVoice: Sendable {
    enum Reference {
        case sample(URL)
        case voiceprint(Voiceprint)
    }

    public let name: String
    let reference: Reference

    public init(name: String, sample: URL) {
        self.name = name
        reference = .sample(sample)
    }

    /// For someone whose recording was never on this device.
    public init(name: String, voiceprint: Voiceprint) {
        self.name = name
        reference = .voiceprint(voiceprint)
    }
}

/// Recognizes the voices ``SpeakerAttributionService`` separated, by comparing a
/// voiceprint of each with one of everybody who may have been there.
///
/// Like Sortformer, the models ship in the app and are never downloaded.
///
/// Unchecked because FluidAudio's manager isn't marked Sendable. It is only written to
/// in `init`, and it runs predictions one call at a time on an actor of its own.
public final class VoiceprintNaming: @unchecked Sendable {
    /// The two halves of the voice model, as compiled `.mlmodelc` folders.
    public struct Models: Sendable {
        public let filterbank: URL
        public let embedding: URL

        public init(filterbank: URL, embedding: URL) {
            self.filterbank = filterbank
            self.embedding = embedding
        }
    }

    /// Goes into every voiceprint. Change it with anything that changes the numbers:
    /// the model files, or a FluidAudio version that prepares the audio differently.
    public static let model = "community-1-fluidaudio-0.18.4"

    /// Chosen on public meetings that weren't used to judge the result. There, the right
    /// person was at most 0.31 away and the closest a guest came to anyone was 0.57. One
    /// voice that mixed two people was about 0.42 from both, which the lead is for.
    public static let matcher = VoiceprintMatcher(maximumDistance: 0.45, minimumLead: 0.1)

    private static let sampleRate = 16_000.0

    private let manager = OfflineDiarizerManager()
    private let log = Logger(subsystem: "co.obvios.cheerio.mac", category: "VoiceprintNaming")

    /// Async only to load the models off the caller's actor, which is usually the main one.
    public init(models: Models) async throws {
        // The filterbank is fastest on the CPU, which is where FluidAudio puts it too.
        let filterbankUnits = MLModelConfiguration()
        filterbankUnits.computeUnits = .cpuOnly
        let embeddingUnits = MLModelConfiguration()
        #if os(iOS)
            // Processing can continue in the background, where iOS refuses GPU work.
            embeddingUnits.computeUnits = .cpuAndNeuralEngine
        #else
            embeddingUnits.computeUnits = .all
        #endif
        let filterbank = try MLModel(contentsOf: models.filterbank, configuration: filterbankUnits)
        let embedding = try MLModel(contentsOf: models.embedding, configuration: embeddingUnits)
        // FluidAudio's type also holds the models that find speech and group voices.
        // Making a voiceprint uses neither, so they aren't in the app and the
        // filterbank stands in for them.
        manager.initialize(
            models: OfflineDiarizerModels(
                segmentationModel: filterbank, fbankModel: filterbank, embeddingModel: embedding,
                pldaRhoModel: filterbank, pldaPsi: [], compilationDuration: 0))
    }

    /// Gives a name to every voice in `turns` that clearly belongs to one of `people`.
    /// The rest keep their label.
    public func name(_ turns: [SpeakerTurn], in audioFile: URL, among people: [KnownVoice]) async throws -> [SpeakerTurn] {
        var known: [(name: String, print: Voiceprint)] = []
        for person in people {
            let sample: URL
            switch person.reference {
            case .voiceprint(let print):
                known.append((person.name, print))
                continue
            case .sample(let url): sample = url
            }
            do {
                if let print = try await voiceprint(of: sample) {
                    known.append((person.name, print))
                } else {
                    log.error("A voice sample is empty")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // One unreadable sample shouldn't leave everybody else unnamed.
                log.error("Can't make a voiceprint from a sample: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !known.isEmpty else { return turns }

        var names: [String: String] = [:]
        for label in Set(turns.map(\.label)).sorted() {
            let speech = VoiceprintMatcher.clearSpeech(of: label, in: turns)
            guard let print = try await voiceprint(of: audioFile, during: speech) else { continue }
            names[label] = Self.matcher.name(for: print, among: known)
        }
        log.notice("Named \(names.count, privacy: .public) voices with \(known.count, privacy: .public) known")
        return VoiceprintMatcher.relabel(turns, names: names)
    }

    /// The voiceprint of the one person speaking in the given stretches of `file`, or in
    /// its first minute. A sample taken from a meeting can hold everything they said
    /// there. Nil if there's nothing to listen to.
    public func voiceprint(of file: URL, during speech: [Range<TimeInterval>] = [0..<60]) async throws -> Voiceprint? {
        let (samples, spans) = try Self.read(speech, from: file)
        return try await voiceprint(of: samples, during: spans)
    }

    /// The voiceprint of a sample in the format that ``TeamSample`` encodes.
    public func voiceprint(ofSample pcm: Data) async throws -> Voiceprint? {
        let samples = TeamSample.samples(pcm)
        return try await voiceprint(of: samples, during: [0..<Double(samples.count) / Self.sampleRate])
    }

    private func voiceprint(of samples: [Float], during spans: [Range<TimeInterval>]) async throws -> Voiceprint? {
        guard !samples.isEmpty, !spans.isEmpty else { return nil }
        let parts = try await manager.embedSpans(audioSource: ArrayAudioSampleSource(samples: samples), spans: spans)
        return Voiceprint(
            model: Self.model, averaging: zip(parts, spans).map { (values: $0, duration: $1.upperBound - $1.lowerBound) })
    }

    /// Reads only the stretches asked for, end to end, and where each one landed. An
    /// hour of audio is about 230 MB in memory, and a voiceprint needs a minute of it.
    static func read(
        _ speech: [Range<TimeInterval>], from url: URL
    ) throws -> (samples: [Float], spans: [Range<TimeInterval>]) {
        let file = try AVAudioFile(forReading: url)
        let converter = AudioConverter()
        let rate = file.processingFormat.sampleRate
        var samples: [Float] = []
        var spans: [Range<TimeInterval>] = []
        for range in speech {
            let end = min(AVAudioFramePosition(range.upperBound * rate), file.length)
            file.framePosition = min(max(0, AVAudioFramePosition(range.lowerBound * rate)), file.length)
            let start = samples.count
            while file.framePosition < end {
                let frames = min(AVAudioFrameCount(end - file.framePosition), ChunkedAudioReader.defaultWindowFrames)
                guard let window = try ChunkedAudioReader.nextWindow(from: file, windowFrames: frames) else { break }
                samples += try converter.resampleBuffer(window)
            }
            guard samples.count > start else { continue }
            spans.append(Double(start) / sampleRate..<Double(samples.count) / sampleRate)
        }
        return (samples, spans)
    }
}
