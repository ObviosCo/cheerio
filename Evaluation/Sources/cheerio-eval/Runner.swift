import CheerioKit
import EvaluationCore
import Foundation

struct LoadedCase {
    let folder: URL
    let details: EvaluationCase

    func file(_ path: String) throws -> URL { try Options.outsideRepository(folder.appending(path: path)) }

    /// Every folder directly inside `root` that has a `case.json`.
    static func all(in root: URL) throws -> [LoadedCase] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { folder in
                let file = folder.appending(path: "case.json")
                guard FileManager.default.fileExists(atPath: file.path) else { return nil }
                let data = try Data(contentsOf: Options.outsideRepository(file))
                return LoadedCase(folder: folder, details: try JSONDecoder().decode(EvaluationCase.self, from: data))
            }
    }
}

enum Runner {
    typealias Outcome = (metrics: [Metric: Tally], output: String)

    static func run(job: Job, candidate name: String, cases: [LoadedCase], options: Options) async throws -> Report {
        let measure = try await measurement(job: job, candidate: name, options: options)
        var results: [CaseResult] = []
        for item in cases {
            let details = item.details
            print("  \(details.id) ... ", terminator: "")
            let clock = ContinuousClock()
            let start = clock.now
            var outcome: Outcome = ([:], "")
            var failure: String?
            do {
                outcome = try await measure(item)
            } catch {
                failure = String(describing: error)
            }
            let elapsed = start.duration(to: clock.now) / .seconds(1)
            print(failure == nil ? "\(Int(elapsed)) s" : "failed")
            results.append(
                CaseResult(
                    id: details.id, meeting: details.meeting, split: details.split, source: details.source,
                    metrics: outcome.metrics, seconds: elapsed, output: outcome.output, failure: failure))
        }
        return Report(
            job: job, candidate: name, system: ProcessInfo.processInfo.operatingSystemVersionString,
            peakMemoryMB: peakMemoryMB(), cases: results)
    }

    /// Loads the model once, then returns what to do with each meeting.
    private static func measurement(
        job: Job, candidate name: String, options: Options
    ) async throws -> (LoadedCase) async throws -> Outcome {
        switch job {
        case .transcription:
            guard let make = Candidates.transcription[name] else { throw UsageError.unknownCandidate(name, job) }
            let model = try await make(options)
            return { item in
                let text = try await model.transcribe(item.file(item.details.audio))
                return (
                    TranscriptionScore.score(
                        reference: item.details.words ?? "", terms: item.details.terms ?? [], hypothesis: text), text
                )
            }
        case .speakers:
            guard let make = Candidates.speakers[name] else { throw UsageError.unknownCandidate(name, job) }
            let model = try await make(options)
            return { item in
                let voices = try (item.details.voices ?? []).map {
                    KnownVoice(name: $0.name, sample: try item.file($0.sample))
                }
                let turns = try await model.turns(in: item.file(item.details.audio), voices: voices).map {
                    EvaluationCase.Turn(speaker: $0.label, start: $0.startTime, end: $0.endTime)
                }
                let lines = turns.map { String(format: "%.2f\t%.2f\t", $0.start, $0.end) + $0.speaker }
                return (
                    SpeakerScore.score(
                        reference: item.details.turns ?? [], hypothesis: turns, known: Set(voices.map(\.name))),
                    lines.joined(separator: "\n")
                )
            }
        case .summary:
            guard let make = Candidates.summary[name] else { throw UsageError.unknownCandidate(name, job) }
            let model = try await make(options)
            return { item in
                let transcript = item.details.transcript ?? ""
                let output = try await model.summarize(transcript: transcript, owner: item.details.owner)
                let reference = item.details.summary ?? EvaluationCase.Summary(decisions: [], actions: [])
                return (SummaryScore.score(reference: reference, transcript: transcript, output: output), output.text)
            }
        }
    }

    /// The most memory this process ever used, which is why each run tests one model.
    private static func peakMemoryMB() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_048_576
    }
}
