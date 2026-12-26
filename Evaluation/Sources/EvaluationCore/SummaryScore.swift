import Foundation

/// What a summary model produced, free of any one model's types.
public struct SummaryOutput: Sendable {
    public var text: String
    /// Key points, decisions and action items, one per entry.
    public var items: [String]
    public var actions: [EvaluationCase.Action]

    public init(text: String, items: [String], actions: [EvaluationCase.Action]) {
        self.text = text
        self.items = items
        self.actions = actions
    }
}

/// Automatic checks that catch a worse summary model. They match on shared words, so
/// they can't tell a well-written summary from a clumsy one. That is what the blind
/// review is for.
public enum SummaryScore {
    private static let common: Set<String> = [
        "the", "and", "for", "that", "this", "with", "will", "was", "were", "are", "have", "has", "had", "they", "their", "from",
        "should", "would", "could", "about", "into", "not", "but", "you", "our", "its", "who", "what", "when", "which", "than", "then",
        "there", "been", "being", "can", "may", "his", "her", "she", "him", "them", "also", "all", "any", "out", "group", "team",
    ]

    public static func score(reference: EvaluationCase.Summary, transcript: String, output: SummaryOutput) -> [Metric: Tally] {
        let candidates = output.items.map(contentWords)
        let wanted = reference.decisions + reference.actions.map(\.text)
        let missed = wanted.count { item in !candidates.contains { matches(contentWords(item), $0) } }

        var attributed = 0
        var misattributed = 0
        for action in reference.actions {
            guard let owner = action.owner else { continue }
            let words = contentWords(action.text)
            let found = output.actions.filter { $0.owner != nil && matches(words, contentWords($0.text)) }
            guard !found.isEmpty else { continue }
            attributed += 1
            if !found.contains(where: { $0.owner == owner }) { misattributed += 1 }
        }

        let said = Set(Words.normalized(transcript))
        let numbers = output.text.split { !$0.isNumber }.map(String.init)
        let invented = numbers.count { !Set(Words.normalized($0)).isSubset(of: said) }

        return [
            .missedItems: Tally(Double(missed), of: Double(wanted.count)),
            .wrongOwner: Tally(Double(misattributed), of: Double(attributed)),
            .inventedNumbers: Tally(Double(invented), of: Double(numbers.count)),
        ]
    }

    /// Whether at least half of the reference's meaningful words are in one item.
    private static func matches(_ reference: Set<String>, _ candidate: Set<String>) -> Bool {
        !reference.isEmpty && Double(reference.intersection(candidate).count) >= Double(reference.count) / 2
    }

    private static func contentWords(_ text: String) -> Set<String> {
        Set(Words.normalized(text).filter { $0.count > 2 && !common.contains($0) })
    }
}
