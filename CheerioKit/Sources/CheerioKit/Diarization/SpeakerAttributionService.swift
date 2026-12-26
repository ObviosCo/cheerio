import AVFoundation
import CoreML
import FluidAudio
import Foundation
import OSLog

/// One stretch of audio attributed to a single speaker.
public struct SpeakerTurn: Sendable, Equatable {
    /// The enrolled name if this voice was recognized (see ``VoiceprintNaming``),
    /// otherwise a generated label like "Speaker 2".
    public let label: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(label: String, startTime: TimeInterval, endTime: TimeInterval) {
        self.label = label
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// Separates speakers within a single recorded channel, using Sortformer on the
/// Neural Engine.
///
/// This exists because `SpeechTranscriber` has no speaker surface at all: the
/// mic/system split gives us Me vs Them, but it can't tell three people in a room
/// apart, or two participants on a Zoom call. Runs as a post-pass over the CAF
/// files `MeetingAudioRecorder` writes — so it must run *before* the retention
/// policy purges them.
///
/// The model is never downloaded. Cheerio has no network entitlement, so the app
/// bundles it and passes its URL in.
public actor SpeakerAttributionService {
    public enum AttributionError: Error {
        /// The bundled Core ML model wasn't where we expected it.
        case modelMissing(URL)
    }

    /// Sortformer resolves at most this many distinct speakers. Beyond it, voices
    /// get merged into existing slots rather than gaining new ones.
    public static let maximumSpeakers = 4

    private let modelURL: URL
    private let log = Logger(subsystem: "co.obvios.cheerio.mac", category: "SpeakerAttribution")

    public init(modelURL: URL) {
        self.modelURL = modelURL
    }

    /// Separates the voices in `audioFile`, labelled "Speaker 1" and so on.
    /// ``VoiceprintNaming`` puts names on them afterwards. Known voices don't go in
    /// here first: that used up speaker slots, and one person's sample could take
    /// another's, so that person was never named.
    public func attribute(audioFile: URL) async throws -> [SpeakerTurn] {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw AttributionError.modelMissing(modelURL)
        }

        let config = SortformerConfig.default
        let models = try await loadModels(config: config)
        let diarizer = SortformerDiarizer(config: config)
        diarizer.initialize(models: models)

        let converter = AudioConverter()
        // Streamed rather than materialized whole: `processComplete` needs the
        // entire channel as one [Float] up front — ~230 MB for a 60-minute side
        // (issue #7), before the model's own state. `process(samples:)` +
        // `finalizeSession` is FluidAudio's own tested streaming equivalent — its
        // SortformerStreamingIntegrationTests assert the two paths land within 1
        // frame (~80ms) of each other.
        //
        // Must be `process(samples:)`, not bare `addAudio`: `addAudio` only feeds
        // the diarizer's raw-sample buffer through one *fixed* feature-extraction
        // target (`startFeat + coreFrames + rightContext`), and `startFeat` only
        // advances inside `process()`'s chunk-draining — so addAudio-only calls
        // stop trimming that buffer after the first ~104-frame chunk and it grows
        // right back to whole-file size by the time `finalizeSession` runs.
        // `process(samples:)` drains completed chunks on every call, which is what
        // actually keeps both the raw-sample and feature buffers bounded as each
        // window is resampled and handed off.
        let file = try AVAudioFile(forReading: audioFile)
        try ChunkedAudioReader.read(file) { window in
            let chunkSamples = try converter.resampleBuffer(window)
            _ = try diarizer.process(samples: chunkSamples)
        }
        try diarizer.finalizeSession()
        let timeline = diarizer.timeline
        let turns = Self.turns(from: timeline)

        log.notice("Diarized \(audioFile.lastPathComponent, privacy: .public): \(turns.count, privacy: .public) turns")
        return turns
    }

    /// Reads a finalized `DiarizerTimeline` into the `[SpeakerTurn]` shape callers
    /// use. `internal`, not `private`, so `DiarizationMemoryHarness`'s comparison
    /// path (which builds its own timeline via the pre-fix whole-file call) turns
    /// it into the exact same shape `attribute` returns — the regression test that
    /// compares them would otherwise be comparing apples to a hand-rolled
    /// imitation of oranges.
    static func turns(from timeline: DiarizerTimeline) -> [SpeakerTurn] {
        timeline.speakers.values
            .flatMap { speaker in
                let label = "Speaker \(speaker.index + 1)"
                return speaker.finalizedSegments.map {
                    SpeakerTurn(
                        label: label,
                        startTime: TimeInterval($0.startTime),
                        endTime: TimeInterval($0.endTime)
                    )
                }
            }
            .sorted { $0.startTime < $1.startTime }
    }
}

extension SpeakerAttributionService {
    /// Loads the model, preferring a pre-compiled `.mlmodelc`.
    ///
    /// `SortformerModels.load(mainModelPath:)` runs `MLModel.compileModel` and so
    /// only accepts an `.mlpackage`. We ship the compiled form instead, which skips
    /// a few hundred milliseconds of compilation on every run and avoids needing a
    /// writable directory for the compiler's output.
    private func loadModels(config: SortformerConfig) async throws -> SortformerModels {
        guard modelURL.pathExtension == "mlmodelc" else {
            return try await SortformerModels.load(config: config, mainModelPath: modelURL)
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = SortformerModels.recommendedComputeUnits(for: config)
        let model = try MLModel(contentsOf: modelURL, configuration: configuration)
        return try SortformerModels(config: config, main: model)
    }
}

extension SpeakerTurn {
    /// Seconds of overlap between this turn and the given window.
    func overlap(start: TimeInterval, end: TimeInterval) -> TimeInterval {
        max(0, min(endTime, end) - max(startTime, start))
    }
}

/// Maps diarized turns onto already-transcribed segments.
public enum SpeakerAttribution {
    /// Whether these turns say anything the channel name doesn't already.
    ///
    /// A single diarizer-generated speaker on a channel is no more informative than
    /// "Me" or "Them" — and strictly worse, because the summarizer is told that a
    /// numbered speaker must not be assumed to be the user, so relabelling your own
    /// mic track "Speaker 1" throws away the one thing that identifies you. This is
    /// the normal case on an all-remote call, where the mic carries only your voice
    /// and nobody has enrolled it.
    ///
    /// A single *named* speaker is kept: that's a real identification.
    public static func addsInformation(_ turns: [SpeakerTurn]) -> Bool {
        let labels = Set(turns.map(\.label))
        guard labels.count == 1, let only = labels.first else { return !labels.isEmpty }
        return !TranscriptSegment.isDiarizerGeneratedLabel(only)
    }

    /// The label of the turn overlapping `start..<end` the most.
    ///
    /// Transcript segment boundaries and diarization boundaries never line up
    /// exactly, and speech overlaps, so the best we can do is pick the dominant
    /// voice for the window. Returns nil when nothing overlaps.
    public static func dominantLabel(
        start: TimeInterval,
        end: TimeInterval,
        turns: [SpeakerTurn]
    ) -> String? {
        var totalsByLabel: [String: TimeInterval] = [:]
        for turn in turns {
            let overlap = turn.overlap(start: start, end: end)
            guard overlap > 0 else { continue }
            totalsByLabel[turn.label, default: 0] += overlap
        }
        // Most overlap wins. Exact ties fall back to alphabetical order so the result
        // is stable rather than dictionary-ordered — spelled out longhand because the
        // tuple form of this comparator reads like a bug.
        return totalsByLabel.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }
}
