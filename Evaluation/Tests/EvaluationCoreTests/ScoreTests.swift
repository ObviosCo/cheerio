import Testing

@testable import EvaluationCore

typealias Turn = EvaluationCase.Turn

@Suite struct TranscriptionScoreTests {
    @Test func formattingAndFillersAreNotErrors() {
        let score = TranscriptionScore.score(
            reference: "Um, we need twenty three units, okay?", terms: [], hypothesis: "We need 23 units. OKAY")
        #expect(score[.wordErrors] == Tally(0, of: 6))
    }

    @Test func decimalsMatchHowTheyAreSaid() {
        #expect(Words.normalized("Up 2.25, not 1,500.") == Words.normalized("up two point two five not one thousand five hundred"))
        #expect(Words.normalized("At that point 40 left") == ["at", "that", "point", "forty", "left"])
    }

    @Test func countsSubstitutionsDeletionsAndInsertions() {
        #expect(WordErrors.count(reference: ["a", "b", "c", "d"], hypothesis: ["a", "x", "c", "d", "e"]) == 2)
        #expect(WordErrors.count(reference: ["a", "b"], hypothesis: []) == 2)
        #expect(WordErrors.count(reference: [], hypothesis: ["a"]) == 1)
    }

    @Test func missedTermsCountEveryTimeTheyWereSaid() {
        let score = TranscriptionScore.score(
            reference: "Cheerio syncs. Blue Harbor uses Cheerio.", terms: ["Cheerio", "Blue Harbor"],
            hypothesis: "Cheerio syncs. Blue Arbor uses cheery oh.")
        #expect(score[.missedTerms] == Tally(2, of: 3))
    }
}

@Suite struct SpeakerScoreTests {
    let reference = [Turn(speaker: "Ana", start: 0, end: 10), Turn(speaker: "Ben", start: 10, end: 20)]

    private func rate(_ metric: Metric, _ hypothesis: [Turn], known: Set<String> = ["Ana", "Ben"]) throws -> Double {
        try #require(SpeakerScore.score(reference: reference, hypothesis: hypothesis, known: known)[metric]?.rate)
    }

    @Test func perfectLabelsScoreZero() throws {
        for metric in [Metric.notRightName, .wrongName, .unnamed, .diarizationError] {
            #expect(try rate(metric, reference) == 0)
        }
    }

    @Test func swappedNamesAreWrongEvenThoughDiarizationIsPerfect() throws {
        let swapped = [Turn(speaker: "Ben", start: 0, end: 10), Turn(speaker: "Ana", start: 10, end: 20)]
        #expect(try rate(.wrongName, swapped) == 1)
        #expect(try rate(.diarizationError, swapped) == 0)
    }

    @Test func numberedVoiceIsUnnamedNotWrong() throws {
        let partly = [Turn(speaker: "Ana", start: 0, end: 10), Turn(speaker: "Speaker 1", start: 10, end: 20)]
        #expect(try rate(.unnamed, partly) == 0.5)
        #expect(try rate(.notRightName, partly) == 0.5)
        #expect(try rate(.wrongName, partly) == 0)
    }

    @Test func missedSpeechHasNoRightName() throws {
        #expect(try rate(.notRightName, [Turn(speaker: "Ana", start: 0, end: 10)]) == 0.5)
        #expect(try rate(.diarizationError, [Turn(speaker: "Ana", start: 0, end: 10)]) == 0.5)
    }

    @Test func guestMustNotBeNamed() throws {
        let everyoneIsAna = [Turn(speaker: "Ana", start: 0, end: 20)]
        #expect(try rate(.guestNamed, everyoneIsAna, known: ["Ana"]) == 1)
        #expect(try rate(.notRightName, everyoneIsAna, known: ["Ana"]) == 0)
        let guestNumbered = [Turn(speaker: "Ana", start: 0, end: 10), Turn(speaker: "Speaker 2", start: 10, end: 20)]
        #expect(try rate(.guestNamed, guestNumbered, known: ["Ana"]) == 0)
    }

    @Test func extraWrongNameOnTheSameWordsIsWrong() throws {
        #expect(try rate(.wrongName, reference + [Turn(speaker: "Ben", start: 0, end: 10)]) == 0.5)
    }
}

@Suite struct SummaryScoreTests {
    let reference = EvaluationCase.Summary(
        decisions: ["Launch the website in March"],
        actions: [.init(text: "Send the pricing sheet to Dana", owner: "Ana"), .init(text: "Book the venue", owner: "Ben")])

    @Test func findsParaphrasedItemsAndWrongOwners() {
        let output = SummaryOutput(
            text: "Launch in March with 40 guests.", items: ["The website will launch in March", "Send Dana the pricing sheet"],
            actions: [.init(text: "Send Dana the pricing sheet", owner: "Ben")])
        let score = SummaryScore.score(reference: reference, transcript: "[Ana] we launch in march", output: output)
        #expect(score[.missedItems] == Tally(1, of: 3))
        #expect(score[.wrongOwner] == Tally(1, of: 1))
        #expect(score[.inventedNumbers] == Tally(1, of: 1))
    }

    @Test func correctCopyDoesNotHideAConflictingOwner() {
        let output = SummaryOutput(
            text: "", items: [],
            actions: [
                .init(text: "Send Dana the pricing sheet", owner: "Ana"), .init(text: "Send Dana the pricing sheet", owner: "Ben"),
                .init(text: "Book the venue", owner: "Ben"),
            ])
        #expect(SummaryScore.score(reference: reference, transcript: "", output: output)[.wrongOwner] == Tally(1, of: 3))
    }

    @Test func numbersMatchHoweverTheyAreWritten() {
        #expect(SummaryScore.numbers(in: "Forty guests, 120 chairs, one of them") == [["forty"], ["one", "hundred", "twenty"]])
        #expect(SummaryScore.numbers(in: "one hundred and twenty") == [["one", "hundred", "twenty"]])
        #expect(SummaryScore.numbers(in: "Up 2.5 percent") == SummaryScore.numbers(in: "two point five"))
        #expect(SummaryScore.numbers(in: "two and three") == [["two"], ["three"]])
    }
}

@Suite struct DecisionTests {
    private func report(
        _ rates: [Double], wrong: Double = 0, of total: Double = 100, split: Split = .report, failing: Set<Int> = []
    ) -> Report {
        Report(
            job: .speakers, candidate: "model", system: "test", peakMemoryMB: 0,
            cases: rates.enumerated().map { index, rate in
                CaseResult(
                    id: "m\(index)", split: split, source: "room",
                    metrics: [.notRightName: Tally(rate * 100, of: 100), .wrongName: Tally(wrong, of: total)],
                    seconds: 1, output: "", failure: failing.contains(index) ? "stopped" : nil)
            })
    }

    @Test func clearGainSwitches() {
        #expect(Decision.compare(current: report([0.2, 0.2, 0.2, 0.2]), candidate: report([0.1, 0.1, 0.1, 0.1])).verdict == .switch)
    }

    @Test func moreWrongNamesBlockAnyGain() {
        let decision = Decision.compare(
            current: report([0.2, 0.2, 0.2, 0.2], wrong: 1), candidate: report([0.1, 0.1, 0.1, 0.1], wrong: 2))
        #expect(decision.verdict == .keep)
    }

    @Test func smallOrLopsidedGainsKeepTheCurrentModel() {
        #expect(
            Decision.compare(current: report([0.2, 0.2, 0.2, 0.2]), candidate: report([0.19, 0.19, 0.19, 0.19])).verdict == .keep)
        #expect(
            Decision.compare(current: report([0.8, 0.1, 0.1, 0.1]), candidate: report([0.1, 0.12, 0.12, 0.12])).verdict == .keep)
    }

    @Test func failingMoreOftenKeepsTheCurrentModel() {
        let decision = Decision.compare(
            current: report([0.2, 0.2, 0.2, 0.2, 0.2]), candidate: report([0.1, 0.1, 0.1, 0.1, 0.1], failing: [0]))
        #expect(decision.verdict == .keep)
    }

    @Test func failuresNeitherCountAsEvidenceNorShrinkTheMajority() {
        let old = [0.2, 0.2, 0.2, 0.2]
        #expect(
            Decision.compare(current: report(old, failing: [0]), candidate: report([0.1, 0.1, 0.1, 0.1], failing: [0])).verdict
                == .notEnough)
        // Better on three of the four both finished, which is only three of six.
        let decision = Decision.compare(
            current: report(old + [0.2, 0.2], failing: [0]), candidate: report([0, 0, 0.1, 0.1, 0.1, 0.2], failing: [1]))
        #expect(decision.verdict == .keep)
    }

    @Test func failingOnMoreMeetingsBlocksEvenWithAsManyFailedRecordings() {
        func pairs(_ rate: Double, failing: Set<Int>) -> Report {
            var paired = report([Double](repeating: rate, count: 12), failing: failing)
            for index in paired.cases.indices { paired.cases[index].meeting = "meeting \(index / 2)" }
            return paired
        }
        #expect(Decision.compare(current: pairs(0.2, failing: [0, 1]), candidate: pairs(0.1, failing: [0, 1])).verdict == .switch)
        #expect(Decision.compare(current: pairs(0.2, failing: [0, 1]), candidate: pairs(0.1, failing: [0, 2])).verdict == .keep)
    }

    @Test func differentOSVersionsDecideNothing() {
        var updated = report([0.1, 0.1, 0.1, 0.1])
        updated.system = "a newer OS"
        #expect(Decision.compare(current: report([0.2, 0.2, 0.2, 0.2]), candidate: updated).verdict == .notEnough)
    }

    @Test func twoRecordingsOfOneMeetingCountOnce() {
        func pairs(_ rate: Double) -> Report {
            var paired = report([rate, rate, rate, rate])
            for index in paired.cases.indices { paired.cases[index].meeting = "meeting \(index / 2)" }
            return paired
        }
        #expect(Decision.compare(current: pairs(0.2), candidate: pairs(0.1)).verdict == .notEnough)
    }

    @Test func firstCostlyMistakeBlocksEvenWithNothingToCompareItWith() {
        let old = [0.2, 0.2, 0.2, 0.2]
        let decision = Decision.compare(current: report(old, wrong: 0, of: 0), candidate: report([0.1, 0.1, 0.1, 0.1], wrong: 1))
        #expect(decision.verdict == .keep)
    }

    @Test func tuningMeetingsAndTooFewMeetingsDecideNothing() {
        #expect(
            Decision.compare(current: report([0.2, 0.2, 0.2, 0.2], split: .tune), candidate: report([0, 0, 0, 0], split: .tune)).verdict
                == .notEnough)
        #expect(Decision.compare(current: report([0.2, 0.2]), candidate: report([0, 0])).verdict == .notEnough)
    }
}
