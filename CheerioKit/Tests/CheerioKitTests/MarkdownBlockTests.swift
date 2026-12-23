import Foundation
import Testing

@testable import CheerioKit

@Suite struct MarkdownBlockTests {
    /// The shape SummarizationEngine actually returns.
    private let notes = """
        ## Summary
        Jackson and Carter discussed voice differentiation.
        It went well.

        ## Key points
        - Jackson recorded Carter's voice
        - Carter expressed concern

        ### Decisions
        1. Keep trying
        """

    @Test func splitsSummarizerNotesIntoBlocks() {
        #expect(
            MarkdownBlock.blocks(in: notes) == [
                .heading(level: 2, text: "Summary"),
                .paragraph("Jackson and Carter discussed voice differentiation. It went well."),
                .heading(level: 2, text: "Key points"),
                .listItem(marker: "•", text: "Jackson recorded Carter's voice"),
                .listItem(marker: "•", text: "Carter expressed concern"),
                .heading(level: 3, text: "Decisions"),
                .listItem(marker: "1.", text: "Keep trying"),
            ])
    }

    @Test func recognizesEveryBulletMarker() {
        #expect(
            MarkdownBlock.blocks(in: "- a\n* b\n+ c") == [
                .listItem(marker: "•", text: "a"),
                .listItem(marker: "•", text: "b"),
                .listItem(marker: "•", text: "c"),
            ])
    }

    @Test func keepsTheAuthorsOwnNumbering() {
        #expect(
            MarkdownBlock.blocks(in: "3. third\n4) fourth") == [
                .listItem(marker: "3.", text: "third"),
                .listItem(marker: "4)", text: "fourth"),
            ])
    }

    @Test func tasksKeepTheOriginalNumberingAndInlineContent() throws {
        for (line, marker, checked, text) in [
            ("3. [x] Ship", "3.", true, "Ship"),
            ("12) [ ] **Review**", "12)", false, "**Review**"),
            ("- [X] [Plan](https://example.org)", "•", true, "[Plan](https://example.org)"),
            ("* [ ] Test", "•", false, "Test"),
        ] {
            let block = try #require(MarkdownBlock.blocks(in: line).first)
            let task = try #require(block.task)
            #expect(task.checked == checked)
            #expect(task.text == text)
            let original = String(line.drop(while: { $0 != " " }).dropFirst())
            #expect(block == .listItem(marker: marker, text: original))
        }
    }

    @Test func ordinaryBracketsLinksAndParagraphsAreNotTasks() throws {
        for line in [
            "- [team] Review", "1. [x](https://example.org)", "2) [ ](https://example.org)",
            "- [x]missing space", "7. Plain", "[x] Paragraph", "# [ ] Heading",
        ] {
            let block = try #require(MarkdownBlock.blocks(in: line).first)
            #expect(block.task == nil)
        }
    }

    @Test func unrecognizedSyntaxStaysAParagraph() {
        // Text must never disappear just because it isn't a construct we handle.
        #expect(MarkdownBlock.blocks(in: "#NoSpace") == [.paragraph("#NoSpace")])
        #expect(MarkdownBlock.blocks(in: "###") == [.paragraph("###")])
        #expect(MarkdownBlock.blocks(in: "-nospace") == [.paragraph("-nospace")])
        #expect(MarkdownBlock.blocks(in: "1.nospace") == [.paragraph("1.nospace")])
        // A year, not a list item.
        #expect(MarkdownBlock.blocks(in: "2026. What a year") == [.paragraph("2026. What a year")])
    }

    @Test func leavesInlineMarkupForTextToRender() {
        // Bold and links are `Text`'s job, so they pass through untouched.
        #expect(
            MarkdownBlock.blocks(in: "- **Owner:** Jackson") == [
                .listItem(marker: "•", text: "**Owner:** Jackson")
            ])
    }

    @Test func emptyNotesProduceNoBlocks() {
        #expect(MarkdownBlock.blocks(in: "").isEmpty)
        #expect(MarkdownBlock.blocks(in: "\n\n   \n").isEmpty)
    }

    /// `MeetingDetailView` picks the rendered-vs-empty-state branch for rough notes
    /// by asking `blocks(in:)` directly rather than checking `roughNotes.isEmpty` —
    /// a whitespace-only note is non-empty as a string but must still parse to
    /// nothing, or that check and this parser disagree about what "blank" means.
    /// Locked in under `preservingLineBreaksInParagraphs: true` specifically,
    /// since that's the exact call the view makes.
    @Test func whitespaceOnlyNotesProduceNoBlocksEvenPreservingLineBreaks() {
        #expect(MarkdownBlock.blocks(in: "   ", preservingLineBreaksInParagraphs: true).isEmpty)
        #expect(MarkdownBlock.blocks(in: "\n\n   \n", preservingLineBreaksInParagraphs: true).isEmpty)
    }

    /// Rough notes typed as one thought per line, no blank line between them — the
    /// shape `SeedDemoStore`'s demo data uses. Default joining would run all three
    /// into one sentence; #108 is why `preservingLineBreaksInParagraphs` exists.
    @Test func roughNotesKeepEachLineSeparateWhenPreserved() {
        let notes = """
            importer still 4x slower on the big fixture
            19th is fixed — WWDC week after, nobody around
            ask dana re: northgate timeline
            """
        #expect(
            MarkdownBlock.blocks(in: notes, preservingLineBreaksInParagraphs: true) == [
                .paragraph(
                    "importer still 4x slower on the big fixture\n19th is fixed — WWDC week after, nobody around\nask dana re: northgate timeline"
                )
            ])
        // Same input, default behavior: unchanged from before this parameter existed.
        #expect(
            MarkdownBlock.blocks(in: notes) == [
                .paragraph(
                    "importer still 4x slower on the big fixture 19th is fixed — WWDC week after, nobody around ask dana re: northgate timeline"
                )
            ])
    }

    /// The flag only changes paragraph joining — headings and list items, which
    /// already end a paragraph on their own line, are unaffected.
    @Test func preservingLineBreaksStillRecognizesHeadingsAndLists() {
        #expect(
            MarkdownBlock.blocks(in: "## Heading\n- item\nplain line", preservingLineBreaksInParagraphs: true) == [
                .heading(level: 2, text: "Heading"),
                .listItem(marker: "•", text: "item"),
                .paragraph("plain line"),
            ])
    }
}
