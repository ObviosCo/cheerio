import Foundation
import Testing

@testable import CheerioKit

@Suite struct SharedPeopleTests {
    private func speaker(_ name: String, isMe: Bool = false, voice: UUID? = nil) -> EnrolledSpeaker {
        let speaker = EnrolledSpeaker(name: name, audioPath: voice.map(TeamSample.path) ?? "Speakers/\(UUID()).caf", duration: 30)
        speaker.isMe = isMe
        return speaker
    }

    private func person(_ name: String, mine: Bool = false, voice: UUID? = nil) -> SharedPerson {
        SharedPerson(id: UUID(), name: name, version: 1, mine: mine, voiceId: voice)
    }

    @Test func renamingYourselfKeepsYourPastLinesYours() {
        let me = speaker("Casey", isMe: true)
        let shared = person("Casey Example", mine: true)
        me.serverPersonID = shared.id
        SharedPeople.apply(people: [shared], guests: [], to: [me])
        #expect(me.name == "Casey Example")

        let old = TranscriptSegment(channel: .me, text: "Example", startTime: 0, endTime: 1)
        old.speakerLabel = "Casey"
        #expect(Meeting.isOwnerAttributed(old, ownerNames: Set(me.allNames)))
        let meeting = Meeting(title: "Example")
        meeting.participantNames = ["Casey"]
        #expect(meeting.participants(from: [me], limit: 4).chosen.map(\.name) == ["Casey Example"])
    }

    @Test func aTeammateNeverTakesYourNameOrOneYouUsed() {
        let me = speaker("Casey", isMe: true)
        me.rename(to: "Casey Example")
        let first = UUID()
        let second = UUID()
        let teammates = [speaker("One (team)", voice: first), speaker("Two (team)", voice: second)]
        let people = [person("casey", voice: first), person("Casey Example", voice: second)]
        // Twice, because labels must not change on every refresh.
        for _ in 0..<2 {
            SharedPeople.apply(people: people, guests: [], to: [me] + teammates)
            #expect(me.name == "Casey Example")
            #expect(teammates.map(\.name) == ["casey (team)", "Casey Example (team)"])
        }
        #expect(Set(me.allNames).isDisjoint(with: teammates.flatMap(\.allNames)))
    }

    @Test func namesThatMeanAChannelOrAnUnknownVoiceGetASuffix() {
        for name in ["Me", "them", "Room", "Speaker 2", "Owner", "User", "I", "[Owner]"] {
            #expect(SharedPeople.label(name, for: nil, isMe: false, among: []) == "\(name) (team)")
        }
        #expect(SharedPeople.label("Casey", for: nil, isMe: false, among: [], ownNames: ["Casey"]) == "Casey (team)")
        #expect(SharedPeople.label("Casey", for: nil, isMe: true, among: [], ownNames: ["Casey"]) == "Casey")
    }

    @Test func aLabelledNameStillDecidesWhoOwnsAnActionItem() {
        let owners: Set<String> = ["Casey (me)"]
        for owner in ["Casey (me)", "[Casey (me)]", "Casey (me):"] {
            let draft = ActionItemDraft(task: "Send the notes", owner: owner, disposition: .actionable)
            #expect(ActionItem.resolved(from: [draft], ownerNames: owners).map(\.disposition) == [.actionable])
        }
        let guest = ActionItemDraft(task: "Send the notes", owner: "[Owner] (team)", disposition: .actionable)
        let items = ActionItem.resolved(from: [guest], ownerNames: owners)
        #expect(items.map(\.disposition) == [.followUp])
        #expect(items.map(\.owner) == ["Owner] (team)"])
    }

    @Test func anEnrollmentMadeLaterStaysDistinctFromAServerVoice() {
        let teammate = speaker("Casey", voice: UUID())
        #expect(SharedPeople.localName("Casey", isMe: true, among: [teammate]) == "Casey (me)")
        // Someone else already has the next label too.
        let guest = speaker("Casey (me)")
        #expect(SharedPeople.localName("Casey", isMe: true, among: [teammate, guest]) == "Casey (me 2)")
        // Unless it is the voice being replaced as you.
        let me = speaker("Casey (me)", isMe: true)
        #expect(SharedPeople.localName("Casey", isMe: true, among: [teammate, me]) == "Casey (me)")
        // Two local samples of one person may share a name, as before.
        #expect(SharedPeople.localName("Casey", isMe: false, among: [speaker("Casey")]) == "Casey")
    }

    @Test func onlyTheDownloadedRecordingLinksByItself() {
        let voice = UUID()
        let downloaded = speaker("Robin (team)", voice: voice)
        let sameName = speaker("Robin")
        let shared = person("Robin Example", voice: voice)
        let guest = SharedGuest(id: UUID(), name: "Robin", version: 1)
        SharedPeople.apply(people: [shared], guests: [guest], to: [downloaded, sameName])
        #expect(downloaded.serverPersonID == shared.id)
        #expect(downloaded.name == "Robin Example")
        #expect(!sameName.isLinkedToServer)
        #expect(sameName.name == "Robin")
    }

    @Test func aGuestWhoSignsInKeepsTheirLinkUnderTheirOwnName() {
        let shared = person("Alex Example")
        let guest = SharedGuest(id: UUID(), name: "Alex Example", version: 4, personId: shared.id)
        let client = speaker("Alex")
        client.serverGuestID = guest.id
        SharedPeople.apply(people: [shared], guests: [guest], to: [client])
        #expect(client.serverPersonID == shared.id)
        #expect(client.serverGuestID == nil)
        #expect(client.name == "Alex Example")
    }

    @Test func removalOnTheServerKeepsTheLocalVoice() {
        let client = speaker("Alex")
        client.serverGuestID = UUID()
        let me = speaker("Casey", isMe: true)
        me.serverPersonID = UUID()
        SharedPeople.apply(people: [], guests: [], to: [client, me])
        #expect(!client.isLinkedToServer && !me.isLinkedToServer)
        #expect(client.name == "Alex" && me.name == "Casey")
    }

    @Test func aReplacedRecordingKeepsThePersonAndTheirEarlierNames() {
        let kept = speaker("Robin", voice: UUID())
        let replaced = speaker("Alex", voice: UUID())
        replaced.serverPersonID = UUID()
        replaced.rename(to: "Alex Example")
        let withdrawn = speaker("Gone", voice: UUID())
        let me = speaker("Casey", isMe: true, voice: UUID())
        let local = speaker("Local")
        let keep = Set([TeamSample.id(for: kept.audioPath)].compactMap(\.self))
        let removed = SharedPeople.releaseSamples(keeping: keep, from: [kept, replaced, withdrawn, me, local])
        #expect(removed.map(\.name) == ["Gone"])
        #expect(kept.hasSample && local.hasSample)
        #expect(!replaced.hasSample && !me.hasSample)
        #expect(replaced.allNames == ["Alex Example", "Alex"])
    }

    @Test func peopleWithTheSameNameStayDistinctAndStable() {
        let first = SharedGuest(id: UUID(), name: "Alex", version: 1)
        let second = SharedGuest(id: UUID(), name: "alex", version: 1)
        let both = SharedPeople.names(people: [], guests: [first, second])
        #expect(both[first.id] == "Alex (\(first.id.uuidString.prefix(4)))")
        #expect(both[second.id] == "alex (\(second.id.uuidString.prefix(4)))")
        #expect(both == SharedPeople.names(people: [], guests: [second, first]))
        #expect(SharedPeople.names(people: [], guests: [first])[first.id] == "Alex")
    }

    @Test func aReplacementVoiceTakesOverYourNamesOnlyForTheSameAccount() {
        let account = UUID()
        let old = speaker("Casey", isMe: true)
        old.serverPersonID = account
        old.rename(to: "Casey Example")
        old.stopBeingMe()
        let new = speaker("C. Example", isMe: true)

        #expect(SharedPeople.adopt(UUID(), for: new, among: [old, new]).isEmpty)
        #expect(new.allNames == ["C. Example"])

        #expect(SharedPeople.adopt(account, for: new, among: [old, new]).isEmpty)
        #expect(new.serverPersonID == account)
        #expect(Set(new.allNames) == ["C. Example", "Casey Example", "Casey"])
        #expect(old.allNames == ["Casey Example (earlier recording)"])
    }

    @Test func anIdentityWithoutARecordingIsReplacedCompletely() {
        let account = UUID()
        let old = speaker("Casey", isMe: true)
        old.duration = 0
        old.serverPersonID = account
        old.stopBeingMe()
        let new = speaker("Casey", isMe: true)
        #expect(SharedPeople.releaseSamples(keeping: [], from: [old, new]).isEmpty)
        #expect(SharedPeople.adopt(account, for: new, among: [old, new]).count == 1)
    }

    @Test func anotherAccountIsNeverThisDevicesOwner() {
        let teammate = person("Robin")
        let account = person("Casey", mine: true)
        let me = speaker("Someone", isMe: true)
        me.serverPersonID = teammate.id
        let other = speaker("Else")
        other.serverPersonID = account.id
        SharedPeople.apply(people: [teammate, account], guests: [], to: [me, other])
        #expect(me.name == "Someone" && !me.isLinkedToServer)
        #expect(other.name == "Else" && !other.isLinkedToServer)
    }

    @Test func sharedNamesFollowTheServersLimits() {
        #expect(SharedPeople.validName("  Casey \n") == "Casey")
        for invalid in ["", "  ", "Two\nlines", "Two\u{2028}lines", String(repeating: "é", count: 257)] {
            #expect(SharedPeople.validName(invalid) == nil)
        }
    }

    /// Servers reject unknown fields, so older ones must not see the version.
    @Test func onlyServersWithPeopleReceiveAPersonVersion() throws {
        let pcm = Data(count: 5 * 32_000)
        let old = try JSONSerialization.jsonObject(with: ServerConnection.voiceBody(name: "Casey", pcm: pcm, personVersion: nil))
        #expect(Set(try #require(old as? [String: Any]).keys) == ["consent", "name", "pcm"])
        let new = try JSONSerialization.jsonObject(with: ServerConnection.voiceBody(name: "Casey", pcm: pcm, personVersion: 3))
        #expect(try #require(new as? [String: Any])["personVersion"] as? Int == 3)
    }

    @Test func readsTheServersPeopleAndGuests() throws {
        let id = UUID()
        let person = try JSONDecoder().decode(
            SharedPerson.self,
            from: Data(#"{"id":"\#(id.uuidString)","name":"Casey","version":2,"updatedAt":"2026-01-01T00:00:00Z","mine":true}"#.utf8))
        #expect(person == SharedPerson(id: id, name: "Casey", version: 2, mine: true))
        let guest = try JSONDecoder().decode(
            SharedGuest.self,
            from: Data(#"{"id":"\#(id.uuidString)","name":"Alex","version":1,"updatedAt":"2026-01-01T00:00:00Z"}"#.utf8))
        #expect(guest == SharedGuest(id: id, name: "Alex", version: 1))
    }
}
