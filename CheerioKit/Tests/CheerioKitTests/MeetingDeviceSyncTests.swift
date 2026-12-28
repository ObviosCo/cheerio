import Foundation
import SwiftData
import Testing

@testable import CheerioKit

/// One person's devices and a stand-in for the server. Every meeting is synthetic.
@MainActor
@Suite struct MeetingDeviceSyncTests {
    @MainActor private final class Server {
        var stored: ServerMeeting?
        var uploads = 0
    }

    @MainActor private final class Device {
        let container: ModelContainer
        var owners: Set<String>
        var ledger = MeetingSyncLedger(enabledSince: .distantPast)

        init(owners: Set<String> = []) throws {
            self.owners = owners
            container = try ModelContainer(
                for: Meeting.self, TranscriptSegment.self, EnrolledSpeaker.self,
                configurations: ModelConfiguration(UUID().uuidString, isStoredInMemoryOnly: true))
            ledger.serverDeletes = true
        }

        var meeting: Meeting {
            get throws { try #require(try container.mainContext.fetch(FetchDescriptor<Meeting>()).first) }
        }

        func export() throws -> MeetingExport { try #require(try meeting.readOnlyExport(ownerNames: owners)) }

        func receive(_ server: Server) throws {
            let remote = try #require(server.stored)
            if try container.mainContext.fetchCount(FetchDescriptor<Meeting>()) == 0 {
                try remote.download(in: container.mainContext, ledger: &ledger, ownerNames: owners)
            } else if remote.version > ledger.versions[remote.meeting.uuid] ?? 0 {
                _ = try remote.merge(into: meeting, ledger: &ledger, ownerNames: owners)
            }
        }

        /// What the app does for a meeting that may have edits.
        func send(_ server: Server) throws {
            let local = try export()
            let shared = server.stored != nil
            if shared, try ledger.hasEdits(local) != true { return ledger.checked(local.uuid) }
            let content = try server.stored.map { try ledger.outgoing(local, over: $0.meeting) } ?? local
            let next = ServerMeeting(meeting: content, version: (server.stored?.version ?? 0) + 1)
            server.stored = next
            server.uploads += 1
            try ledger.accepted(local.uuid, version: next.version, content: content, local: local)
        }
    }

    private let server = Server()
    private let mac: Device
    private let phone: Device
    private let id = UUID()

    init() throws {
        mac = try Device(owners: ["Casey"])
        phone = try Device()
        let entry = Meeting(title: "Weekly sync", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        entry.uuid = id
        entry.endedAt = entry.startedAt.addingTimeInterval(60)
        entry.actionItems = [ActionItem(text: "Send the plan", isOwner: true, disposition: .actionable)]
        let mine = TranscriptSegment(channel: .me, text: "I'll send the plan", startTime: 0, endTime: 1)
        mine.speakerLabel = "Casey"
        entry.segments = [mine, TranscriptSegment(channel: .them, text: "Thanks", startTime: 1, endTime: 2)]
        mac.container.mainContext.insert(entry)
        try mac.container.mainContext.save()
        try mac.send(server)
        try phone.receive(server)
    }

    /// The same ledger as an app without automatic edits and deletions saved it.
    private func earlier(_ ledger: MeetingSyncLedger) throws -> MeetingSyncLedger {
        let data = try JSONEncoder().encode(ledger)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["settled", "uncheckedIDs", "deletionVersions", "removedIDs", "deletedElsewhereVersions", "serverDeletes"] {
            fields.removeValue(forKey: key)
        }
        return try JSONDecoder().decode(MeetingSyncLedger.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @Test func aDownloadIsNotAnEdit() throws {
        #expect(try phone.meeting.title == "Weekly sync")
        #expect(try phone.ledger.hasEdits(phone.export()) == false)
        #expect(try mac.ledger.hasEdits(mac.export()) == false)
        for _ in 0..<3 {
            try phone.send(server)
            try mac.receive(server)
            try mac.send(server)
            try phone.receive(server)
        }
        #expect(server.uploads == 1)
    }

    @Test func anEditReachesTheOtherDeviceOnceAndTasksStayYours() throws {
        try phone.meeting.rename(to: "Launch planning")
        #expect(try phone.ledger.hasEdits(phone.export()) == true)
        for _ in 0..<3 {
            try phone.send(server)
            try mac.receive(server)
            try mac.send(server)
            try phone.receive(server)
        }
        #expect(server.uploads == 2)
        #expect(try mac.meeting.title == "Launch planning")
        // The phone can't know whose tasks these are, so it must not say they're somebody else's.
        #expect(try mac.meeting.actionItems == [ActionItem(text: "Send the plan", isOwner: true, disposition: .actionable)])
        #expect(server.stored?.meeting.actionItems.first?.isOwner == true)
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [true, false])
    }

    @Test func correctingWhoSpokeStillTakesTheTaskAway() throws {
        let line = try #require(try mac.meeting.visibleTranscript.first)
        line.assignSpeaker("Robin")
        try mac.send(server)
        #expect(server.stored?.meeting.actionItems.first?.isOwner == false)
        #expect(server.stored?.meeting.segments.first?.isOwner == false)
        try phone.receive(server)
        #expect(try phone.meeting.visibleTranscript.first?.displayLabel == "Robin")
        try phone.send(server)
        #expect(server.uploads == 2)
    }

    @Test func correctingWhoSpokeOnADownloadTakesTheTaskAway() throws {
        try #require(try phone.meeting.visibleTranscript.first).assignSpeaker("Robin")
        try phone.send(server)
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [false, false])
        #expect(server.stored?.meeting.actionItems == [ActionItem(text: "Send the plan", isOwner: false, disposition: .followUp)])
        try mac.receive(server)
        #expect(try mac.meeting.actionItems.first?.isOwner == false)
        try mac.send(server)
        #expect(server.uploads == 2)
    }

    @Test func correctingAnotherLineOnADownloadKeepsTheTask() throws {
        try #require(try phone.meeting.visibleTranscript.last).assignSpeaker("Robin")
        try phone.send(server)
        #expect(server.stored?.meeting.segments.map(\.displayLabel) == ["Casey", "Robin"])
        #expect(server.stored?.meeting.actionItems.first?.disposition == .actionable)
    }

    @Test func aDownloadByAnEarlierAppKeepsTasksYours() throws {
        phone.ledger = try earlier(phone.ledger)
        #expect(try phone.ledger.hasEdits(phone.export()) == false)
        try phone.meeting.rename(to: "Launch planning")
        try phone.send(server)
        #expect(server.stored?.meeting.title == "Launch planning")
        #expect(server.stored?.meeting.actionItems == [ActionItem(text: "Send the plan", isOwner: true, disposition: .actionable)])

        // A correction there still counts.
        phone.ledger = try earlier(phone.ledger)
        try #require(try phone.meeting.visibleTranscript.first).assignSpeaker("Robin")
        try phone.send(server)
        #expect(server.stored?.meeting.actionItems.first?.isOwner == false)
    }

    @Test func aVoiceThatIsNoLongerYoursStaysThatWay() throws {
        mac.owners = []
        try mac.meeting.rename(to: "Launch planning")
        try mac.send(server)
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [false, false])
        #expect(server.stored?.meeting.actionItems.first?.isOwner == false)
        // Making it yours again counts too.
        mac.owners = ["Casey"]
        try mac.meeting.rename(to: "Launch review")
        try mac.send(server)
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [true, false])
    }

    @Test func anEditElsewhereDoesNotUndoAVoiceThatIsNoLongerYours() throws {
        mac.owners = []
        try mac.meeting.rename(to: "Launch planning")
        for notes in ["Typed on the phone", "Typed on the phone again"] {
            try phone.meeting.roughNotes = notes
            try phone.send(server)
            try mac.receive(server)
        }
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [true, false])
        try mac.send(server)
        #expect(server.stored?.meeting.title == "Launch planning")
        #expect(server.stored?.meeting.roughNotes == "Typed on the phone again")
        #expect(server.stored?.meeting.segments.map(\.isOwner) == [false, false])
        #expect(server.stored?.meeting.actionItems.first?.isOwner == false)
    }

    @Test func aRejectedEditWaitsForThePerson() throws {
        phone.ledger.check(id)
        #expect(phone.ledger.unchecked == [id])
        phone.ledger.reject(id)
        phone.ledger.check(id)
        #expect(phone.ledger.unchecked.isEmpty)
        // Uploading it by hand worked.
        try phone.ledger.accepted(id, version: 2, content: phone.export())
        phone.ledger.check(id)
        #expect(phone.ledger.unchecked == [id])
    }

    @Test func separateEditsOnBothDevicesConverge() throws {
        try mac.meeting.roughNotes = "Typed on the Mac"
        try phone.meeting.rename(to: "Named on the phone")
        try phone.send(server)
        try mac.receive(server)
        #expect(mac.ledger.unchecked == [id])
        #expect(try mac.ledger.hasEdits(mac.export()) == true)
        try mac.send(server)
        try phone.receive(server)
        try phone.send(server)
        for device in [mac, phone] {
            #expect(try device.meeting.title == "Named on the phone")
            #expect(try device.meeting.roughNotes == "Typed on the Mac")
        }
        #expect(server.uploads == 3)
    }

    @Test func onlyAnUnchangedCopyGoesWithoutAsking() throws {
        let gone = 2
        #expect(try phone.ledger.effect(ofDeletionAt: gone, on: phone.export()) == .remove)
        // Already restored with a later version.
        #expect(try phone.ledger.effect(ofDeletionAt: 1, on: phone.export()) == .none)
        try phone.meeting.roughNotes = "Never sent"
        #expect(try phone.ledger.effect(ofDeletionAt: gone, on: phone.export()) == .ask)
        // No record of sharing it, such as after reconnecting.
        #expect(try MeetingSyncLedger(enabledSince: .now).effect(ofDeletionAt: gone, on: mac.export()) == .ask)
        // The version is known, but not what was in it.
        var older = MeetingSyncLedger(enabledSince: .now)
        older.accepted(id, version: 1)
        #expect(try older.effect(ofDeletionAt: gone, on: mac.export()) == .ask)
        mac.ledger.conflict(id)
        #expect(try mac.ledger.effect(ofDeletionAt: gone, on: mac.export()) == .ask)
    }

    @Test func aKeptMeetingWaitsForThePersonAndCanReturn() throws {
        phone.ledger.check(id)
        phone.ledger.keepDespiteDeletion(id, version: 2)
        #expect(phone.ledger.unchecked.isEmpty)
        #expect(!phone.ledger.sendsEdits(id))
        #expect(!phone.ledger.canEnqueue(id))
        #expect(!phone.ledger.deletesEverywhere(id))
        // Deleting it here needs nothing from the server. A later restore is a new arrival.
        var deleted = phone.ledger
        deleted.deletedHere(id)
        #expect(deleted.deletions.isEmpty)
        #expect(deleted.canDownload(id))
        try phone.ledger.accepted(id, version: 3, content: phone.export())
        #expect(phone.ledger.deletedElsewhere.isEmpty)
    }

    @Test func deletingHereQueuesOnlyWhatTheServerCanHave() throws {
        var ledger = mac.ledger
        #expect(ledger.deletesEverywhere(id))
        ledger.deletedHere(id)
        #expect(ledger.deletions == [id: 1])
        #expect(ledger.versions.isEmpty)
        #expect(!ledger.canDownload(id))
        ledger = try JSONDecoder().decode(MeetingSyncLedger.self, from: JSONEncoder().encode(ledger))
        #expect(ledger.deletions == [id: 1])

        // The server refused because of a newer edit, so the meeting comes back.
        var refused = ledger
        refused.forget(id)
        #expect(refused.canDownload(id))

        // Turning sync off keeps the deletion on this device.
        ledger.enable(at: nil)
        #expect(ledger.deletions.isEmpty)
        #expect(!ledger.canDownload(id))
        ledger.enable(at: .now)
        #expect(!ledger.canDownload(id))

        // An older server can't tell the other devices.
        var older = mac.ledger
        older.serverDeletes = false
        #expect(!older.deletesEverywhere(id))
        older.deletedHere(id)
        #expect(older.deletions.isEmpty)
        #expect(!older.canDownload(id))
    }

    @Test func deletingDuringAnUploadDeletesTheNewVersion() {
        var ledger = mac.ledger
        let before = ledger.deletedDuringUpload(id, version: 2)
        #expect(!before)
        ledger.deletedHere(id)
        let after = ledger.deletedDuringUpload(id, version: 2)
        #expect(after)
        #expect(ledger.deletions == [id: 2])
    }

    @Test func aLedgerFromAnEarlierAppChecksEverythingAndRevivesNothing() throws {
        var older = try earlier(mac.ledger)
        #expect(older.unchecked == [id])
        // That app deleted meetings without telling the server.
        #expect(!older.canDownload(id))
        #expect(older.canDownload(UUID()))
        older.checked(id)
        #expect(older.unchecked.isEmpty)
        older.enable(at: .now)
        #expect(older.unchecked == [id])
    }

    @Test func earlierMeetingsQueueOnlyWhenChosen() {
        let earlier = UUID()
        var ledger = mac.ledger
        #expect(ledger.canEnqueue(earlier))
        ledger.enqueue([earlier, earlier, id])
        #expect(ledger.pending == [earlier])
        // The server may have it even though the answer never arrived.
        ledger.deletedHere(earlier)
        #expect(ledger.deletions == [earlier: 1])
    }
}
