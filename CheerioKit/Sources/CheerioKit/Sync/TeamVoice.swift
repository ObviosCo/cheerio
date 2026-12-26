import Foundation

/// A voice that somebody shared with the team.
public struct TeamVoice: Decodable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let name: String
    public let mine: Bool
    /// Nil if an earlier version of Cheerio shared a recording that nobody has
    /// converted yet.
    public let voiceprint: Voiceprint?

    public init(id: UUID, name: String, mine: Bool, voiceprint: Voiceprint? = nil) {
        self.id = id
        self.name = name
        self.mine = mine
        self.voiceprint = voiceprint
    }

    private enum CodingKeys: CodingKey { case id, name, mine, model, vector }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        mine = try values.decode(Bool.self, forKey: .mine)
        guard let model = try values.decodeIfPresent(String.self, forKey: .model) else {
            voiceprint = nil
            return
        }
        guard let print = Voiceprint(model: model, vector: try values.decode(Data.self, forKey: .vector)) else {
            throw SyncError.invalidResponse
        }
        voiceprint = print
    }

    /// One entry per voice. One that was converted between the two requests is in both
    /// lists, and its voiceprint is the newer.
    public static func merged(recordings: [TeamVoice], voiceprints: [TeamVoice]) -> [TeamVoice] {
        let converted = Set(voiceprints.map(\.id))
        return (voiceprints + recordings.filter { !converted.contains($0.id) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension Voiceprint {
    /// The numbers as the server stores them: little-endian 32-bit floats.
    var vector: Data {
        values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
    }

    /// Nil if the bytes aren't usable numbers.
    init?(model: String, vector: Data) {
        guard !vector.isEmpty, vector.count.isMultiple(of: 4) else { return nil }
        let values = vector.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
            }
        }
        guard values.allSatisfy(\.isFinite), values.contains(where: { $0 != 0 }) else { return nil }
        self.init(model: model, values: values)
    }
}

/// What the server accepts. It refuses unknown fields and a consent sent along with a
/// conversion, so each request holds only what it needs.
struct VoiceprintBody: Encodable {
    let model: String
    let vector: Data
    var consent: Bool?
    var personVersion: Int?
    var guestAgreed: Bool?
    var version: Int?
    var replaces: UUID?

    init(
        _ print: Voiceprint, consent: Bool? = nil, personVersion: Int? = nil, guestAgreed: Bool? = nil, version: Int? = nil,
        replaces: UUID? = nil
    ) {
        model = print.model
        vector = print.vector
        self.consent = consent
        self.personVersion = personVersion
        self.guestAgreed = guestAgreed
        self.version = version
        self.replaces = replaces
    }
}

extension ServerConnection {
    /// Voices shared as recordings, by an earlier version of Cheerio.
    public func recordedVoices() async throws -> [TeamVoice] {
        struct Roster: Decodable { let voices: [TeamVoice] }
        let roster: Roster = try await json(dataRequest("voices"))
        return roster.voices
    }

    public func voiceprints() async throws -> [TeamVoice] {
        struct Roster: Decodable { let voiceprints: [TeamVoice] }
        let roster: Roster = try await json(dataRequest("voiceprints"))
        return roster.voiceprints
    }

    /// Call only after the person agreed to share their own voice. The version keeps a
    /// delayed request from restoring a voice after its owner withdrew.
    public func share(_ print: Voiceprint, personVersion: Int) async throws -> TeamVoice {
        try await putMine(VoiceprintBody(print, consent: true, personVersion: personVersion), expecting: print)
    }

    /// Replaces the recording this account already shares. The server deletes it.
    public func convertMyVoice(_ id: UUID, to print: Voiceprint) async throws -> TeamVoice {
        try await putMine(VoiceprintBody(print, replaces: id), expecting: print)
    }

    private func putMine(_ body: VoiceprintBody, expecting print: Voiceprint) async throws -> TeamVoice {
        let voice: TeamVoice = try await json(dataRequest("voiceprints/me", method: "PUT", body: JSONEncoder().encode(body)))
        guard voice.mine, voice.voiceprint == print else { throw SyncError.invalidResponse }
        return voice
    }

    /// Call only after the person sharing confirmed that the guest agreed.
    public func shareVoice(of guest: SharedGuest, _ print: Voiceprint) async throws -> SharedGuest {
        try await put(VoiceprintBody(print, guestAgreed: true, version: guest.version), for: guest)
    }

    /// Replaces the recording somebody shared for this guest. The server deletes it and
    /// keeps the record of who confirmed that the guest agreed.
    public func convertVoice(_ id: UUID, of guest: SharedGuest, to print: Voiceprint) async throws -> SharedGuest {
        try await put(VoiceprintBody(print, replaces: id), for: guest)
    }

    private func put(_ body: VoiceprintBody, for guest: SharedGuest) async throws -> SharedGuest {
        try await json(
            dataRequest("guests/" + guest.id.uuidString + "/voiceprint", method: "PUT", body: JSONEncoder().encode(body)))
    }
}
