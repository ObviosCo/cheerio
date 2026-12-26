import Foundation

/// The one measure of speaker identification. Everything is weighted by seconds of
/// speech, because a wrong name on a long turn does more damage than on a short one.
///
/// Names are scored where exactly one person is speaking, leaving out a quarter
/// second around each change of speaker, where hand-made reference times aren't
/// precise enough to judge. Diarization error also counts overlapping speech.
public enum SpeakerScore {
    private static let framesPerSecond = 100.0
    private static let collar = 0.25

    /// - Parameter known: people with a voice sample. A reference speaker who isn't
    ///   here is a guest. A model label that isn't here is an unnamed voice.
    public static func score(
        reference: [EvaluationCase.Turn],
        hypothesis: [EvaluationCase.Turn],
        known: Set<String>
    ) -> [Metric: Tally] {
        let length = (reference + hypothesis).map { frame($0.end) }.max() ?? 0
        guard length > 0 else { return [:] }

        let referenceNames = Set(reference.map(\.speaker)).sorted()
        let labels = Set(hypothesis.map(\.speaker)).sorted()
        let expected = activity(of: reference, names: referenceNames, length: length)
        let actual = activity(of: hypothesis, names: labels, length: length)

        var ignored = [Bool](repeating: false, count: length)
        for edge in reference.flatMap({ [$0.start, $0.end] }) {
            for index in frames(from: edge - collar, to: edge + collar, length: length) { ignored[index] = true }
        }

        var knownSpeech = 0.0
        var guestSpeech = 0.0
        var right = 0.0
        var wrong = 0.0
        var unnamed = 0.0
        var guestNamed = 0.0
        var referenceTotal = 0.0
        var busiest = 0.0
        var together = [[Double]](
            repeating: [Double](repeating: 0, count: labels.count), count: referenceNames.count)

        for index in 0..<length where !ignored[index] {
            let speaking = referenceNames.indices.filter { expected[$0][index] }
            let heard = labels.indices.filter { actual[$0][index] }
            referenceTotal += Double(speaking.count)
            busiest += Double(max(speaking.count, heard.count))
            for person in speaking {
                for label in heard { together[person][label] += 1 }
            }

            guard speaking.count == 1 else { continue }
            let person = referenceNames[speaking[0]]
            let given = Set(heard.map { labels[$0] })
            let names = given.intersection(known)
            if known.contains(person) {
                knownSpeech += 1
                // A second, wrong name on the same words counts as wrong.
                if !names.subtracting([person]).isEmpty {
                    wrong += 1
                } else if names.contains(person) {
                    right += 1
                } else if !given.isEmpty {
                    unnamed += 1
                }
            } else {
                guestSpeech += 1
                if !names.isEmpty { guestNamed += 1 }
            }
        }

        let second = framesPerSecond
        return [
            .notRightName: Tally((knownSpeech - right) / second, of: knownSpeech / second),
            .wrongName: Tally(wrong / second, of: knownSpeech / second),
            .unnamed: Tally(unnamed / second, of: knownSpeech / second),
            .guestNamed: Tally(guestNamed / second, of: guestSpeech / second),
            .diarizationError: Tally((busiest - bestMatch(together)) / second, of: referenceTotal / second),
        ]
    }

    /// The most speech any one-to-one pairing of people and labels can explain.
    /// Exact, over subsets of people, which is cheap for the size of a meeting.
    static func bestMatch(_ together: [[Double]]) -> Double {
        let people = together.count
        guard people > 0, let labels = together.first?.count, labels > 0 else { return 0 }
        precondition(people <= 16, "Too many reference speakers to match exactly")
        var best = [Double](repeating: 0, count: 1 << people)
        for label in 0..<labels {
            var next = best
            for used in best.indices {
                for person in 0..<people where used & (1 << person) == 0 {
                    let with = used | (1 << person)
                    next[with] = max(next[with], best[used] + together[person][label])
                }
            }
            best = next
        }
        return best.max() ?? 0
    }

    private static func frame(_ time: Double) -> Int { Int((time * framesPerSecond).rounded()) }

    private static func frames(from start: Double, to end: Double, length: Int) -> Range<Int> {
        let lower = min(max(0, frame(start)), length)
        return lower..<min(max(lower, frame(end)), length)
    }

    private static func activity(of turns: [EvaluationCase.Turn], names: [String], length: Int) -> [[Bool]] {
        names.map { name in
            var active = [Bool](repeating: false, count: length)
            for turn in turns where turn.speaker == name {
                for index in frames(from: turn.start, to: turn.end, length: length) { active[index] = true }
            }
            return active
        }
    }
}
