import AVFoundation
import CheerioKit
import EvaluationCore
import FluidAudio
import Foundation

/// A person with a voice sample. A candidate that matches voiceprints makes them
/// from `sample` itself, so enrolling is part of what gets measured.
struct KnownVoice: Sendable {
    let name: String
    let sample: URL
}

protocol TranscriptionCandidate: Sendable {
    func transcribe(_ audio: URL) async throws -> String
}

protocol SpeakerCandidate: Sendable {
    /// Turns carry a known name, or any other label for a voice it couldn't name.
    func turns(in audio: URL, voices: [KnownVoice]) async throws -> [SpeakerTurn]
}

protocol SummaryCandidate: Sendable {
    func summarize(transcript: String, owner: String?) async throws -> SummaryOutput
}

/// Every model that can be compared. To try another, conform it to the protocol for
/// its job and add a line here. Candidates may download models. The apps never do.
enum Candidates {
    static let transcription: [String: @Sendable (Options) async throws -> any TranscriptionCandidate] = [
        "apple-speech": { _ in AppleSpeech() },
        "parakeet-ultra": { _ in try await Parakeet(version: .ultra) },
        "parakeet-v2": { _ in try await Parakeet(version: .v2) },
    ]

    static let speakers: [String: @Sendable (Options) async throws -> any SpeakerCandidate] = [
        "sortformer-samples": { SortformerWithSamples(model: $0.sortformer) }
    ]

    static let summary: [String: @Sendable (Options) async throws -> any SummaryCandidate] = [
        "apple-foundation": { _ in AppleFoundation() }
    ]

    /// What the apps ship today, which every candidate is compared with.
    static let current: [Job: String] = [
        .transcription: "apple-speech", .speakers: "sortformer-samples", .summary: "apple-foundation",
    ]

    static func names(for job: Job) -> [String] {
        switch job {
        case .transcription: transcription.keys.sorted()
        case .speakers: speakers.keys.sorted()
        case .summary: summary.keys.sorted()
        }
    }
}

/// The shipping transcriber, through the code path the apps use for a saved file.
struct AppleSpeech: TranscriptionCandidate {
    func transcribe(_ audio: URL) async throws -> String {
        try await AudioFileTranscription.transcribe(audioFile: audio, channel: .me, locale: Locale(identifier: "en_US"))
            .map(\.text).joined(separator: " ")
    }
}

struct Parakeet: TranscriptionCandidate {
    private let manager: AsrManager

    init(version: AsrModelVersion) async throws {
        manager = AsrManager(models: try await AsrModels.downloadAndLoad(version: version))
    }

    func transcribe(_ audio: URL) async throws -> String {
        var state = try TdtDecoderState()
        return try await manager.transcribe(audio, decoderState: &state).text
    }
}

/// The shipping speaker labels: Sortformer listens to each person's sample first.
struct SortformerWithSamples: SpeakerCandidate {
    let model: URL

    func turns(in audio: URL, voices: [KnownVoice]) async throws -> [SpeakerTurn] {
        // The apps cap a channel's roster the same way.
        let enrolled = voices.prefix(SpeakerAttributionService.maximumSpeakers).map {
            SpeakerEnrollment(audioFile: $0.sample, name: $0.name)
        }
        return try await SpeakerAttributionService(modelURL: model).attribute(audioFile: audio, enrolling: enrolled)
    }
}

/// The shipping summary, including its chunking and its check on who owns an action.
struct AppleFoundation: SummaryCandidate {
    func summarize(transcript: String, owner: String?) async throws -> SummaryOutput {
        let notes = try await SummarizationEngine().generateEnhancedNotes(
            transcript: transcript, roughNotes: "", ownerNames: owner.map { [$0] } ?? [])
        return SummaryOutput(
            text: notes.markdown,
            items: notes.keyPoints + notes.decisions + notes.actionItems.map(\.text),
            actions: notes.actionItems.map { EvaluationCase.Action(text: $0.text, owner: $0.owner) }
        )
    }
}
