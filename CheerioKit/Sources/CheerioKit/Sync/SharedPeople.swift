import Foundation

/// Someone with an account who shares their name with the team. Only that
/// account can change it.
public struct SharedPerson: Decodable, Sendable, Identifiable, Equatable {
    public let id: UUID
    /// Empty once its owner has withdrawn it.
    public let name: String
    public let version: Int
    public let mine: Bool
    public let voiceId: UUID?

    public init(id: UUID, name: String, version: Int, mine: Bool, voiceId: UUID? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.mine = mine
        self.voiceId = voiceId
    }
}

/// Someone without an account, such as a client. Anyone on the team can change it.
public struct SharedGuest: Decodable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let name: String
    public let version: Int
    public let voiceId: UUID?
    /// Set once this person signed in and took over their own identity.
    public let personId: UUID?

    public init(id: UUID, name: String, version: Int, voiceId: UUID? = nil, personId: UUID? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.voiceId = voiceId
        self.personId = personId
    }
}

public enum SharedPeople {
    /// The server's own limits, checked first so that the message can be specific.
    public static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512,
            !name.unicodeScalars.contains(where: {
                [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            })
        else { return nil }
        return name
    }

    /// Transcripts identify people by name, including which lines are yours, so a
    /// name from the server must never match somebody else on this device. The
    /// first person to have a name here keeps it. The next gets a suffix.
    ///
    /// - Parameter ownNames: other names for the signed-in account, which may
    ///   have no voice on this device yet.
    public static func label(
        _ name: String, for speaker: EnrolledSpeaker?, isMe: Bool, among speakers: [EnrolledSpeaker], ownNames: [String] = []
    ) -> String {
        var taken = ActionItem.ownerFirstPerson.union(["them", "room", "you"])
        for other in speakers where other !== speaker { taken.formUnion(other.allNames.map(key)) }
        if !isMe { taken.formUnion(ownNames.map(key)) }
        func free(_ label: String) -> Bool {
            !taken.contains(key(label)) && !TranscriptSegment.isDiarizerGeneratedLabel(label)
        }
        if free(name) { return name }
        let suffix = isMe ? "me" : "team"
        var label = "\(name) (\(suffix))"
        var number = 2
        while !free(label) {
            label = "\(name) (\(suffix) \(number))"
            number += 1
        }
        return label
    }

    /// What makes two names the same here. Matches how action items find their
    /// owner, so "[Owner]" can't pass for "Owner".
    private static func key(_ name: String) -> String { ActionItem.undecorated(name).lowercased() }

    /// The name to save for a voice recorded on this device. Changes it only if a
    /// voice from the server already has that name here. The new name is unlike any
    /// other voice's, except the one it replaces as you.
    public static func localName(_ name: String, isMe: Bool, among speakers: [EnrolledSpeaker]) -> String {
        let others = speakers.filter { !(isMe && $0.isMe) }
        let used = others.filter { $0.isLinkedToServer || $0.isTeamSample }.flatMap(\.allNames)
        guard used.contains(where: { key($0) == key(name) }) else { return name }
        return label(name, for: nil, isMe: isMe, among: others)
    }

    /// What each shared person is called here before checking this device's own
    /// names. If two of them share a name, both get part of their permanent ID, so
    /// neither can be mistaken for the other and the label never moves between them.
    public static func names(people: [SharedPerson], guests: [SharedGuest]) -> [UUID: String] {
        let everyone =
            people.filter { !$0.mine }.map { ($0.id, $0.name) } + guests.filter { $0.personId == nil }.map { ($0.id, $0.name) }
        let counts = Dictionary(everyone.map { (key($0.1), 1) }, uniquingKeysWith: +)
        var names: [UUID: String] = [:]
        for (id, name) in everyone {
            names[id] = counts[key(name)] == 1 ? name : "\(name) (\(id.uuidString.prefix(4)))"
        }
        for person in people where person.mine { names[person.id] = person.name }
        return names
    }

    /// Records that `speaker` is the signed-in account, and moves over the names of
    /// any earlier voice that was confirmed as the same account. Returns the rows
    /// that have nothing left to keep.
    public static func adopt(_ person: UUID, for speaker: EnrolledSpeaker, among speakers: [EnrolledSpeaker]) -> [EnrolledSpeaker] {
        speaker.unlinkFromServer()
        speaker.serverPersonID = person
        speaker.formerOwnerID = nil
        var finished: [EnrolledSpeaker] = []
        for earlier in speakers where earlier !== speaker && !earlier.isMe && earlier.formerOwnerID == person {
            var names = speaker.formerNames ?? []
            for name in earlier.allNames where name != speaker.name && !names.contains(name) { names.append(name) }
            speaker.formerNames = names
            earlier.formerOwnerID = nil
            if !earlier.hasSample || earlier.isTeamSample {
                finished.append(earlier)
            } else {
                earlier.name = "\(earlier.name) (earlier recording)"
                earlier.formerNames = nil
            }
        }
        return finished
    }

    /// Brings linked voices up to date with the server. Never links by name: the
    /// only automatic links follow the downloaded recording itself, or a guest
    /// who took over their own identity.
    public static func apply(
        people: [SharedPerson], guests: [SharedGuest], to speakers: [EnrolledSpeaker], ownNames: [String] = []
    ) {
        let names = Self.names(people: people, guests: guests)
        let people = Dictionary(people.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let guests = Dictionary(guests.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for speaker in speakers {
            if speaker.serverPersonID == nil, speaker.serverGuestID == nil, let voice = TeamSample.id(for: speaker.audioPath) {
                speaker.serverPersonID = people.values.first { $0.voiceId == voice }?.id
                speaker.serverGuestID = guests.values.first { $0.voiceId == voice }?.id
            }
            if let guest = speaker.serverGuestID, let person = guests[guest]?.personId {
                speaker.serverPersonID = person
                speaker.serverGuestID = nil
            }
            // Withdrawn or removed on the server, or no longer this device's owner.
            if let person = speaker.serverPersonID, people[person]?.mine != speaker.isMe { speaker.serverPersonID = nil }
            if let guest = speaker.serverGuestID, guests[guest] == nil || speaker.isMe { speaker.serverGuestID = nil }

            guard let id = speaker.serverPersonID ?? speaker.serverGuestID, let shared = names[id], !shared.isEmpty else { continue }
            speaker.rename(to: label(shared, for: speaker, isMe: speaker.isMe, among: speakers, ownNames: ownNames))
        }
    }
}

extension SharedPeople {
    /// Clears recordings that the server no longer offers and returns the rows to
    /// delete. You, and anyone still shared, keep a row without a recording: their
    /// earlier names still identify them in past meetings, and a replacement
    /// recording can go to the same person.
    public static func releaseSamples(keeping ids: Set<UUID>, from speakers: [EnrolledSpeaker]) -> [EnrolledSpeaker] {
        speakers.filter { speaker in
            guard let id = TeamSample.id(for: speaker.audioPath), !ids.contains(id) else { return false }
            speaker.duration = 0
            return !speaker.isMe && !speaker.isLinkedToServer && speaker.formerOwnerID == nil
        }
    }
}

extension EnrolledSpeaker {
    /// False for someone whose downloaded recording was withdrawn or replaced.
    public var hasSample: Bool { duration > 0 }

    public var isLinkedToServer: Bool { serverPersonID != nil || serverGuestID != nil }

    /// Keeps the old name, so past lines and rosters still mean this person.
    func rename(to newName: String) {
        guard newName != name else { return }
        let former = allNames.filter { $0 != newName }
        name = newName
        formerNames = former
    }

    /// Another voice is about to be marked as you instead.
    public func stopBeingMe() {
        formerOwnerID = serverPersonID ?? formerOwnerID
        isMe = false
        unlinkFromServer()
    }

    public func unlinkFromServer() {
        serverPersonID = nil
        serverGuestID = nil
    }
}

extension ServerConnection {
    /// Asks every time, because the operator can upgrade the server after sign-in.
    public func supportsPeople() async throws -> Bool {
        try await ServerHTTP.discover(config.resource).people == true
    }

    public func people() async throws -> [SharedPerson] {
        struct Roster: Decodable { let people: [SharedPerson] }
        let roster: Roster = try await json(dataRequest("people"))
        return roster.people
    }

    /// Nil if this account has never shared an identity.
    public func me() async throws -> SharedPerson? {
        do {
            let person: SharedPerson = try await json(dataRequest("people/me"))
            guard person.mine else { throw SyncError.invalidResponse }
            return person
        } catch SyncError.notFound {
            return nil
        }
    }

    private struct NameChange: Encodable {
        let name: String
        let version: Int
    }

    public func shareMe(name: String, version: Int) async throws -> SharedPerson {
        let body = try JSONEncoder().encode(NameChange(name: name, version: version))
        let person: SharedPerson = try await json(dataRequest("people/me", method: "PUT", body: body))
        guard person.mine, person.name == name else { throw SyncError.invalidResponse }
        return person
    }

    /// Stops sharing this account's name and voice.
    public func withdrawMe() async throws { try await remove("people/me") }

    public func guests() async throws -> [SharedGuest] {
        struct Roster: Decodable { let guests: [SharedGuest] }
        let roster: Roster = try await json(dataRequest("guests"))
        return roster.guests
    }

    public func putGuest(_ id: UUID, name: String, version: Int) async throws -> SharedGuest {
        let body = try JSONEncoder().encode(NameChange(name: name, version: version))
        return try await json(dataRequest("guests/" + id.uuidString, method: "PUT", body: body))
    }

    /// Call only after the person sharing confirmed that the guest agreed.
    public func shareVoice(of guest: SharedGuest, pcm: Data) async throws -> SharedGuest {
        struct Enrollment: Encodable {
            let guestAgreed = true
            let version: Int
            let pcm: Data
        }
        try TeamSample.validate(pcm)
        let body = try JSONEncoder().encode(Enrollment(version: guest.version, pcm: pcm))
        return try await json(dataRequest("guests/" + guest.id.uuidString + "/voice", method: "PUT", body: body))
    }

    public func removeVoice(of guest: SharedGuest) async throws { try await remove("guests/" + guest.id.uuidString + "/voice") }

    public func removeGuest(_ guest: SharedGuest) async throws { try await remove("guests/" + guest.id.uuidString) }

    public func claim(_ guest: SharedGuest) async throws {
        struct Claim: Encodable { let version: Int }
        let body = try JSONEncoder().encode(Claim(version: guest.version))
        _ = try await ServerHTTP.send(
            dataRequest("guests/" + guest.id.uuidString + "/claim", method: "POST", body: body), for: .data, maximum: 0)
    }

    private func remove(_ path: String) async throws {
        _ = try await ServerHTTP.send(dataRequest(path, method: "DELETE"), for: .data, maximum: 0)
    }
}
