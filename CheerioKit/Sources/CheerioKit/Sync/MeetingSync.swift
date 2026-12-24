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

        public func restore(for sessionID: UUID) -> MeetingSyncLedger? {
            self.sessionID == sessionID ? ledger : nil
        }
    }

    public mutating func enable(at date: Date?) {
        enabledSince = date
        if date == nil { pending.removeAll() }
    }

    public mutating func finished(_ meeting: Meeting) {
        guard let since = enabledSince, meeting.startedAt >= since, meeting.isSyncEligible,
            meeting.roomJournal == nil || meeting.room?.recovered == false,
            let id = meeting.uuid, versions[id] == nil, !pending.contains(id), !conflicts.contains(id), !rejected.contains(id)
        else { return }
        pending.append(id)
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

    /// Only accept a version after a successful upload or first import.
    /// Merely reading a newer remote version never authorizes overwriting it.
    public mutating func accepted(_ id: UUID, version: Int) {
        skip(id)
        conflicts.remove(id)
        rejectedIDs?.remove(id)
        versions[id] = version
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
    /// Import is insert-only. Never replace local audio, manual edits, settled
    /// speaker labels or other information excluded from the portable export.
    @MainActor
    public func importIfAbsent(in context: ModelContext, asCopy: Bool = false) throws -> UUID {
        guard kind == .meeting, let endedAt, endedAt >= startedAt,
            segments.allSatisfy({ $0.startTime >= 0 && $0.endTime >= $0.startTime && $0.endTime < 31_536_000 })
        else { throw SyncError.invalidResponse }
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
        entry.segments = segments.map { line in
            let segment = TranscriptSegment(
                channel: line.channel, text: line.text, startTime: line.startTime, endTime: line.endTime)
            segment.speakerLabel = line.displayLabel
            segment.isSpeakerLabelManual = true
            return segment
        }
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
