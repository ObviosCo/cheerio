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
        // Judged per produced action, so a correct copy can't hide a second one that
        // gives the same job to someone else.
        for action in output.actions {
            guard let owner = action.owner else { continue }
            let words = contentWords(action.text)
            let owners = reference.actions.filter { $0.owner != nil && matches(contentWords($0.text), words) }.compactMap(\.owner)
            guard !owners.isEmpty else { continue }
            attributed += 1
            if !owners.contains(owner) { misattributed += 1 }
        }

        let said = Set(numbers(in: transcript))
        let written = numbers(in: output.text)
        let invented = written.count { !said.contains($0) }

        return [
            .missedItems: Tally(Double(missed), of: Double(wanted.count)),
            .wrongOwner: Tally(Double(misattributed), of: Double(attributed)),
            .inventedNumbers: Tally(Double(invented), of: Double(written.count)),
        ]
    }

    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen",
        "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty",
        "ninety", "hundred", "thousand", "million", "billion",
    ]

    /// Every number in the text as words, whether it was written "40" or "forty". A
    /// lone "one" is left out, because it's usually not a number ("one of them").
    static func numbers(in text: String) -> [[String]] {
        var found: [[String]] = []
        var current: [String] = []
        let words = Words.normalized(text)
        for (index, word) in words.enumerated() {
            if numberWords.contains(word) {
                current.append(word)
                continue
            }
            if !current.isEmpty, index + 1 < words.count, numberWords.contains(words[index + 1]) {
                if word == "point" {
                    current.append(word)
                    continue
                }
                // "one hundred and twenty" is one number, but "two and three" is two.
                if word == "and", ["hundred", "thousand", "million", "billion"].contains(current.last ?? "") { continue }
            }
            if !current.isEmpty { found.append(current) }
            current = []
        }
        if !current.isEmpty { found.append(current) }
        return found.filter { $0 != ["one"] }
    }

    /// Whether at least half of the reference's meaningful words are in one item.
    private static func matches(_ reference: Set<String>, _ candidate: Set<String>) -> Bool {
        !reference.isEmpty && Double(reference.intersection(candidate).count) >= Double(reference.count) / 2
    }

    private static func contentWords(_ text: String) -> Set<String> {
        Set(Words.normalized(text).filter { $0.count > 2 && !common.contains($0) })
    }
}
