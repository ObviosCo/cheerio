import Foundation

/// A voice described as a list of numbers. It can recognize someone, but holds no
/// audio that could be played.
public struct Voiceprint: Sendable, Equatable, Codable {
    /// The model and version that made it. Prints from different models can't be
    /// compared, so nothing here ever does.
    public let model: String
    public let values: [Float]

    public init(model: String, values: [Float]) {
        self.model = model
        self.values = values
    }

    /// Averages one print per stretch of speech, counting longer stretches for more.
    /// Nil if there is nothing usable to average.
    public init?(model: String, averaging parts: [(values: [Float], duration: TimeInterval)]) {
        var sum: [Float] = []
        for part in parts where part.duration > 0 {
            // Scaled to the same length first, so a loud stretch doesn't outweigh the rest.
            guard let unit = Self.normalized(part.values), sum.isEmpty || sum.count == unit.count else { continue }
            if sum.isEmpty { sum = [Float](repeating: 0, count: unit.count) }
            for index in unit.indices { sum[index] += unit[index] * Float(part.duration) }
        }
        guard let average = Self.normalized(sum) else { return nil }
        self.init(model: model, values: average)
    }

    /// 0 for the same direction, 2 for opposite. Nil when the two can't be compared.
    public func distance(to other: Voiceprint) -> Float? {
        guard model == other.model, values.count == other.values.count,
            let mine = Self.normalized(values), let theirs = Self.normalized(other.values)
        else { return nil }
        return 1 - zip(mine, theirs).reduce(0) { $0 + $1.0 * $1.1 }
    }

    private static func normalized(_ values: [Float]) -> [Float]? {
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length.isFinite, length > 0 else { return nil }
        return values.map { $0 / length }
    }
}

/// Puts names on the voices a diarizer separated, by comparing voiceprints.
public struct VoiceprintMatcher: Sendable {
    /// A voice farther than this from everyone stays unnamed.
    public var maximumDistance: Float
    /// How much closer the best person must be than the next. Action items trust the
    /// name on a line, so a close call stays unnamed instead of being guessed.
    public var minimumLead: Float

    public init(maximumDistance: Float, minimumLead: Float) {
        self.maximumDistance = maximumDistance
        self.minimumLead = minimumLead
    }

    public func name(for voice: Voiceprint, among people: [(name: String, print: Voiceprint)]) -> String? {
        let ranked =
            people
            .compactMap { person in voice.distance(to: person.print).map { (name: person.name, distance: $0) } }
            .sorted { $0.distance < $1.distance }
        guard let best = ranked.first, best.distance <= maximumDistance else { return nil }
        if let next = ranked.first(where: { $0.name != best.name }) {
            let lead = next.distance - best.distance
            guard lead > 0, lead >= minimumLead else { return nil }
        }
        return best.name
    }

    /// Relabels turns whose voice was recognized. Two labels can get the same name,
    /// which rejoins someone the diarizer split in two.
    public static func relabel(_ turns: [SpeakerTurn], names: [String: String]) -> [SpeakerTurn] {
        turns.map { SpeakerTurn(label: names[$0.label] ?? $0.label, startTime: $0.startTime, endTime: $0.endTime) }
    }

    /// The stretches where only `label` is speaking, longest first, up to `limit`
    /// seconds in total. Overlapping speech would blend two people into one print.
    public static func clearSpeech(
        of label: String, in turns: [SpeakerTurn], shortest: TimeInterval = 1.5, limit: TimeInterval = 60
    ) -> [Range<TimeInterval>] {
        let others = turns.filter { $0.label != label }.sorted { $0.startTime < $1.startTime }
        var clear: [Range<TimeInterval>] = []
        for turn in turns where turn.label == label {
            var start = turn.startTime
            for other in others where other.endTime > start && other.startTime < turn.endTime {
                if other.startTime > start { clear.append(start..<other.startTime) }
                start = max(start, other.endTime)
            }
            if start < turn.endTime { clear.append(start..<turn.endTime) }
        }

        var total: TimeInterval = 0
        var chosen: [Range<TimeInterval>] = []
        for range in clear.sorted(by: { $0.upperBound - $0.lowerBound > $1.upperBound - $1.lowerBound }) {
            let length = min(range.upperBound - range.lowerBound, limit - total)
            guard length >= shortest else { break }
            chosen.append(range.lowerBound..<range.lowerBound + length)
            total += length
        }
        return chosen
    }
}
