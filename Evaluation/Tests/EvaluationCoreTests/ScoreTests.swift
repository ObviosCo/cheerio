import EvaluationCore
import Testing

typealias Turn = EvaluationCase.Turn

@Suite struct TranscriptionScoreTests {
    @Test func formattingAndFillersAreNotErrors() {
        let score = TranscriptionScore.score(
            reference: "Um, we need twenty three units, okay?", terms: [], hypothesis: "We need 23 units. OKAY")
        #expect(score[.wordErrors] == Tally(0, of: 6))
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
}

@Suite struct DecisionTests {
    private func report(
        _ rates: [Double], wrong: Double = 0, split: Split = .report, failing: Int = 0
    ) -> Report {
        Report(
            job: .speakers, candidate: "model", system: "test", peakMemoryMB: 0,
            cases: rates.enumerated().map { index, rate in
                CaseResult(
                    id: "m\(index)", split: split, source: "room",
                    metrics: [.notRightName: Tally(rate * 100, of: 100), .wrongName: Tally(wrong, of: 100)],
                    seconds: 1, output: "", failure: index < failing ? "stopped" : nil)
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
            current: report([0.2, 0.2, 0.2, 0.2]), candidate: report([0.1, 0.1, 0.1, 0.1], failing: 1))
        #expect(decision.verdict == .keep)
    }

    @Test func tuningMeetingsAndTooFewMeetingsDecideNothing() {
        #expect(
            Decision.compare(current: report([0.2, 0.2, 0.2, 0.2], split: .tune), candidate: report([0, 0, 0, 0], split: .tune)).verdict
                == .notEnough)
        #expect(Decision.compare(current: report([0.2, 0.2]), candidate: report([0, 0])).verdict == .notEnough)
    }
}
