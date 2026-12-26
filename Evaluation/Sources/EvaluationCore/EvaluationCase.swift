import Foundation

/// The three jobs Cheerio gives to a local model.
public enum Job: String, Codable, Sendable, CaseIterable {
    case transcription
    case speakers
    case summary
}

/// Settings are chosen on `tune` meetings. Only `report` meetings decide a switch.
public enum Split: String, Codable, Sendable {
    case tune
    case report
}

/// One meeting with its hand-checked answers: the `case.json` in its folder.
/// A case only runs for the jobs it has answers for.
public struct EvaluationCase: Codable, Sendable {
    /// Someone Cheerio has a voice sample for. Anyone in `turns` who isn't listed
    /// is a guest, and must not be given a name.
    public struct Voice: Codable, Sendable {
        public var name: String
        /// Path relative to the case folder. Must come from a different recording.
        public var sample: String

        public init(name: String, sample: String) {
            self.name = name
            self.sample = sample
        }
    }

    public struct Turn: Codable, Sendable, Equatable {
        public var speaker: String
        public var start: Double
        public var end: Double

        public init(speaker: String, start: Double, end: Double) {
            self.speaker = speaker
            self.start = start
            self.end = end
        }
    }

    public struct Action: Codable, Sendable {
        public var text: String
        /// Who committed to it. Nil when the reference doesn't say.
        public var owner: String?

        public init(text: String, owner: String? = nil) {
            self.text = text
            self.owner = owner
        }
    }

    public struct Summary: Codable, Sendable {
        public var decisions: [String]
        public var actions: [Action]

        public init(decisions: [String], actions: [Action]) {
            self.decisions = decisions
            self.actions = actions
        }
    }

    public var id: String
    /// Set when several cases record the same meeting, so it counts as evidence once.
    public var meeting: String?
    public var split: Split
    /// "room" for one microphone hearing everyone, "call" for call audio.
    public var source: String
    /// Path relative to the case folder.
    public var audio: String
    public var voices: [Voice]?
    public var turns: [Turn]?
    /// Every word said, in order.
    public var words: String?
    /// Names and jargon that matter more than their share of the word count.
    public var terms: [String]?
    /// `[Speaker] text` lines. Summaries are made from this checked transcript, so a
    /// summary model isn't blamed for transcription or speaker mistakes.
    public var transcript: String?
    public var summary: Summary?
    /// The label the app's owner has in `transcript`, if they were there.
    public var owner: String?

    public func supports(_ job: Job) -> Bool {
        switch job {
        case .transcription: words != nil
        case .speakers: turns != nil && voices != nil
        case .summary: transcript != nil && summary != nil
        }
    }
}
