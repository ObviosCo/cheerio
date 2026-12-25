import Foundation
import SwiftData
import Testing

@testable import CheerioKit

/// Everything here is a synthetic meeting that this device uploaded as version 1.
@MainActor
@Suite struct MeetingMergeTests {
    private let container: ModelContainer
    private let entry: Meeting
    private let id = UUID()
    private var ledger = MeetingSyncLedger()

    init() throws {
        container = try ModelContainer(
            for: Meeting.self, TranscriptSegment.self, EnrolledSpeaker.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        entry = Meeting(title: "Weekly sync", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        entry.uuid = id
        entry.endedAt = entry.startedAt.addingTimeInterval(60)
        entry.isTitleAutomatic = true
        entry.audioDirectory = "Recordings/synthetic"
        entry.calendarEventID = "local-event"
        entry.roughNotes = "Rough"
        entry.enhancedNotes = "Summary"
        entry.participantNames = ["Casey"]
        entry.actionItems = [ActionItem(text: "Send the plan", isOwner: true, disposition: .actionable)]
        let bleed = TranscriptSegment(channel: .me, text: "Hello there", startTime: 2, endTime: 3)
        bleed.isBleed = true
        entry.segments = [
            TranscriptSegment(channel: .me, text: "Hi", startTime: 0, endTime: 1),
            TranscriptSegment(channel: .them, text: "Hello there", startTime: 2, endTime: 3),
            bleed,
        ]
        container.mainContext.insert(entry)
        try container.mainContext.save()
        try ledger.accepted(id, version: 1, content: entry.export(ownerNames: []))
    }

    /// The server's copy after somebody edits what this device last sent.
    private func edited(_ version: Int = 2, _ change: (inout [String: Any]) -> Void) throws -> ServerMeeting {
        try edited(entry.export(ownerNames: []), version, change)
    }

    private func edited(_ export: MeetingExport, _ version: Int, _ change: (inout [String: Any]) -> Void) throws -> ServerMeeting {
        let data = try MeetingExport.makeJSONEncoder().encode(export)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&fields)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let body = try JSONSerialization.data(withJSONObject: ["meeting": fields, "version": version])
        return try decoder.decode(ServerMeeting.self, from: body)
    }

    private func rename(_ fields: inout [String: Any], line: Int, to name: String) {
        var lines = fields["segments"] as? [[String: Any]] ?? []
        lines[line]["displayLabel"] = name
        fields["segments"] = lines
    }

    @Test mutating func everyEditableFieldArrivesAndLocalOnlyDataStays() throws {
        let remote = try edited {
            $0["title"] = "Launch planning"
            $0["roughNotes"] = "Better notes"
            $0["enhancedNotes"] = "Better summary"
            $0["participantNames"] = ["Casey", "Dana"]
            $0["actionItems"] = [["text": "Book a room", "owner": "Dana", "isOwner": false, "disposition": "followUp"]]
            rename(&$0, line: 1, to: "Dana")
        }
        let changed = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(changed)
        #expect(entry.title == "Launch planning")
        #expect(!entry.isTitleAutomatic)
        #expect(entry.roughNotes == "Better notes")
        #expect(entry.enhancedNotes == "Better summary")
        #expect(entry.participantNames == ["Casey", "Dana"])
        #expect(entry.actionItems.map(\.text) == ["Book a room"])
        #expect(entry.visibleTranscript.map(\.displayLabel) == ["Me", "Dana"])
        #expect(entry.visibleTranscript.last?.isSpeakerLabelManual == true)
        // An untouched line keeps its place in local speaker recognition.
        #expect(entry.visibleTranscript.first?.speakerLabel == nil)
        #expect(entry.audioDirectory == "Recordings/synthetic")
        #expect(entry.calendarEventID == "local-event")
        #expect(entry.segments.filter(\.isBleed).count == 1)
        #expect(!container.mainContext.hasChanges)
        #expect(ledger.versions[id] == 2)

        // Seeing the same version again is a no-op.
        let again = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(!again)
    }

    @Test mutating func separateEditsCombineAndTheLocalOneStaysUnsent() throws {
        let first = try edited { $0["enhancedNotes"] = "From an assistant" }
        entry.roughNotes = "Typed here"
        _ = try first.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(entry.enhancedNotes == "From an assistant")
        #expect(entry.roughNotes == "Typed here")

        // Still counted as a local edit, so a later server change to it conflicts.
        let overlapping = try edited(first.meeting, 3) { $0["roughNotes"] = "Also changed there" }
        #expect(throws: SyncError.conflict) { try overlapping.merge(into: entry, ledger: &ledger, ownerNames: []) }
        #expect(entry.roughNotes == "Typed here")
        #expect(ledger.versions[id] == 2)
    }

    @Test mutating func aConflictChangesNothing() throws {
        let remote = try edited {
            $0["title"] = "Theirs"
            $0["enhancedNotes"] = "Theirs"
        }
        entry.rename(to: "Mine")
        #expect(throws: SyncError.conflict) { try remote.merge(into: entry, ledger: &ledger, ownerNames: []) }
        #expect(entry.title == "Mine")
        #expect(entry.enhancedNotes == "Summary")
        #expect(ledger.versions[id] == 1)

        // The person can then pick the server's copy.
        ledger.conflict(id)
        _ = try remote.merge(into: entry, ledger: &ledger, ownerNames: [], replacingLocal: true)
        #expect(entry.title == "Theirs")
        #expect(entry.enhancedNotes == "Theirs")
        #expect(ledger.conflicts.isEmpty)
        #expect(ledger.versions[id] == 2)
    }

    @Test mutating func theSameEditOnBothSidesIsNotAConflict() throws {
        let remote = try edited { $0["title"] = "Agreed" }
        entry.rename(to: "Agreed")
        let changed = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(!changed)
        #expect(ledger.versions[id] == 2)
        // The ledger now says this device has the edit, so it must be on disk.
        #expect(!container.mainContext.hasChanges)
    }

    @Test mutating func aServerCopyCanLowerTrustButNeverGrantIt() throws {
        let owner: Set<String> = ["Me"]
        let demoted = try edited {
            $0["actionItems"] = [["text": "Send the plan", "isOwner": false, "disposition": "followUp"]]
        }
        _ = try demoted.merge(into: entry, ledger: &ledger, ownerNames: owner)
        #expect(entry.actionItems == [ActionItem(text: "Send the plan", isOwner: false, disposition: .followUp)])

        let promoted = try edited(demoted.meeting, 3) {
            $0["actionItems"] = [
                ["text": "Send the plan", "isOwner": true, "disposition": "actionable"],
                ["text": "Wire the money", "isOwner": true, "disposition": "actionable"],
            ]
        }
        _ = try promoted.merge(into: entry, ledger: &ledger, ownerNames: owner)
        #expect(entry.actionItems.count == 2)
        #expect(entry.actionItems.allSatisfy { !$0.isOwner && $0.disposition == .followUp })

        // Trust decided here isn't an edit, so it never blocks the next change.
        let next = try edited(promoted.meeting, 4) { $0["actionItems"] = [[String: Any]]() }
        _ = try next.merge(into: entry, ledger: &ledger, ownerNames: owner)
        #expect(entry.actionItems.isEmpty)
    }

    @Test mutating func aServerCopyLowersTrustWithoutARecordOfTheLastSync() throws {
        ledger.accepted(id, version: 1)
        let remote = try edited {
            $0["actionItems"] = [["text": "Send the plan", "isOwner": false, "disposition": "followUp"]]
        }
        _ = try remote.merge(into: entry, ledger: &ledger, ownerNames: ["Me"])
        #expect(entry.actionItems == [ActionItem(text: "Send the plan", isOwner: false, disposition: .followUp)])
    }

    @Test mutating func aNewTranscriptReplacesOnlyAnUntouchedOne() throws {
        let remote = try edited {
            $0["segments"] = [
                ["displayLabel": "Dana", "channel": "them", "startTime": 0, "endTime": 4, "text": "Transcribed again", "isOwner": false]
            ]
        }
        entry.visibleTranscript[1].assignSpeaker("Robin")
        #expect(throws: SyncError.conflict) { try remote.merge(into: entry, ledger: &ledger, ownerNames: []) }
        #expect(entry.visibleTranscript.count == 2)

        entry.visibleTranscript[1].assignSpeaker(nil)
        _ = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(entry.visibleTranscript.map(\.text) == ["Transcribed again"])
        #expect(entry.visibleTranscript.map(\.displayLabel) == ["Dana"])
        let stored = try container.mainContext.fetchCount(FetchDescriptor<TranscriptSegment>())
        #expect(stored == 2)
    }

    @Test mutating func matchingNamesOnDifferentTranscriptsAreAConflict() throws {
        let retranscribed = try edited {
            var lines = $0["segments"] as? [[String: Any]] ?? []
            lines[1]["text"] = "Transcribed again"
            $0["segments"] = lines
            rename(&$0, line: 1, to: "Robin")
        }
        let renamed = try edited { rename(&$0, line: 1, to: "Robin") }
        entry.visibleTranscript[1].assignSpeaker("Robin")
        #expect(throws: SyncError.conflict) { try retranscribed.merge(into: entry, ledger: &ledger, ownerNames: []) }
        #expect(entry.visibleTranscript.map(\.text) == ["Hi", "Hello there"])

        // The same holds when the new transcript is the one here.
        entry.visibleTranscript[1].text = "Transcribed again"
        #expect(throws: SyncError.conflict) { try renamed.merge(into: entry, ledger: &ledger, ownerNames: []) }
        #expect(ledger.versions[id] == 1)
    }

    @Test mutating func simultaneousLinesKeepTheirOwnNames() throws {
        for (index, line) in entry.visibleTranscript.enumerated() {
            (line.startTime, line.endTime) = (0, 1)
            line.channelRaw = SpeakerChannel.them.rawValue
            line.assignSpeaker(index == 0 ? "Alex" : "Blake")
        }
        try ledger.accepted(id, version: 1, content: entry.export(ownerNames: []))
        // Swapping the names also swaps the export's order for these two lines.
        let remote = try edited {
            rename(&$0, line: 0, to: "Blake")
            rename(&$0, line: 1, to: "Alex")
        }
        _ = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        let names = Dictionary(uniqueKeysWithValues: entry.visibleTranscript.map { ($0.text, $0.displayLabel) })
        #expect(names == ["Hi": "Blake", "Hello there": "Alex"])
        let again = try remote.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(!again)
    }

    @Test mutating func meetingsSyncedByAnEarlierAppStartTracking() throws {
        ledger.accepted(id, version: 1)
        #expect(ledger.fingerprint(id) == nil)
        let newer = try edited { $0["title"] = "Changed before the update" }
        #expect(throws: SyncError.conflict) { try newer.merge(into: entry, ledger: &ledger, ownerNames: []) }

        // An unchanged version still says what this device last sent, even if it
        // has been edited here since.
        let same = try edited(1) { _ in }
        entry.roughNotes = "Typed later"
        let changed = try same.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(!changed)
        #expect(entry.roughNotes == "Typed later")
        _ = try newer.merge(into: entry, ledger: &ledger, ownerNames: [])
        #expect(entry.title == "Changed before the update")
        #expect(entry.roughNotes == "Typed later")
    }

    @Test func theLedgerKeepsDigestsAndReadsOlderQueues() throws {
        let data = try JSONEncoder().encode(ledger)
        let restored = try JSONDecoder().decode(MeetingSyncLedger.self, from: data)
        #expect(restored.fingerprint(id) == ledger.fingerprint(id))
        #expect(restored.fingerprint(id) != nil)
        let text = String(decoding: data, as: UTF8.self)
        for value in ["Weekly sync", "Rough", "Summary", "Casey", "Hello there"] { #expect(!text.contains(value)) }

        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: "fingerprints")
        let older = try JSONDecoder().decode(MeetingSyncLedger.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(older.versions[id] == 1)
        #expect(older.fingerprint(id) == nil)
    }
}
