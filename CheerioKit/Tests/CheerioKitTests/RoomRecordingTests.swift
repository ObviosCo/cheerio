import AVFoundation
import Foundation
import SwiftData
import Testing

@testable import CheerioKit

@Suite struct RoomRecordingTests {
    @Test func recoversStaleSizesAndPartialLastSample() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var first = try RoomFile(url: url, create: true)
        try first.append(Data(repeating: 0, count: 32_000))
        try first.close()
        let unsealed = try FileHandle(forWritingTo: url)
        try unsealed.seekToEnd()
        try unsealed.write(contentsOf: Data(repeating: 0, count: 16_001))
        try unsealed.close()
        #expect(try RoomAudioWriter.recover(url) == 24_000)
        #expect(try RoomAudioWriter.recover(url) == 24_000)
        var resumed = try RoomFile(url: url, create: false)
        try resumed.append(Data(repeating: 0, count: 16_000))
        try resumed.close()
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == 32_000)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
    }

    @Test func failedWriteDoesNotReportRecording() async {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "room.wav")
        let writer = RoomAudioWriter(
            url: url, create: true, progress: { _ in Issue.record("No audio was saved") },
            failure: { reason in #expect(reason == .storage) })
        await #expect(throws: RoomAudioWriter.Failure.storage) { try await writer.finish() }
    }

    @Test @MainActor func roomSpeechNeverInheritsMicOwnershipAndRecoveryIsManual() throws {
        let store = try ModelContainer(for: Meeting.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let meeting = Meeting(title: "Fixture")
        meeting.uuid = UUID()
        var room = RoomRecording()
        room.frames = 32_000
        room.record(.paused)
        room.record(.recovered)
        meeting.room = room
        meeting.endedAt = meeting.startedAt.addingTimeInterval(80)
        let line = TranscriptSegment(channel: .me, text: "Hello", startTime: 0, endTime: 1)
        meeting.segments = [line]
        context.insert(meeting)
        try context.save()
        #expect(meeting.recordedDuration == 2)
        #expect(meeting.room?.points.last?.seconds == 2)
        #expect(meeting.export(ownerNames: []).segments.first?.displayLabel == "Room")
        #expect(!Meeting.isOwnerAttributed(line, ownerNames: []))
        line.speakerLabel = "Speaker 1"
        #expect(meeting.export(ownerNames: []).segments.first?.isOwner == false)
        var ledger = MeetingSyncLedger()
        ledger.enable(at: .distantPast)
        ledger.finished(meeting)
        #expect(ledger.pending.isEmpty)
        #expect(meeting.isSyncEligible)
    }

    @Test func phoneRegistrationMustBeExplicitAndDistinct() throws {
        func config(_ phone: String?) throws -> ServerConfiguration {
            var fields = [
                "issuer": "https://login.example", "authorizationEndpoint": "https://login.example/authorize",
                "tokenEndpoint": "https://login.example/token", "resource": "https://team.example/cheerio/api",
                "clientId": "mac", "scope": "openid offline_access cheerio:sync",
            ]
            fields["iphoneClientId"] = phone
            return try JSONDecoder().decode(ServerConfiguration.self, from: JSONEncoder().encode(fields))
        }
        for id: String? in [nil, "", "mac", "bad client"] {
            #expect(throws: SyncError.phoneRegistration) { try config(id).forPhone() }
        }
        let both = try config("phone")
        #expect(both.clientId == "mac")
        #expect(try both.forPhone().clientId == "phone")
    }
}
