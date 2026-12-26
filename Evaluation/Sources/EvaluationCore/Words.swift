import Foundation

/// Puts reference and model text into the same form, so models are compared on the
/// words they heard and not on punctuation, fillers or "20" against "twenty".
public enum Words {
    private static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "mm", "hmm", "mmhmm", "mhm", "er", "erm", "ah"]

    public static func normalized(_ text: String) -> [String] {
        let speller = NumberFormatter()
        speller.locale = Locale(identifier: "en_US")
        speller.numberStyle = .spellOut

        let plain = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "mm-hmm", with: "mmhmm")
            // "1,500" is one number, not two.
            .replacingOccurrences(of: "(?<=[0-9]),(?=[0-9]{3})", with: "", options: .regularExpression)
            // "2.25" is said "two point two five". The dot is marked first, so that
            // only digits after a decimal are read out one by one.
            .replacingOccurrences(of: "(?<=[0-9])\\.(?=[0-9])", with: "·", options: .regularExpression)
            .replacingOccurrences(of: "(?<=·[0-9]{1,12})(?=[0-9])", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "·", with: " point ")
        return
            plain
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .flatMap { token -> [String] in
                let word = token.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if let number = Int(word), let spelled = speller.string(from: NSNumber(value: number)) {
                    return spelled.split { !$0.isLetter }.map(String.init)
                }
                return [word]
            }
            .filter { !$0.isEmpty && !fillers.contains($0) }
    }
}

/// How many word edits turn the model's transcript into the reference.
public enum WordErrors {
    public static func count(reference: [String], hypothesis: [String]) -> Int {
        // Compared as integers: a one-hour meeting is around 100 million comparisons.
        var ids: [String: Int] = [:]
        func number(_ word: String) -> Int {
            if let id = ids[word] { return id }
            let id = ids.count
            ids[word] = id
            return id
        }
        let expected = reference.map(number)
        let actual = hypothesis.map(number)
        guard !actual.isEmpty else { return expected.count }

        var row = Array(0...actual.count)
        for (i, word) in expected.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for j in actual.indices {
                let substitution = diagonal + (word == actual[j] ? 0 : 1)
                diagonal = row[j + 1]
                row[j + 1] = min(substitution, row[j] + 1, diagonal + 1)
            }
        }
        return row[actual.count]
    }
}

public enum TranscriptionScore {
    public static func score(reference: String, terms: [String], hypothesis: String) -> [Metric: Tally] {
        let expected = Words.normalized(reference)
        let actual = Words.normalized(hypothesis)
        var result: [Metric: Tally] = [
            .wordErrors: Tally(Double(WordErrors.count(reference: expected, hypothesis: actual)), of: Double(expected.count))
        ]
        if !terms.isEmpty {
            var said = 0
            var missed = 0
            for term in terms.map(Words.normalized) where !term.isEmpty {
                let wanted = occurrences(of: term, in: expected)
                said += wanted
                missed += max(0, wanted - occurrences(of: term, in: actual))
            }
            result[.missedTerms] = Tally(Double(missed), of: Double(said))
        }
        return result
    }

    private static func occurrences(of term: [String], in words: [String]) -> Int {
        guard words.count >= term.count else { return 0 }
        return (0...(words.count - term.count)).count { Array(words[$0..<($0 + term.count)]) == term }
    }
}
