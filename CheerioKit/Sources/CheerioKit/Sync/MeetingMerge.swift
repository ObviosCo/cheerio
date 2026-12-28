import CryptoKit
import Foundation
import SwiftData

/// What a meeting said on the server when this device last agreed with it. Comparing
/// against it tells an edit made here from one made elsewhere. Holds digests only,
/// so the sync ledger never contains meeting text.
public struct MeetingFingerprint: Codable, Sendable, Equatable {
    enum Field: String, CaseIterable, Sendable {
        case title, roughNotes, enhancedNotes, participants, actionItems
        /// Whose task it is and whether an agent may do it. Kept apart from the
        /// text because each device decides this for itself.
        case actionTrust
        case lines, speakers
    }

    private var digests: [String: String] = [:]
    // Speakers whose lines counted as yours. Not compared as a field, because each
    // device decides this for itself. Absent in records from earlier apps.
    private var ownerSpeakers: Set<String>?

    subscript(field: Field) -> String? { digests[field.rawValue] }

    init(_ meeting: MeetingExport) throws {
        let segments = meeting.segments.inMergeOrder
        try set(.title, meeting.title)
        try set(.roughNotes, meeting.roughNotes)
        try set(.enhancedNotes, meeting.enhancedNotes)
        try set(.participants, meeting.participantNames)
        try set(.actionItems, meeting.actionItems.map { [$0.text, $0.owner] })
        try set(.actionTrust, meeting.actionItems.map { [$0.isOwner ? "owner" : "other", $0.disposition.rawValue] })
        try set(.lines, segments.map { Line(channel: $0.channel, start: $0.startTime, end: $0.endTime, text: $0.text) })
        try set(.speakers, segments.map(\.displayLabel))
        ownerSpeakers = Set(try segments.filter(\.isOwner).map(Self.speaker))
    }

    /// Whether this line's speaker was you. Nil if there's no record.
    func isOwner(_ line: MeetingExport.Segment) throws -> Bool? {
        guard let ownerSpeakers else { return nil }
        return ownerSpeakers.contains(try Self.speaker(line))
    }

    private static func speaker(_ line: MeetingExport.Segment) throws -> String {
        try digest([line.channel.rawValue, line.displayLabel])
    }

    private struct Line: Encodable {
        let channel: SpeakerChannel
        let start: TimeInterval
        let end: TimeInterval
        let text: String
    }

    private mutating func set(_ field: Field, _ value: some Encodable) throws {
        digests[field.rawValue] = try Self.digest(value)
    }

    private static func digest(_ value: some Encodable) throws -> String {
        let hash = SHA256.hash(data: try MeetingExport.makeJSONEncoder().encode(value))
        return Data(hash.prefix(16)).base64EncodedString()
    }

    /// These fields as they are in `other`.
    func replacing(_ fields: Set<Field>, from other: Self) -> Self {
        var result = self
        for field in fields { result.digests[field.rawValue] = other[field] }
        return result
    }

    /// Keeps what was settled `earlier` about whose tasks and lines are whose, where
    /// `local` has changed it since. Otherwise a merge would pass that change off as sent.
    func keepingOwnershipEdits(in local: Self, since earlier: Self?) -> Self {
        guard let earlier else { return self }
        var result = self
        if earlier[.actionTrust] != local[.actionTrust] { result = result.replacing([.actionTrust], from: earlier) }
        if let speakers = earlier.ownerSpeakers, speakers != local.ownerSpeakers { result.ownerSpeakers = speakers }
        return result
    }

    func differences(from other: Self) -> Set<Field> {
        Set(Field.allCases.filter { self[$0] != other[$0] })
    }

    /// The fields to take from this server copy. Nil means both sides changed the
    /// same thing, or there's no record to tell who did.
    func changes(since base: Self?, keeping local: Self) -> Set<Field>? {
        var incoming = Set<Field>()
        var kept = Set<Field>()
        for field in differences(from: local) {
            if field == .actionTrust {
                // Taking this can only lower trust, so it never conflicts and
                // doesn't need a record of who changed it.
                if base == nil || self[field] != base?[field] { incoming.insert(field) }
                continue
            }
            guard let old = base?[field] else { return nil }
            if self[field] == old {
                kept.insert(field)
            } else if local[field] == old {
                incoming.insert(field)
            } else {
                return nil
            }
        }
        // Speaker names belong to particular lines. If one side has a new
        // transcript, the other side's names must be untouched. Matching lists
        // of names don't mean the same lines were corrected.
        if incoming.contains(.lines), local[.speakers] != base?[.speakers] { return nil }
        if kept.contains(.lines), self[.speakers] != base?[.speakers] { return nil }
        return incoming
    }
}

extension [MeetingExport.Segment] {
    /// The export breaks ties by speaker, so a rename can reorder simultaneous
    /// lines. Order by what a rename can't change first.
    fileprivate var inMergeOrder: Self {
        sorted {
            ($0.startTime, $0.endTime, $0.channel.rawValue, $0.text, $0.displayLabel)
                < ($1.startTime, $1.endTime, $1.channel.rawValue, $1.text, $1.displayLabel)
        }
    }
}

extension MeetingSyncLedger {
    /// Whether this device's copy changed since it last matched the server. Nil if
    /// there's no record to compare with. Whose task something is doesn't count,
    /// because each device decides that for itself.
    public func hasEdits(_ local: MeetingExport) throws -> Bool? {
        guard let known = settledFingerprint(local.uuid) else { return nil }
        return try !known.differences(from: MeetingFingerprint(local)).subtracting([.actionTrust]).isEmpty
    }

    /// What to upload over `remote`. A download never marks tasks or lines as yours, so
    /// where this device didn't change them, the server's marks stay. Otherwise editing a
    /// title on one device would make your tasks somebody else's on the one that recorded them.
    ///
    /// Marks that stay still need a line of yours behind them. If this device corrected the
    /// last one to somebody else, nothing in the meeting is yours to act on any more.
    public func outgoing(_ local: MeetingExport, over remote: MeetingExport) throws -> MeetingExport {
        let mine = try MeetingFingerprint(local)
        let theirs = try MeetingFingerprint(remote)
        guard let known = settledFingerprint(local.uuid) else { return local }
        let changed = known.differences(from: mine)
        let differing = theirs.differences(from: mine)
        // Without a record of how the download looked here, a task that isn't yours only
        // shows that this device couldn't tell.
        let keepsTrust = !changed.contains(.actionTrust) || !isSettled(local.uuid)
        let keepsItems = keepsTrust && !changed.contains(.actionItems) && !differing.contains(.actionItems)
        var segments = local.segments
        if !changed.contains(.lines), !differing.contains(.lines) {
            segments = try zip(local.segments.inMergeOrder, remote.segments.inMergeOrder).map { line, old in
                guard line.displayLabel == old.displayLabel else { return line }
                // The same name can stop being yours, such as after choosing Not me for a voice.
                let wasOwner = isSettled(local.uuid) ? try known.isOwner(line) : nil
                return wasOwner == nil || wasOwner == line.isOwner ? old : line
            }
        }
        var items = local.actionItems
        if keepsItems {
            let hasOwnerLines = segments.contains(where: \.isOwner)
            items = remote.actionItems.map { item in
                hasOwnerLines ? item : ActionItem(text: item.text, owner: item.owner, isOwner: false, disposition: .followUp)
            }
        }
        return MeetingExport(local, actionItems: items, segments: segments)
    }
}

extension ServerMeeting {
    /// Adds a meeting that this device doesn't have, and records what it looks like here.
    @MainActor
    public func download(in context: ModelContext, ledger: inout MeetingSyncLedger, ownerNames: Set<String>) throws {
        let id = try meeting.importIfAbsent(in: context)
        let added = try context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })).first
        guard let local = added?.readOnlyExport(ownerNames: ownerNames) else { throw SyncError.storage }
        try ledger.accepted(id, version: version, content: meeting, local: local)
    }

    /// Brings changes made elsewhere into this device's copy, and keeps edits made
    /// here that haven't been uploaded. Throws `conflict` with the meeting untouched
    /// if both sides changed the same thing. Returns whether anything changed here.
    ///
    /// Merging is what authorizes a later upload to replace this server version: by
    /// then the local copy contains it.
    @MainActor
    public func merge(
        into entry: Meeting, ledger: inout MeetingSyncLedger, ownerNames: Set<String>, replacingLocal: Bool = false
    ) throws -> Bool {
        guard let context = entry.modelContext, let export = entry.readOnlyExport(ownerNames: ownerNames) else {
            throw SyncError.storage
        }
        guard export.uuid == meeting.uuid else { throw SyncError.invalidResponse }
        let id = export.uuid
        let local = try MeetingFingerprint(export)
        let remote = try MeetingFingerprint(meeting)
        let fields: Set<MeetingFingerprint.Field>
        if replacingLocal {
            fields = remote.differences(from: local)
        } else {
            // Meetings synced by an earlier app have no fingerprint. An unchanged
            // version still holds exactly what this device last sent or received.
            let base = ledger.fingerprint(id) ?? (ledger.versions[id] == version ? remote : nil)
            guard let incoming = remote.changes(since: base, keeping: local) else { throw SyncError.conflict }
            fields = incoming
        }
        let unsent = replacingLocal ? [] : remote.differences(from: local).subtracting(fields).subtracting([.actionTrust])
        if fields.contains(.lines), !meeting.hasUsableTranscript { throw SyncError.invalidResponse }
        // Save edits in progress first, so undoing a failed merge can't lose them.
        // Do it even with nothing to take: the ledger is about to record that this
        // device has the server's version, and that must survive a crash.
        do { try context.save() } catch { throw SyncError.storage }
        if !fields.isEmpty {
            entry.take(fields, from: meeting, ownerNames: ownerNames)
            do {
                try context.save()
            } catch {
                context.rollback()
                throw SyncError.storage
            }
        }
        // Taking a change can also adjust things here, such as whose task it is. Only what
        // the person changed still has to be sent.
        guard let result = entry.readOnlyExport(ownerNames: ownerNames) else { throw SyncError.storage }
        let settled = try MeetingFingerprint(result).replacing(unsent, from: remote)
            .keepingOwnershipEdits(in: local, since: ledger.isSettled(id) ? ledger.settledFingerprint(id) : nil)
        ledger.accepted(id, version: version, fingerprint: remote, settled: settled)
        if !unsent.isEmpty { ledger.check(id) }
        return !fields.isEmpty
    }
}

extension Meeting {
    /// Leaves audio, the calendar link, hidden bleed lines and everything else
    /// outside the export alone.
    @MainActor
    fileprivate func take(_ fields: Set<MeetingFingerprint.Field>, from remote: MeetingExport, ownerNames: Set<String>) {
        if fields.contains(.title) {
            title = remote.title
            isTitleAutomatic = false
        }
        if fields.contains(.roughNotes) { roughNotes = remote.roughNotes }
        if fields.contains(.enhancedNotes) { enhancedNotes = remote.enhancedNotes }
        if fields.contains(.participants) { participantNames = remote.participantNames }
        if fields.contains(.actionItems) {
            actionItems = remote.actionItems.map { item in
                let known = actionItems.first { $0.text == item.text && $0.owner == item.owner }
                return known?.lowered(to: item) ?? ActionItem(text: item.text, owner: item.owner, isOwner: false, disposition: .followUp)
            }
        } else if fields.contains(.actionTrust) {
            actionItems = actionItems.map { item in
                let incoming = remote.actionItems.first { $0.text == item.text && $0.owner == item.owner }
                return incoming.map { item.lowered(to: $0) } ?? item
            }
        }
        if fields.contains(.lines) {
            for line in segments where !line.isBleed { modelContext?.delete(line) }
            segments = segments.filter(\.isBleed) + remote.importedSegments()
        } else if fields.contains(.speakers) {
            let lines = segments.filter { !$0.isBleed }.sorted {
                ($0.startTime, $0.endTime, $0.channelRaw, $0.text, $0.displayLabel)
                    < ($1.startTime, $1.endTime, $1.channelRaw, $1.text, $1.displayLabel)
            }
            for (line, incoming) in zip(lines, remote.segments.inMergeOrder) where line.displayLabel != incoming.displayLabel {
                line.assignSpeaker(incoming.displayLabel)
            }
        }
        if !fields.isDisjoint(with: [.lines, .speakers]) {
            resolveSpeakerSlots(ownerNames: ownerNames)
            reconcileActionItems(ownerNames: ownerNames)
        }
    }
}

extension ActionItem {
    /// A server copy can take trust away but never grant it.
    fileprivate func lowered(to other: ActionItem) -> ActionItem {
        let owner = isOwner && other.isOwner
        let actionable = owner && disposition == .actionable && other.disposition == .actionable
        return ActionItem(text: text, owner: self.owner, isOwner: owner, disposition: actionable ? .actionable : .followUp)
    }
}
