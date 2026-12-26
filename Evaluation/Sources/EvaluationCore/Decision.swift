import Foundation

/// The switching rule from docs/MODEL-SELECTION.md. Written as code so that it is
/// settled before anyone sees a candidate's numbers.
public struct Decision: Sendable, Equatable {
    public enum Verdict: String, Sendable {
        case `switch` = "Switch"
        case keep = "Keep the current model"
        case notEnough = "Not enough evidence"
    }

    public let verdict: Verdict
    public let reasons: [String]

    /// A smaller gain isn't worth a new download, new failure modes and, for
    /// voiceprints, making everyone's again.
    static let requiredImprovement = 0.10
    static let requiredMeetings = 4

    public static func primary(_ job: Job) -> Metric {
        switch job {
        case .transcription: .wordErrors
        case .speakers: .notRightName
        case .summary: .missedItems
        }
    }

    /// Mistakes a better average never makes up for.
    public static func gates(_ job: Job) -> [Metric] {
        switch job {
        case .transcription: [.missedTerms]
        case .speakers: [.wrongName, .guestNamed]
        case .summary: [.wrongOwner, .inventedNumbers]
        }
    }

    public static func compare(current: Report, candidate: Report) -> Decision {
        guard current.job == candidate.job else {
            return Decision(verdict: .notEnough, reasons: ["The reports are for different jobs."])
        }
        guard current.system == candidate.system else {
            return Decision(
                verdict: .notEnough,
                reasons: ["The models ran on different OS versions (\(current.system), \(candidate.system)). Run both again on one."])
        }
        let currentCases = current.cases.filter { $0.split == .report }
        let candidateCases = candidate.cases.filter { $0.split == .report }
        guard Set(currentCases.map(\.id)) == Set(candidateCases.map(\.id)) else {
            return Decision(verdict: .notEnough, reasons: ["The models didn't run on the same meetings."])
        }
        // Two microphones in one room are one meeting, and one piece of evidence.
        let meetings = Dictionary(grouping: currentCases, by: \.meeting).mapValues { Set($0.map(\.id)) }
        guard meetings.count >= requiredMeetings else {
            return Decision(verdict: .notEnough, reasons: ["At least \(requiredMeetings) report meetings are needed."])
        }

        // Accuracy is only compared where both have an answer. A candidate can't gain
        // from that by failing on the hard meetings, because failing more blocks it.
        let failedBefore = currentCases.filter { $0.failure != nil }
        let failedAfter = candidateCases.filter { $0.failure != nil }
        let shared = Set(currentCases.filter { $0.failure == nil }.map(\.id))
            .intersection(candidateCases.filter { $0.failure == nil }.map(\.id))

        let finished = meetings.values.map { $0.intersection(shared) }.filter { !$0.isEmpty }
        guard finished.count >= requiredMeetings else {
            return Decision(verdict: .notEnough, reasons: ["Both models finished only \(finished.count) of the same meetings."])
        }

        let job = current.job
        var blockers: [String] = []
        let meetingsBefore = Set(failedBefore.map(\.meeting)).count
        let meetingsAfter = Set(failedAfter.map(\.meeting)).count
        if meetingsAfter > meetingsBefore {
            blockers.append("It failed on \(meetingsAfter) meetings, against \(meetingsBefore) now.")
        } else if failedAfter.count > failedBefore.count {
            blockers.append("It failed on \(failedAfter.count) recordings, against \(failedBefore.count) now.")
        }
        for gate in gates(job) {
            // Measured with nothing to count is zero mistakes. Not measured is skipped.
            guard let before = current.mistakeRate(gate, ids: shared), let after = candidate.mistakeRate(gate, ids: shared) else {
                continue
            }
            if after > before { blockers.append("\(gate.title) got worse: \(percent(before)) to \(percent(after)).") }
        }

        let metric = primary(job)
        guard let before = current.rate(metric, ids: shared), let after = candidate.rate(metric, ids: shared) else {
            return Decision(verdict: .notEnough, reasons: ["No meeting measured \(metric.title.lowercased())."])
        }
        let change = "\(metric.title): \(percent(before)) to \(percent(after))."
        if after > before * (1 - requiredImprovement) || before == 0 {
            blockers.append("\(change) A switch needs at least \(Int(requiredImprovement * 100))% fewer.")
        }
        let better = finished.count { ids in
            guard let old = current.rate(metric, ids: ids), let new = candidate.rate(metric, ids: ids) else { return false }
            return new < old
        }
        // Out of every report meeting, so failures can't shrink the majority it needs.
        if better * 2 <= meetings.count { blockers.append("It was better on only \(better) of \(meetings.count) meetings.") }

        guard blockers.isEmpty else { return Decision(verdict: .keep, reasons: blockers) }
        return Decision(verdict: .switch, reasons: [change, "Better on \(better) of \(meetings.count) meetings."])
    }
}
