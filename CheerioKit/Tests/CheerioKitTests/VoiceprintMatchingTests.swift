import Foundation
import Testing

@testable import CheerioKit

@Suite struct VoiceprintMatchingTests {
    private let matcher = VoiceprintMatcher(maximumDistance: 0.5, minimumLead: 0.1)

    private func print(_ values: [Float], model: String = "test-1") -> Voiceprint { Voiceprint(model: model, values: values) }

    @Test func namesTheClosestPerson() {
        let people = [(name: "Ana", print: print([1, 0])), (name: "Ben", print: print([0, 1]))]
        #expect(matcher.name(for: print([5, 1]), among: people) == "Ana")
        #expect(matcher.name(for: print([1, 5]), among: people) == "Ben")
    }

    @Test func leavesAStrangerUnnamed() {
        #expect(matcher.name(for: print([0, 1]), among: [(name: "Ana", print: print([1, 0]))]) == nil)
        #expect(matcher.name(for: print([1, 0]), among: []) == nil)
    }

    /// A wrong name is worse than none, so two people who are about as close get neither.
    @Test func leavesACloseCallUnnamed() {
        let people = [(name: "Ana", print: print([1, 0.1])), (name: "Ben", print: print([1, -0.1]))]
        #expect(matcher.name(for: print([1, 0]), among: people) == nil)
    }

    @Test func leavesATieUnnamedWithoutAMinimumLead() {
        let matcher = VoiceprintMatcher(maximumDistance: 0.5, minimumLead: 0)
        let people = [(name: "Ana", print: print([1, 0])), (name: "Ben", print: print([1, 0]))]
        #expect(matcher.name(for: print([1, 0]), among: people) == nil)
    }

    @Test func neverComparesPrintsFromDifferentModels() {
        #expect(print([1, 0]).distance(to: print([1, 0], model: "test-2")) == nil)
        #expect(matcher.name(for: print([1, 0]), among: [(name: "Ana", print: print([1, 0], model: "test-2"))]) == nil)
    }

    @Test func longerSpeechCountsForMore() throws {
        let average = try #require(
            Voiceprint(model: "test-1", averaging: [(values: [10, 0], duration: 1), (values: [0, 1], duration: 9)]))
        let toShort = try #require(average.distance(to: print([1, 0])))
        let toLong = try #require(average.distance(to: print([0, 1])))
        #expect(toLong < toShort)
        #expect(Voiceprint(model: "test-1", averaging: []) == nil)
        #expect(Voiceprint(model: "test-1", averaging: [(values: [0, 0], duration: 3)]) == nil)
    }

    @Test func rejoinsSomeoneSplitInTwo() {
        let turns = [
            SpeakerTurn(label: "Speaker 0", startTime: 0, endTime: 2),
            SpeakerTurn(label: "Speaker 1", startTime: 2, endTime: 4),
            SpeakerTurn(label: "Speaker 2", startTime: 4, endTime: 6),
        ]
        let labels = VoiceprintMatcher.relabel(turns, names: ["Speaker 0": "Ana", "Speaker 1": "Ana"]).map(\.label)
        #expect(labels == ["Ana", "Ana", "Speaker 2"])
    }

    @Test func clearSpeechLeavesOutOverlap() {
        let turns = [
            SpeakerTurn(label: "A", startTime: 0, endTime: 10),
            SpeakerTurn(label: "B", startTime: 3, endTime: 4),
            SpeakerTurn(label: "C", startTime: 3.5, endTime: 5),
            SpeakerTurn(label: "A", startTime: 20, endTime: 21),
        ]
        // 5 to 10 is longest, then 0 to 3. The one-second turn is too short to use.
        #expect(VoiceprintMatcher.clearSpeech(of: "A", in: turns) == [5..<10, 0..<3])
        #expect(VoiceprintMatcher.clearSpeech(of: "A", in: turns, limit: 7) == [5..<10, 0..<2])
        // A talks through everything C says, so nothing of C's is usable.
        #expect(VoiceprintMatcher.clearSpeech(of: "C", in: turns, shortest: 0.5).isEmpty)
    }
}
