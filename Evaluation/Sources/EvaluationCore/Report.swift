import Foundation

/// Every metric is a share of something going wrong, so lower is always better.
public enum Metric: String, Codable, Sendable, CaseIterable, CodingKeyRepresentable {
    case wordErrors
    case missedTerms
    case notRightName
    case wrongName
    case unnamed
    case guestNamed
    case diarizationError
    case missedItems
    case wrongOwner
    case inventedNumbers

    public var title: String {
        switch self {
        case .wordErrors: "Word errors"
        case .missedTerms: "Names and terms missed"
        case .notRightName: "Speech without the right name"
        case .wrongName: "Speech given a wrong name"
        case .unnamed: "Known people left unnamed"
        case .guestNamed: "Guests given someone's name"
        case .diarizationError: "Diarization error"
        case .missedItems: "Decisions and actions missed"
        case .wrongOwner: "Actions given to the wrong person"
        case .inventedNumbers: "Numbers not in the transcript"
        }
    }
}

/// Kept as a count and a total, so meetings pool by size instead of a two-minute
/// meeting weighing as much as an hour.
public struct Tally: Codable, Sendable, Equatable {
    public var amount: Double
    public var total: Double

    public init(_ amount: Double, of total: Double) {
        self.amount = amount
        self.total = total
    }

    public var rate: Double? { total > 0 ? amount / total : nil }
}

public struct CaseResult: Codable, Sendable {
    public var id: String
    public var meeting: String
    public var split: Split
    public var source: String
    public var metrics: [Metric: Tally]
    public var seconds: Double
    /// What the model produced, for reading and blind review.
    public var output: String
    /// Set when the model failed on this meeting.
    public var failure: String?

    public init(
        id: String, meeting: String? = nil, split: Split, source: String, metrics: [Metric: Tally], seconds: Double, output: String,
        failure: String? = nil
    ) {
        self.id = id
        self.meeting = meeting ?? id
        self.split = split
        self.source = source
        self.metrics = metrics
        self.seconds = seconds
        self.output = output
        self.failure = failure
    }
}

public struct Report: Codable, Sendable {
    public var job: Job
    public var candidate: String
    /// Apple's models change with the OS, so a result without this can't be repeated.
    public var system: String
    public var peakMemoryMB: Double
    public var cases: [CaseResult]

    public init(job: Job, candidate: String, system: String, peakMemoryMB: Double, cases: [CaseResult]) {
        self.job = job
        self.candidate = candidate
        self.system = system
        self.peakMemoryMB = peakMemoryMB
        self.cases = cases
    }

    public func rate(_ metric: Metric, ids: Set<String>? = nil) -> Double? {
        let tallies = cases.filter { ids?.contains($0.id) ?? true }.compactMap { $0.metrics[metric] }
        return Tally(tallies.map(\.amount).reduce(0, +), of: tallies.map(\.total).reduce(0, +)).rate
    }

    /// ``rate(_:ids:)``, except that a measured metric with nothing to count, such as
    /// a summary without any numbers in it, is zero mistakes instead of no answer.
    func mistakeRate(_ metric: Metric, ids: Set<String>) -> Double? {
        guard cases.contains(where: { ids.contains($0.id) && $0.metrics[metric] != nil }) else { return nil }
        return rate(metric, ids: ids) ?? 0
    }

    public var markdown: String {
        var lines = [
            "### \(candidate) (\(job.rawValue))", "",
            "\(cases.count) recordings of \(Set(cases.map(\.meeting)).count) meetings, \(cases.count { $0.failure != nil }) failed. "
                + "\(Int(cases.map(\.seconds).reduce(0, +))) s total, \(Int(peakMemoryMB)) MB peak. \(system)", "",
            "| Measure | All | Room | Call |", "|---|---:|---:|---:|",
        ]
        for metric in Metric.allCases {
            guard let all = rate(metric) else { continue }
            let room = rate(metric, ids: Set(cases.filter { $0.source == "room" }.map(\.id)))
            let call = rate(metric, ids: Set(cases.filter { $0.source == "call" }.map(\.id)))
            lines.append("| \(metric.title) | \(percent(all)) | \(percent(room)) | \(percent(call)) |")
        }
        for result in cases {
            if let failure = result.failure { lines.append("\n- \(result.id) failed: \(failure)") }
        }
        return lines.joined(separator: "\n")
    }
}

func percent(_ rate: Double?) -> String {
    rate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
}
