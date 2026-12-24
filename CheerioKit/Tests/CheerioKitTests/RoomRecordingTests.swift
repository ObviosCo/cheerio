import AVFoundation
import Foundation
import SwiftData
import Testing

@testable import CheerioKit

@Suite struct RoomRecordingTests {
    @Test func refusesDamagedFormatWithoutOverwritingIt() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var foreign = RoomFile.header(frames: 0)
        foreign[24] ^= 1
        try foreign.write(to: url)
        #expect(throws: CocoaError.self) { try RoomAudioWriter.recover(url) }
        #expect(try Data(contentsOf: url) == foreign)
    }

    @Test func changesInputRateAcrossPauseAndPreservesSavedClock() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var prior = 0
        for rate in [48_000.0, 44_100.0, 16_000.0, 24_000.0, 8_000.0] {
            let writer = RoomAudioWriter(
                url: url, create: prior == 0, progress: { _ in },
                failure: { _ in
                    Issue.record("Could not save synthetic buffers")
                })
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            for _ in 0..<10 {
                let frames = AVAudioFrameCount(rate / 10)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
                buffer.frameLength = frames
                for channel in 0..<2 {
                    buffer.floatChannelData?[channel].initialize(repeating: 0, count: Int(frames))
                }
                guard let copy = buffer.detachedCopy() else { throw CocoaError(.fileReadUnknown) }
                writer.submit(copy)
            }
            let count = try await writer.finish()
            #expect(count - prior == RoomRecording.sampleRate)
            #expect(try RoomAudioWriter.recover(url) == count)
            let file = try AVAudioFile(forReading: url)
            #expect(file.length == Int64(count))
            prior = count
        }
    }

    @Test @MainActor func restartableCompletionAndPrivateExport() async throws {
        let store = try ModelContainer(for: Meeting.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let meeting = Meeting(title: "Synthetic", calendarEventID: "local-calendar")
        meeting.uuid = UUID()
        meeting.audioDirectory = "Meetings/private-audio"
        meeting.endedAt = meeting.startedAt.addingTimeInterval(10)
        meeting.segments = [TranscriptSegment(channel: .me, text: "Test", startTime: 0, endTime: 2)]
        meeting.pendingProcessingPlan = ProcessingPlan()
        var room = RoomRecording()
        room.record(.input, route: "Private route", rate: 48_000)
        room.stage = .complete
        room.frames = 32_000
        meeting.room = room
        context.insert(meeting)
        try context.save()

        func complete(permitted: Bool) async throws -> Bool {
            try await RoomProcessing.run(
                meeting, in: context, permitted: { permitted }, status: { _ in },
                label: { Issue.record("Already past speaker labeling") })
        }
        let deferred = try await complete(permitted: false)
        #expect(!deferred)
        #expect(!meeting.isSyncEligible)
        let eligible = try await complete(permitted: true)
        #expect(eligible)
        #expect(meeting.isSyncEligible)
        let duplicate = try await complete(permitted: true)
        #expect(!duplicate)
        let snapshot = try #require(meeting.readOnlyExport(ownerNames: []))
        let body = String(decoding: try MeetingExport.makeJSONEncoder().encode(snapshot), as: UTF8.self)
        for privateField in ["roomJournal", "private-audio", "Private route", "local-calendar"] {
            #expect(!body.contains(privateField))
        }
        let other = try ModelContainer(for: Meeting.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        _ = try snapshot.importIfAbsent(in: other.mainContext)
        let imported = try #require(other.mainContext.fetch(FetchDescriptor<Meeting>()).first)
        #expect(imported.audioDirectory == nil)
        #expect(imported.export(ownerNames: []).segments == snapshot.segments)
    }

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
