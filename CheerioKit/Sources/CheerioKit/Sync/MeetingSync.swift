import Foundation
import SwiftData

/// Only a completion event can add automatic work. Never scan by date on
/// reconnect: imports, abandoned rows and old recordings could otherwise leak.
public struct MeetingSyncLedger: Codable, Sendable {
    public private(set) var enabledSince: Date?
    public private(set) var pending: [UUID] = []
    public private(set) var versions: [UUID: Int] = [:]
    public private(set) var conflicts: Set<UUID> = []
    // Older saved queues lack this key.
    private var rejectedIDs: Set<UUID>?
    public var rejected: Set<UUID> { rejectedIDs ?? [] }
    // Absent for anything last synced by an app that couldn't merge.
    private var fingerprints: [UUID: MeetingFingerprint]?
    // How a meeting looked here right after its last sync. That isn't always exactly like
    // the server's copy: a download can't mark tasks as yours, for example. Absent for
    // anything last synced by an app that didn't record it.
    private var settled: [UUID: MeetingFingerprint]?
    // Nil means every shared meeting, such as after an update from an earlier app.
    private var uncheckedIDs: Set<UUID>?
    private var deletionVersions: [UUID: Int]?
    private var removedIDs: Set<UUID>?
    private var deletedElsewhereVersions: [UUID: Int]?
    /// Whether the server keeps track of deleted meetings. Nil until it says.
    public var serverDeletes: Bool?

    /// Shared meetings that may have edits to send.
    public var unchecked: Set<UUID> {
        (uncheckedIDs ?? Set(versions.keys)).filter(sendsEdits)
    }
    /// Whether edits to this meeting go to the server without the person choosing to.
    public func sendsEdits(_ id: UUID) -> Bool {
        versions[id] != nil && !conflicts.contains(id) && !rejected.contains(id) && deletedElsewhere[id] == nil
    }
    /// Deleted here and waiting to be deleted on the server, with the last version seen here.
    public var deletions: [UUID: Int] { deletionVersions ?? [:] }
    /// Deleted on another device, but kept here because of edits that would be lost.
    public var deletedElsewhere: [UUID: Int] { deletedElsewhereVersions ?? [:] }

    public init(enabledSince: Date? = nil) {
        self.enabledSince = enabledSince
    }

    /// The local queue may receive completions while the Keychain is locked.
    /// Keep its original session binding until that session can be restored.
    public struct Saved: Codable, Sendable {
        private let sessionID: UUID
        private var ledger: MeetingSyncLedger

        public init(sessionID: UUID, ledger: MeetingSyncLedger) {
            self.sessionID = sessionID
            self.ledger = ledger
        }

        public mutating func recordWhileLocked(_ meeting: Meeting) -> Bool {
            let previous = ledger.pending.count
            ledger.finished(meeting)
            return ledger.pending.count > previous
        }

        /// Changes the queue without restoring it.
        public mutating func update(_ change: (inout MeetingSyncLedger) -> Void) { change(&ledger) }

        public func deletesEverywhere(_ id: UUID) -> Bool { ledger.deletesEverywhere(id) }

        public func restore(for sessionID: UUID) -> MeetingSyncLedger? {
            self.sessionID == sessionID ? ledger : nil
        }
    }

    public mutating func enable(at date: Date?) {
        enabledSince = date
        if date == nil {
            pending.removeAll()
            // Those deletions stay on this device.
            removedIDs = (removedIDs ?? []).union(deletions.keys)
            deletionVersions = nil
        } else {
            uncheckedIDs = nil
        }
    }

    public mutating func finished(_ meeting: Meeting) {
        guard let since = enabledSince, meeting.startedAt >= since, meeting.isSyncEligible,
            meeting.roomJournal == nil || meeting.room?.recovered == false,
            let id = meeting.uuid, deletedElsewhere[id] == nil, versions[id] == nil, !pending.contains(id), !conflicts.contains(id),
            !rejected.contains(id)
        else { return }
        pending.append(id)
    }

    /// Meetings the person chose to send that automatic sync wouldn't.
    public mutating func enqueue(_ ids: [UUID]) {
        for id in ids where canEnqueue(id) {
            rejectedIDs?.remove(id)
            pending.append(id)
        }
    }

    public func canEnqueue(_ id: UUID) -> Bool {
        versions[id] == nil && deletedElsewhere[id] == nil && !pending.contains(id) && !conflicts.contains(id)
    }

    /// Look at this meeting for edits at the next chance.
    public mutating func check(_ id: UUID) {
        guard versions[id] != nil else { return }
        uncheckedIDs = (uncheckedIDs ?? Set(versions.keys)).union([id])
    }

    public mutating func checked(_ id: UUID) {
        uncheckedIDs = (uncheckedIDs ?? Set(versions.keys)).subtracting([id])
    }

    // MARK: Deleting

    /// Whether deleting this meeting here deletes it for the account's other devices too.
    public func deletesEverywhere(_ id: UUID) -> Bool {
        enabledSince != nil && serverDeletes == true && deletedElsewhere[id] == nil && (versions[id] != nil || pending.contains(id))
    }

    /// The person deleted this meeting here.
    public mutating func deletedHere(_ id: UUID) {
        let everywhere = deletesEverywhere(id)
        let settledElsewhere = deletedElsewhere[id] != nil
        // A first upload whose answer got lost may have created version 1.
        let version = versions[id] ?? 1
        forget(id)
        if everywhere {
            deletionVersions = deletions.merging([id: version]) { $1 }
        } else if !settledElsewhere {
            removedIDs = (removedIDs ?? []).union([id])
        }
    }

    /// An upload that was already on its way when the person deleted the meeting.
    /// Returns false if they didn't.
    public mutating func deletedDuringUpload(_ id: UUID, version: Int) -> Bool {
        if deletions[id] != nil {
            deletionVersions?[id] = version
            return true
        }
        return removedIDs?.contains(id) == true
    }

    public enum DeletionEffect: Sendable { case none, remove, ask }

    /// What a deletion on another device means for the copy here. Only one that
    /// still says exactly what was deleted may go without asking.
    public func effect(ofDeletionAt version: Int, on local: MeetingExport) throws -> DeletionEffect {
        let id = local.uuid
        guard version > versions[id] ?? 0 else { return .none }
        guard versions[id] != nil, !conflicts.contains(id), !pending.contains(id), try hasEdits(local) == false else { return .ask }
        return .remove
    }

    public mutating func keepDespiteDeletion(_ id: UUID, version: Int) {
        skip(id)
        conflicts.remove(id)
        rejectedIDs?.remove(id)
        deletedElsewhereVersions = deletedElsewhere.merging([id: version]) { $1 }
    }

    /// Another device brought it back.
    public mutating func restoredElsewhere(_ id: UUID) {
        deletedElsewhereVersions?[id] = nil
    }

    /// Neither side has this meeting any more. If it returns to the server, it's new here.
    /// Returns whether anything was known about it.
    @discardableResult
    public mutating func forget(_ id: UUID) -> Bool {
        let known =
            versions[id] != nil || deletions[id] != nil || removedIDs?.contains(id) == true || deletedElsewhere[id] != nil
            || pending.contains(id)
        checked(id)
        skip(id)
        conflicts.remove(id)
        rejectedIDs?.remove(id)
        versions[id] = nil
        fingerprints?[id] = nil
        settled?[id] = nil
        deletionVersions?[id] = nil
        removedIDs?.remove(id)
        deletedElsewhereVersions?[id] = nil
        return known
    }

    /// Whether a meeting that isn't here should come from the server. One with a known
    /// version was here and got deleted, perhaps by an app that didn't tell the server.
    public func canDownload(_ id: UUID) -> Bool {
        versions[id] == nil && deletions[id] == nil && removedIDs?.contains(id) != true
    }

    public mutating func skip(_ id: UUID) {
        pending.removeAll { $0 == id }
    }

    public mutating func conflict(_ id: UUID) {
        skip(id)
        rejectedIDs?.remove(id)
        conflicts.insert(id)
    }

    /// A server validation failure stops automatic retries of this meeting.
    /// The person can still correct and explicitly reselect it.
    public mutating func reject(_ id: UUID) {
        skip(id)
        conflicts.remove(id)
        rejectedIDs = rejected.union([id])
    }

    public func fingerprint(_ id: UUID) -> MeetingFingerprint? { fingerprints?[id] }

    /// Whether there's a record of how this meeting looked here, not only on the server.
    func isSettled(_ id: UUID) -> Bool { settled?[id] != nil }

    func settledFingerprint(_ id: UUID) -> MeetingFingerprint? { settled?[id] ?? fingerprints?[id] }

    /// Only accept a version after a successful upload, import or merge.
    /// Merely reading a newer remote version never authorizes overwriting it.
    /// `fingerprint` describes the server's copy at that version, and `settled` the one here.
    public mutating func accepted(
        _ id: UUID, version: Int, fingerprint: MeetingFingerprint? = nil, settled local: MeetingFingerprint? = nil
    ) {
        forget(id)
        versions[id] = version
        if let local { settled = (settled ?? [:]).merging([id: local]) { $1 } }
        var known = fingerprints ?? [:]
        known[id] = fingerprint
        fingerprints = known
    }

    public mutating func accepted(_ id: UUID, version: Int, content: MeetingExport, local: MeetingExport? = nil) throws {
        accepted(id, version: version, fingerprint: try MeetingFingerprint(content), settled: try local.map { try MeetingFingerprint($0) })
    }
}

extension Meeting {
    /// Unknown future kinds fall back to meeting for display only. Transmission
    /// requires an explicit match and a durable identifier.
    public var isSyncEligible: Bool {
        uuid != nil && endedCleanly && kindRaw == MeetingKind.meeting.rawValue
    }
}

extension MeetingExport {
    var hasUsableTranscript: Bool {
        segments.allSatisfy { $0.startTime >= 0 && $0.endTime >= $0.startTime && $0.endTime < 31_536_000 }
    }

    func importedSegments() -> [TranscriptSegment] {
        segments.map { line in
            let segment = TranscriptSegment(
                channel: line.channel, text: line.text, startTime: line.startTime, endTime: line.endTime)
            segment.speakerLabel = line.displayLabel
            segment.isSpeakerLabelManual = true
            return segment
        }
    }

    /// Import is insert-only. Never replace local audio, manual edits, settled
    /// speaker labels or other information excluded from the portable export.
    /// ``ServerMeeting/merge(into:ledger:ownerNames:replacingLocal:)`` updates a
    /// meeting that's already here.
    @MainActor
    public func importIfAbsent(in context: ModelContext, asCopy: Bool = false) throws -> UUID {
        guard kind == .meeting, let endedAt, endedAt >= startedAt, hasUsableTranscript else { throw SyncError.invalidResponse }
        let id = asCopy ? UUID() : uuid
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })
        guard try context.fetch(descriptor).isEmpty else { throw SyncError.duplicate }
        let entry = Meeting(title: asCopy ? title + " (server copy)" : title, startedAt: startedAt)
        entry.uuid = id
        entry.endedAt = endedAt
        entry.roughNotes = roughNotes
        entry.enhancedNotes = enhancedNotes
        entry.participantNames = participantNames
        // A remote identity assertion must never authorize local automation.
        entry.actionItems = actionItems.map {
            ActionItem(text: $0.text, owner: $0.owner, isOwner: false, disposition: .followUp)
        }
        entry.segments = importedSegments()
        context.insert(entry)
        do {
            try context.save()
        } catch {
            context.delete(entry)
            throw SyncError.storage
        }
        return id
    }
}
