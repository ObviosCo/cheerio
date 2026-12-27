import Foundation
import Testing

@testable import CheerioKit

@Suite struct TeamVoiceTests {
    private let print = Voiceprint(model: "test-1", values: [0.5, -1, 0.25])

    private func fields(_ body: VoiceprintBody) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
    }

    /// The server refuses unknown fields, and a consent nobody gave.
    @Test func eachRequestSaysOnlyWhatItMeans() throws {
        let share = try fields(VoiceprintBody(print, consent: true, personVersion: 3))
        #expect(Set(share.keys) == ["model", "vector", "consent", "personVersion"])
        #expect(share["personVersion"] as? Int == 3)

        let guest = try fields(VoiceprintBody(print, guestAgreed: true, version: 2))
        #expect(Set(guest.keys) == ["model", "vector", "guestAgreed", "version"])

        let id = UUID()
        let conversion = try fields(VoiceprintBody(print, replaces: id))
        #expect(Set(conversion.keys) == ["model", "vector", "replaces"])
        #expect(conversion["replaces"] as? String == id.uuidString)
    }

    @Test func readsRecordingsAndVoiceprintsFromTheServer() throws {
        // 0.5, -1 and 0.25 as little-endian 32-bit floats.
        let vector = Data([0, 0, 0, 0x3F, 0, 0, 0x80, 0xBF, 0, 0, 0x80, 0x3E])
        #expect(print.vector == vector)
        let encoded = vector.base64EncodedString()
        let id = UUID()
        let shared = try JSONDecoder().decode(
            TeamVoice.self,
            from: Data(#"{"id":"\#(id)","name":"Ana","mine":true,"model":"test-1","vector":"\#(encoded)"}"#.utf8))
        #expect(shared == TeamVoice(id: id, name: "Ana", mine: true, voiceprint: print))

        let recording = try JSONDecoder().decode(
            TeamVoice.self,
            from: Data(#"{"id":"\#(id)","name":"Ana","updatedAt":"2026-01-01T00:00:00Z","duration":30,"mine":false}"#.utf8))
        #expect(recording == TeamVoice(id: id, name: "Ana", mine: false))
    }

    @Test func refusesNumbersThatCannotBeCompared() {
        #expect(Voiceprint(model: "test-1", vector: Data()) == nil)
        #expect(Voiceprint(model: "test-1", vector: Data([0, 0, 0])) == nil)
        #expect(Voiceprint(model: "test-1", vector: Data(count: 8)) == nil)
        // Infinity.
        #expect(Voiceprint(model: "test-1", vector: Data([0, 0, 0x80, 0x7F])) == nil)
    }

    @Test func aVoiceConvertedBetweenTheTwoRequestsAppearsOnce() {
        let id = UUID()
        let other = TeamVoice(id: UUID(), name: "Ben", mine: false)
        let converted = TeamVoice(id: id, name: "Ana", mine: true, voiceprint: print)
        let merged = TeamVoice.merged(recordings: [other, TeamVoice(id: id, name: "Ana", mine: true)], voiceprints: [converted])
        #expect(merged == [converted, other])
    }

    @Test func aVoiceprintReplacesTheDownloadedRecording() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let converted = UUID()
        let waiting = UUID()
        for id in [converted, waiting] { try Data([1]).write(to: folder.appending(path: "\(id).caf")) }
        let file = folder.appending(path: "\(converted).voiceprint")
        try TeamSample.save(print, to: file)
        #expect(TeamSample.voiceprint(at: file) == print)
        #expect(TeamSample.voiceprint(at: folder.appending(path: "\(waiting).caf")) == nil)

        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [converted, waiting])
        #expect(Set(try manager.contentsOfDirectory(atPath: folder.path)) == ["\(converted).voiceprint", "\(waiting).caf"])
        // Withdrawing removes the voiceprint too.
        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [])
        #expect(try manager.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func keepsOnlySharedVoicesThatSomeoneHereUses() {
        let (used, waiting, removed, orphan, withdrawn) = (UUID(), UUID(), UUID(), UUID(), UUID())
        let speakers = [
            EnrolledSpeaker(name: "Used", audioPath: TeamSample.path(used), duration: 30),
            EnrolledSpeaker(name: "Waiting", audioPath: TeamSample.directory + "\(waiting).caf", duration: 30),
            EnrolledSpeaker(name: "Removed", audioPath: TeamSample.path(removed), duration: 0),
            EnrolledSpeaker(name: "Withdrawn", audioPath: TeamSample.path(withdrawn), duration: 30),
            EnrolledSpeaker(name: "Local", audioPath: "Speakers/\(UUID()).caf", duration: 30),
        ]
        #expect(TeamSample.inUse([used, waiting, removed, orphan], by: speakers) == [used, waiting])
    }

    @Test func recognizesBothKindsOfFile() {
        let id = UUID()
        #expect(TeamSample.id(for: TeamSample.path(id)) == id && !TeamSample.isRecording(TeamSample.path(id)))
        let old = TeamSample.directory + "\(id).caf"
        #expect(TeamSample.id(for: old) == id && TeamSample.isRecording(old))
        #expect(!TeamSample.isRecording("Speakers/\(id).caf"))
    }

    @Test func readsSamplesAsTheyWereEncoded() {
        #expect(TeamSample.samples(Data([0, 0, 0, 0x40, 0, 0x80])) == [0, 0.5, -1])
        #expect(TeamSample.samples(Data()).isEmpty)
    }
}
