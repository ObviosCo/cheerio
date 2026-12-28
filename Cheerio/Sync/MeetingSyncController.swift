import CheerioKit
import Foundation
import Observation
import SwiftData

/// Lives with the app rather than a window. Capture only emits a local completion
/// event. No network operation gates the recorder or processing.
@MainActor
@Observable
final class MeetingSyncController {
    private let context: ModelContext
    private let capture: CaptureSession
    private let login = ServerLogin()
    private let preview: Bool
    private var connection: ServerConnection?
    private var pendingRotation: ServerConnection?
    private static let connectedKey = "CheerioServer.connected"
    private static let ledgerKey = "CheerioServer.ledger"
    private static let cleanupKey = "CheerioServer.disconnectCleanupPending"
    private(set) var busy = false
    private(set) var issue: String?
    private var notice = ""
    var status: String { issue ?? notice }
    private(set) var voices: [TeamVoice] = []
    /// Nil until this server says whether it can share identities.
    private(set) var sharesPeople: Bool?
    /// Nil until this server says whether it can store voiceprints.
    private(set) var sharesVoiceprints: Bool?
    /// Shared recordings that no voiceprint can be made from. Not tried again until relaunch.
    private var unconvertible = Set<UUID>()
    /// This account's own record. An empty name means it was withdrawn.
    private(set) var me: SharedPerson?
    private(set) var people: [SharedPerson] = []
    private(set) var guests: [SharedGuest] = []
    private(set) var page: MeetingPage?
    private(set) var offset = 0
    private(set) var ledger = MeetingSyncLedger()
    private(set) var needsSignIn = false
    private(set) var needsUnlock = false
    private(set) var needsCleanup = false
    var account: ServerAccount? { connection?.account }
    var serverHost: String { connection?.config.displayHost ?? "Cheerio Server" }
    var server: String { connection?.config.resource.deletingLastPathComponent().absoluteString ?? "" }
    var assistantURL: String { connection?.config.resource.deletingLastPathComponent().appending(path: "mcp").absoluteString ?? "" }
    var enabled: Bool { ledger.enabledSince != nil }
    /// Meetings open in an editor. Set through `holdsServerChanges(to:)`.
    private var editing = Set<UUID>()
    /// Meetings on screen. Set through `showsMeeting(_:close:)`.
    private var open = Set<UUID>()
    /// Meetings deleted on another device that are still on screen here. The view
    /// closes first, because it can't outlive the model it shows.
    private(set) var closing = Set<UUID>()
    /// Server versions that can't be read here. Not tried again until relaunch.
    private var unreadable: [UUID: Int] = [:]
    /// Whether the last pass left meetings for the next one.
    private var unfinished = false
    /// Whether a deleted meeting is still here because it was in use. Its place in the
    /// server's list is unknown, so the next pass reads the whole list.
    private var deletionsWaiting = false
    /// With automatic sync off, the Mac still brings in edits to meetings it shares.
    private var pullsAutomatically: Bool {
        #if os(iOS)
            enabled
        #else
            true
        #endif
    }
    var idle: Bool { capture.state == .idle && !capture.isProcessingInBackground }

    #if DEBUG && targetEnvironment(simulator)
        func previewServer(_ client: ServerConnection) {
            guard preview else { return }
            connection = client
            ledger = MeetingSyncLedger(enabledSince: .now)
            confirm("Server history refreshed.")
        }
    #endif

    init(context: ModelContext, capture: CaptureSession, preview: Bool = false) {
        self.context = context
        self.capture = capture
        self.preview = preview
        // Scratch homes still share the real preferences and login Keychain.
        guard !preview else { return }
        capture.onMeetingFinished = { [weak self] meeting in self?.finished(meeting) }
        needsCleanup = UserDefaults.standard.bool(forKey: Self.cleanupKey)
        if needsCleanup {
            issue = "Sync is off. Finish disconnecting to remove saved connection data."
        } else if UserDefaults.standard.bool(forKey: Self.connectedKey) {
            restore()
        }
        Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                guard let self else { return }
                // Names and older meetings change rarely. Check for them about once an hour.
                tick += 1
                let hourly = tick.isMultiple(of: 30)
                await self.synchronize(everything: hourly)
                if hourly { await self.refreshPeople(quietly: true) }
            }
        }
    }

    private func finished(_ meeting: Meeting) {
        if needsUnlock {
            // Record only the eligible ID. Do not restore a connection, prompt
            // for the Keychain or start a request from a locked completion.
            guard !needsCleanup, UserDefaults.standard.bool(forKey: Self.connectedKey),
                var saved = savedLedger(), saved.recordWhileLocked(meeting)
            else { return }
            persist(saved)
            return
        }
        guard enabled else { return }
        ledger.finished(meeting)
        // Processing again changes a meeting that's already shared.
        if let id = meeting.uuid { ledger.check(id) }
        persist()
        Task { await retry() }
    }

    /// Changes the saved queue even while the Keychain is locked, so nothing done
    /// before it opens gets lost.
    private func updateLedger(_ change: (inout MeetingSyncLedger) -> Void) {
        if needsUnlock {
            guard !needsCleanup, UserDefaults.standard.bool(forKey: Self.connectedKey), var saved = savedLedger() else { return }
            saved.update(change)
            persist(saved)
        } else if connection != nil {
            change(&ledger)
            persist()
        }
    }

    private func savedLedger() -> MeetingSyncLedger.Saved? {
        guard let data = UserDefaults.standard.data(forKey: Self.ledgerKey) else { return nil }
        return try? JSONDecoder().decode(MeetingSyncLedger.Saved.self, from: data)
    }

    private func persist() {
        guard !preview, let connection else { return }
        // What's on screen can still change, and quitting leaves no chance to say so.
        for id in open { ledger.check(id) }
        persist(.init(sessionID: connection.sessionID, ledger: ledger))
    }

    private func persist(_ saved: MeetingSyncLedger.Saved) {
        do {
            let data = try JSONEncoder().encode(saved)
            UserDefaults.standard.set(data, forKey: Self.ledgerKey)
        } catch {
            issue = "Couldn’t save the sync queue. Your meetings remain on this device."
        }
    }

    func restore() {
        guard !preview, !needsCleanup, connection == nil, UserDefaults.standard.bool(forKey: Self.connectedKey) else { return }
        do {
            let saved = try ServerKeychain.load()
            connection = saved
            needsUnlock = false
            ledger = savedLedger()?.restore(for: saved.sessionID) ?? MeetingSyncLedger()
            confirm("")
            Task {
                await synchronize(everything: true)
                await refreshPeople(quietly: true)
            }
        } catch {
            needsUnlock = true
            issue = "Unlock your Keychain to reconnect. Disconnecting clears pending uploads."
        }
    }

    func signIn(address: String, automaticSync: Bool) async {
        guard !preview, !busy, !needsCleanup, !needsUnlock, connection == nil, idle else { return }
        busy = true
        defer { busy = false }
        do {
            let client = try await login.connect(address, whileIdle: { self.idle })
            try ServerKeychain.save(client)
            connection = client
            needsSignIn = false
            // Only a new connection takes the setup switch's value. Restore and
            // renewal keep the saved choice and original eligibility boundary.
            ledger = MeetingSyncLedger(enabledSince: automaticSync ? .now : nil)
            UserDefaults.standard.set(true, forKey: Self.connectedKey)
            confirm(automaticSync ? "Automatic sync is on." : "Connected. Automatic sync is off.")
            persist()
            if automaticSync { Task { await synchronize(everything: true) } }
        } catch {
            report(error)
        }
    }

    /// Never carry a queue across accounts or issuers, even if the same
    /// display name or URL is reused. Preserve the ledger for a renewed grant.
    func renew() async {
        guard !busy, idle, needsSignIn, let previous = connection else { return }
        busy = true
        defer { busy = false }
        do {
            let fresh = try await login.connect(server, whileIdle: { self.idle })
            let renewed = try previous.renewing(with: fresh)
            try ServerKeychain.save(renewed)
            connection = renewed
            pendingRotation = nil
            needsSignIn = false
            confirm("Signed in again.")
            Task { await synchronize(everything: true) }
        } catch { report(error) }
    }

    func disconnect() {
        guard !preview, !busy else { return }
        // A confirmation can outlive the idle state. Attribution may still need
        // the downloaded references, including while the Keychain is locked.
        guard idle else {
            report(SyncError.busy)
            return
        }
        // Shut down automatic work even if the Keychain is locked or a file
        // cannot be removed. A restart during cleanup must never restore it.
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.cleanupKey)
        defaults.removeObject(forKey: Self.connectedKey)
        defaults.removeObject(forKey: Self.ledgerKey)
        connection = nil
        pendingRotation = nil
        needsSignIn = false
        ledger = MeetingSyncLedger()
        closing = []
        unreadable = [:]
        unfinished = false
        deletionsWaiting = false
        needsUnlock = false
        needsCleanup = true
        page = nil
        offset = 0
        voices = []
        sharesPeople = nil
        sharesVoiceprints = nil
        me = nil
        people = []
        guests = []

        var cleaned = true
        do {
            for speaker in try context.fetch(FetchDescriptor<EnrolledSpeaker>()) { speaker.unlinkFromServer() }
            try removeWithdrawn(keeping: [])
        } catch {
            cleaned = false
        }
        do {
            try ServerKeychain.delete()
        } catch {
            cleaned = false
        }
        if cleaned {
            defaults.removeObject(forKey: Self.cleanupKey)
            needsCleanup = false
            confirm("Disconnected. Your meetings remain on this device and on the server.")
        } else {
            issue = "Sync is off. Some connection data could not be removed. Finish disconnecting to try again."
        }
    }

    func setEnabled(_ value: Bool) {
        guard connection != nil, !busy, !value || (idle && !needsSignIn) else { return }
        ledger.enable(at: value ? .now : nil)
        confirm(value ? "Automatic sync is on." : "Automatic sync is off.")
        persist()
        if value { Task { await synchronize(everything: true) } }
    }

    /// Keep an unsaved rotation separate. A locked Keychain must block every
    /// batch until the replacement has been written and its identity rechecked.
    private func persistRotation() throws {
        guard let pendingRotation else { return }
        try ServerKeychain.save(pendingRotation)
        connection = pendingRotation
        self.pendingRotation = nil
    }

    /// Serialize sign-in, token rotation, uploads and account changes. Recheck
    /// the idle gate after suspension before starting another request.
    ///
    /// Quiet work wasn't asked for, so it leaves the status alone unless the
    /// account needs to sign in again.
    private func perform(quietly: Bool = false, _ action: (ServerConnection) async throws -> String) async {
        guard !preview, !busy, !needsSignIn, idle else { return }
        busy = true
        defer { busy = false }
        do {
            try persistRotation()
            guard let connection else { return }
            let client = try await connection.verified(whileIdle: { self.idle }) { rotated in
                self.pendingRotation = rotated
                try self.persistRotation()
            }
            guard idle else { throw SyncError.busy }
            let message = try await action(client)
            if !quietly { confirm(message) }
        } catch {
            if quietly {
                guard let reason = error as? SyncError, [.signIn, .forbidden, .identityChanged].contains(reason) else { return }
            }
            report(error)
        }
    }

    private func confirm(_ message: String) {
        issue = nil
        notice = message
    }

    private func report(_ error: Error) {
        if connection != nil, let reason = error as? SyncError, [.signIn, .forbidden, .identityChanged].contains(reason) {
            needsSignIn = true
        }
        issue =
            switch error {
            case SyncError.phoneRegistration:
                "This server needs an iPhone sign-in registration. Ask its operator to configure OIDC_IPHONE_CLIENT_ID."
            case SyncError.invalidServer: "Check your HTTPS server address and its sign-in settings."
            case SyncError.signIn: connection == nil ? "Sign-in didn’t complete. Try again." : "Session expired. Sign in again to resume."
            case SyncError.retrySession:
                "The session expired during this request. Pending uploads will retry while idle. Try manual actions again."
            case SyncError.voiceUnavailable:
                "This voice is no longer available. Refresh People to update the list and remove old voices."
            case SyncError.notFound: "The server couldn’t find the requested item. Refresh the list or check the server settings."
            case SyncError.forbidden: "Access denied. Check your permissions with the server operator."
            case SyncError.identityChanged: "Account or team changed. Sign in with the original account or disconnect to switch."
            case SyncError.personChanged: "This changed on the server first. Check what’s shown now, then try again."
            case SyncError.duplicate: "This device already has that meeting. Download a separate copy to compare."
            case SyncError.conflict: "This meeting changed here and on the server. Open it to choose a version. Both are intact."
            case SyncError.rejected: "The server rejected the upload. Review the selected item before trying again."
            case SyncError.tooLarge: "The meeting exceeds the server’s size limit. It remains on this device."
            case SyncError.voice: "Record a clear sample lasting 5–60 seconds."
            case SyncError.voiceModel: "This copy of Cheerio can’t make voiceprints because its voice model is missing. Install it again."
            case SyncError.storage where pendingRotation != nil:
                "Sync paused. Unlock your Keychain and retry to save the renewed sign-in. Quitting may require signing in again."
            case SyncError.storage: "Check local storage and Keychain access, then try again."
            case SyncError.editing: "Finish editing this meeting, then try again."
            case SyncError.busy: "Wait for recording and processing to finish."
            case is URLError, SyncError.unavailable:
                "Server unavailable. Pending uploads will retry while idle. Your library is still available."
            default: "Couldn’t confirm the change. Refresh or try again. Your local meetings are safe."
            }
    }

    /// Makes this device match the account's others: uploads what changed here, brings
    /// in what changed elsewhere, and deletes in both directions.
    func synchronize(everything: Bool) async {
        await retry()
        await sendDeletions()
        await pull(everything: everything)
        await sendEdits()
    }

    func retry() async {
        guard enabled, !ledger.pending.isEmpty else { return }
        await upload(ledger.pending)
    }

    func uploadSelected(_ ids: [UUID]) async {
        // A one-time selection does not grant ongoing permission to upload
        // this meeting or future edits. Offline manual sends require a new click.
        await upload(Array(Set(ids)))
    }

    private func upload(_ ids: [UUID], quietly: Bool = false) async {
        guard !ids.isEmpty else { return }
        await perform(quietly: quietly) { client in
            let ownerNames = SpeakerLabeling.ownerNames(context: context)
            var sent = 0
            var problem: SyncError?
            for id in ids {
                guard idle else { throw SyncError.busy }
                guard let entry = try eligible(id) else {
                    ledger.skip(id)
                    persist()
                    continue
                }
                do {
                    try await send(entry, id, client, ownerNames: ownerNames)
                    sent += 1
                } catch SyncError.conflict {
                    ledger.conflict(id)
                    problem = .conflict
                } catch let error as SyncError where error == .tooLarge || error == .rejected {
                    ledger.reject(id)
                    ledger.checked(id)
                    if problem != .conflict { problem = error }
                } catch let error as SyncError where error == .editing || error == .notFound {
                    // An editor just opened, or another device just deleted it. The next pass sorts it out.
                    problem = problem ?? error
                }
                persist()
            }
            if let problem { throw problem }
            return sent == 1 ? "Meeting uploaded." : "Uploaded \(sent) meetings."
        }
    }

    private func eligible(_ id: UUID) throws -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })
        guard let entry = try context.fetch(descriptor).first, entry.isSyncEligible else { return nil }
        return entry
    }

    /// Any meeting with this ID, whether or not it can be synced.
    private func stored(_ id: UUID) throws -> Meeting? {
        try context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })).first
    }

    /// Sends the meeting as it is now. If the server moved on, takes its changes first,
    /// unless both sides changed the same thing.
    private func send(_ entry: Meeting, _ id: UUID, _ client: ServerConnection, ownerNames: Set<String>) async throws {
        if let deleted = ledger.deletedElsewhere[id] {
            // The person chose to keep it, so this replaces the deletion.
            return try await put(entry, id, client, ownerNames: ownerNames, version: deleted)
        }
        if ledger.versions[id] == nil {
            do { return try await put(entry, id, client, ownerNames: ownerNames, version: 0) } catch SyncError.conflict {}
        }
        // Another device can save between reading and writing. Start over a few times
        // before calling that a conflict.
        for _ in 0..<3 {
            try requireIdle()
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            if remote.version != ledger.versions[id] || ledger.fingerprint(id) == nil {
                _ = try merge(remote, into: entry, ownerNames: ownerNames)
            }
            do {
                return try await put(entry, id, client, ownerNames: ownerNames, over: remote, version: remote.version)
            } catch SyncError.conflict {}
        }
        throw SyncError.conflict
    }

    private func put(
        _ entry: Meeting, _ id: UUID, _ client: ServerConnection, ownerNames: Set<String>, over remote: ServerMeeting? = nil,
        version: Int
    ) async throws {
        guard let local = entry.readOnlyExport(ownerNames: ownerNames) else { throw SyncError.storage }
        // Backfill or autosave may have left an ID only in memory.
        // Never create a remote copy until this snapshot is durable.
        do { try context.save() } catch { throw SyncError.storage }
        let content = try remote.map { try ledger.outgoing(local, over: $0.meeting) } ?? local
        let saved = try await client.upload(content, version: version)
        guard !ledger.deletedDuringUpload(id, version: saved) else { return persist() }
        try ledger.accepted(id, version: saved, content: content, local: local)
        // It may have been edited during the upload.
        if let now = try eligible(id)?.readOnlyExport(ownerNames: ownerNames), try ledger.hasEdits(now) == true { ledger.check(id) }
        persist()
    }

    private func merge(
        _ remote: ServerMeeting, into entry: Meeting, ownerNames: Set<String>, replacingLocal: Bool = false
    ) throws -> Bool {
        // An editor may have opened during the download.
        guard !editing.contains(remote.meeting.uuid) else { throw SyncError.editing }
        // Saving can notify observers that read the ledger, so work on a copy.
        var next = ledger
        let changed = try remote.merge(into: entry, ledger: &next, ownerNames: ownerNames, replacingLocal: replacingLocal)
        ledger = next
        persist()
        return changed
    }

    // MARK: Changes made elsewhere

    /// Brings in edits an assistant or another device made. With automatic sync on, also
    /// adds meetings that this device doesn't have and removes ones deleted elsewhere.
    func pull(everything: Bool) async {
        guard pullsAutomatically, enabled || !ledger.versions.isEmpty else { return }
        await perform(quietly: true) { client in
            _ = try await pull(client, everything: everything)
            return ""
        }
    }

    /// The list is newest first, so its first page covers nearly every edit.
    /// Returns how many meetings arrived and how many changed here.
    private func pull(_ client: ServerConnection, everything requested: Bool) async throws -> (added: Int, updated: Int) {
        let everything = requested || unfinished
        let ownerNames = SpeakerLabeling.ownerNames(context: context)
        if enabled {
            if everything || ledger.serverDeletes == nil {
                ledger.serverDeletes = try await client.currentConfiguration().deletions == true
                persist()
            }
            if ledger.serverDeletes == true { try await applyDeletions(client, everything: everything, ownerNames: ownerNames) }
        }
        var added = 0
        var updated = 0
        var start = 0
        // Meetings that are on both sides without a record of when they last matched need
        // one download each. That happens after reconnecting or updating from an earlier
        // app. Spread them out instead of keeping sync busy.
        var unknown = 25
        while true {
            try requireIdle()
            let list = try await client.meetings(offset: start, limit: 100)
            for row in list.meetings {
                let id = row.uuid
                guard !editing.contains(id), unreadable[id] != row.version else { continue }
                try requireIdle()
                do {
                    guard try stored(id) != nil else {
                        guard enabled, ledger.canDownload(id) else { continue }
                        let remote = try await client.meeting(id)
                        try requireIdle()
                        guard try stored(id) == nil, ledger.canDownload(id) else { continue }
                        try download(remote, ownerNames: ownerNames)
                        added += 1
                        continue
                    }
                    if let deleted = ledger.deletedElsewhere[id] {
                        guard row.version > deleted else { continue }
                        ledger.restoredElsewhere(id)
                    }
                    guard !ledger.conflicts.contains(id), try eligible(id) != nil else { continue }
                    let known = ledger.versions[id]
                    if let known {
                        guard row.version > known || (row.version == known && ledger.fingerprint(id) == nil) else { continue }
                    } else {
                        guard enabled, !ledger.pending.contains(id), !ledger.rejected.contains(id) else { continue }
                    }
                    if known == nil || known == row.version {
                        unknown -= 1
                        guard unknown >= 0 else { continue }
                    }
                    let remote = try await client.meeting(id)
                    // Recording or deleting may have started meanwhile.
                    try requireIdle()
                    guard let entry = try eligible(id) else { continue }
                    if try merge(remote, into: entry, ownerNames: ownerNames) { updated += 1 }
                } catch SyncError.conflict {
                    ledger.conflict(id)
                    persist()
                } catch let error as SyncError where [.invalidResponse, .tooLarge].contains(error) {
                    unreadable[id] = row.version
                } catch let error as SyncError where [.notFound, .editing, .duplicate].contains(error) {
                    continue
                } catch is DecodingError {
                    unreadable[id] = row.version
                }
            }
            start += list.meetings.count
            guard everything, !list.meetings.isEmpty, start < list.total else { break }
        }
        unfinished = unknown < 0
        return (added, updated)
    }

    private func download(_ remote: ServerMeeting, ownerNames: Set<String>) throws {
        // Saving can notify observers that read the ledger, so work on a copy.
        var next = ledger
        try remote.download(in: context, ledger: &next, ownerNames: ownerNames)
        ledger = next
        persist()
    }

    // MARK: Edits made here

    /// Uploads meetings that changed on this device since they last matched the server.
    /// Compares them here first, so it contacts the server only if there is something to send.
    func sendEdits() async {
        guard enabled, let session = connection?.sessionID, !needsSignIn, !busy, idle else { return }
        let ownerNames = SpeakerLabeling.ownerNames(context: context)
        var changed: [UUID] = []
        for id in ledger.unchecked.union(open.intersection(ledger.versions.keys)) where !editing.contains(id) {
            guard ledger.sendsEdits(id) else { continue }
            guard let local = (try? eligible(id))?.readOnlyExport(ownerNames: ownerNames) else {
                ledger.checked(id)
                continue
            }
            // Without a record to compare with, the next download decides.
            guard let edited = try? ledger.hasEdits(local) else { continue }
            if edited { changed.append(id) } else { ledger.checked(id) }
            // Long transcripts take a moment. Keep the app responsive between them.
            await Task.yield()
            // The person may have turned sync off or switched accounts meanwhile. Uploading
            // doesn't check that, because it also sends what they pick by hand.
            guard enabled, connection?.sessionID == session, idle else { return }
        }
        persist()
        // Something may also have deleted one elsewhere, or found a conflict. Uploading it
        // now would bring it back without asking.
        await upload(changed.filter { ledger.sendsEdits($0) && !editing.contains($0) }, quietly: true)
    }

    func hold(_ id: UUID) { editing.insert(id) }

    func release(_ id: UUID) {
        editing.remove(id)
        changedHere(id)
    }

    func opened(_ id: UUID) {
        open.insert(id)
        updateLedger { $0.check(id) }
    }

    func closed(_ id: UUID) {
        guard open.remove(id) != nil else { return }
        if closing.remove(id) != nil { Task { await pull(everything: false) } }
        changedHere(id)
    }

    private func changedHere(_ id: UUID) {
        guard needsUnlock || ledger.versions[id] != nil else { return }
        updateLedger { $0.check(id) }
        Task { await sendEdits() }
    }

    // MARK: Deleting

    /// Whether deleting this meeting here also deletes it from the server and the
    /// account's other devices. The person sees this before they confirm.
    func deletesEverywhere(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return needsUnlock ? savedLedger()?.deletesEverywhere(id) == true : ledger.deletesEverywhere(id)
    }

    /// Call after deleting a meeting because the person asked.
    func deleted(_ id: UUID?) {
        guard let id else { return }
        open.remove(id)
        editing.remove(id)
        closing.remove(id)
        updateLedger { $0.deletedHere(id) }
        Task { await sendDeletions() }
    }

    private func sendDeletions() async {
        guard enabled, !ledger.deletions.isEmpty else { return }
        var returning = false
        await perform(quietly: true) { client in
            for (id, version) in ledger.deletions {
                try requireIdle()
                do {
                    try await client.delete(id, version: version)
                } catch SyncError.notFound {
                    // It's already gone.
                } catch SyncError.conflict {
                    returning = true
                }
                ledger.forget(id)
                persist()
            }
            return ""
        }
        if returning {
            issue =
                "A meeting you deleted has newer changes from another device, so it’s coming back. Delete it again if you don’t need it."
        }
    }

    private func applyDeletions(_ client: ServerConnection, everything: Bool, ownerNames: Set<String>) async throws {
        let everything = everything || deletionsWaiting
        var waiting = false
        var start = 0
        while true {
            try requireIdle()
            let list = try await client.deletedMeetings(offset: start, limit: 100)
            try requireIdle()
            for row in list.deleted {
                let id = row.uuid
                guard let entry = try stored(id) else {
                    if ledger.forget(id) { persist() }
                    continue
                }
                guard !editing.contains(id) else {
                    waiting = true
                    continue
                }
                guard entry.isSyncEligible, let local = entry.readOnlyExport(ownerNames: ownerNames)
                else { continue }
                switch try ledger.effect(ofDeletionAt: row.version, on: local) {
                case .none: continue
                case .ask:
                    guard ledger.deletedElsewhere[id] != row.version else { continue }
                    ledger.keepDespiteDeletion(id, version: row.version)
                case .remove:
                    guard !open.contains(id) else {
                        closing.insert(id)
                        waiting = true
                        continue
                    }
                    try remove(entry)
                    ledger.forget(id)
                }
                persist()
            }
            start += list.deleted.count
            guard everything, !list.deleted.isEmpty, start < list.total else { break }
        }
        deletionsWaiting = waiting
    }

    private func remove(_ entry: Meeting) throws {
        let model = entry.persistentModelID
        do {
            try context.save()
            try MeetingDeletion.delete(meetingID: model, container: context.container)
        } catch { throw SyncError.storage }
        #if os(macOS)
            capture.meetingWasDeleted(model)
        #endif
    }

    // MARK: Earlier meetings

    /// Whether this finished meeting is only on this device and nothing will send it.
    func isOnlyHere(_ meeting: Meeting) -> Bool {
        guard let id = meeting.uuid, meeting.isSyncEligible else { return false }
        return ledger.canEnqueue(id)
    }

    /// Queues meetings from before this device connected. Unlike a manual selection, they
    /// stay queued until they arrive.
    func uploadEarlier(_ ids: [UUID]) async {
        guard enabled else { return }
        ledger.enqueue(ids)
        persist()
        await retry()
    }

    // MARK: Checking and choosing versions

    /// Checks one meeting because the person asked.
    func update(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            do {
                let changed = try merge(remote, into: entry, ownerNames: SpeakerLabeling.ownerNames(context: context))
                return changed ? "Updated from the server." : "No new changes on the server."
            } catch SyncError.conflict {
                ledger.conflict(id)
                persist()
                throw SyncError.conflict
            }
        }
    }

    /// The person chose the server's copy over their own edits.
    func keepServerVersion(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            _ = try merge(remote, into: entry, ownerNames: SpeakerLabeling.ownerNames(context: context), replacingLocal: true)
            return "This device now has the server’s version."
        }
    }

    /// The person chose their own copy. Replaces only the version just read, so a
    /// newer edit still stops with a conflict.
    func keepLocalVersion(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            try await put(
                entry, id, client, ownerNames: SpeakerLabeling.ownerNames(context: context), over: remote, version: remote.version)
            return "The server now has this device’s version."
        }
    }

    func refresh(_ start: Int = 0, query: String = "") async {
        await perform { client in
            page = try await client.meetings(offset: start, query: query)
            offset = start
            guard pullsAutomatically else { return "Server history refreshed." }
            let (added, updated) = try await pull(client, everything: true)
            var message = "Server history refreshed."
            if added > 0 { message += " Added \(added) to this device." }
            if updated > 0 { message += " Updated \(updated) on this device." }
            return message
        }
        await sendEdits()
    }

    func refreshVoices() async {
        await perform { client in
            try await loadPeople(client)
            return sharesPeople == true ? "People refreshed." : "Team voices refreshed."
        }
    }

    func refreshPeople(quietly: Bool = false) async {
        await perform(quietly: quietly) { client in
            try await loadPeople(client)
            return "People refreshed."
        }
    }

    private func speakers() throws -> [EnrolledSpeaker] {
        try context.fetch(FetchDescriptor<EnrolledSpeaker>(sortBy: [SortDescriptor(\.enrolledAt)]))
    }

    /// Names that already mean the signed-in person, even if this device has no
    /// recording of them.
    private var ownNames: [String] { [me?.name, account?.displayName].compactMap(\.self).filter { !$0.isEmpty } }

    /// Names and downloaded voices are always brought up to date together, so a
    /// withdrawn recording can't outlive its removal here.
    private func loadPeople(_ client: ServerConnection) async throws {
        try requireIdle()
        let server = try await client.currentConfiguration()
        let supported = server.people == true
        var own: SharedPerson?
        var team: [SharedPerson] = []
        var visitors: [SharedGuest] = []
        if supported {
            try requireIdle()
            own = try await client.me()
            try requireIdle()
            team = try await client.people()
            try requireIdle()
            visitors = try await client.guests()
        }
        try requireIdle()
        // Recordings first, so that one converted in between shows up in the second list.
        var shared = try await client.recordedVoices()
        if server.voiceprints == true {
            try requireIdle()
            shared = TeamVoice.merged(recordings: shared, voiceprints: try await client.voiceprints())
            (shared, visitors) = try await converting(shared, guests: visitors, client)
        }
        try await updateDownloads(from: shared)
        // Renaming changes labels that processing may be using.
        try requireIdle()
        sharesPeople = supported
        sharesVoiceprints = server.voiceprints == true
        me = own
        people = team
        guests = visitors
        voices = shared
        try keepingSelection {
            if supported { try applyPeople() }
            // Your own shared voice stays only where it stands in for you.
            let owned = try speakers().filter(\.isMe).compactMap { TeamSample.id(for: $0.audioPath) }
            try removeWithdrawn(keeping: Set(shared.filter { !$0.mine || owned.contains($0.id) }.map(\.id)))
        }
    }

    // MARK: Voiceprints

    private func voiceModel() async throws -> VoiceprintNaming {
        guard let models = BundledModels.voiceprint else { throw SyncError.voiceModel }
        return try await VoiceprintNaming(models: models)
    }

    private func voiceprint(of pcm: Data) async throws -> Voiceprint {
        guard let print = try await voiceModel().voiceprint(ofSample: pcm) else { throw SyncError.voice }
        return print
    }

    /// Earlier versions shared recordings. Replaces yours, and those shared for people
    /// without an account, with voiceprints. Teammates' own apps replace theirs. The
    /// people involved already agreed to share more than this, so nobody is asked again.
    ///
    /// One that fails stays as it is for the next refresh, and never stops this one.
    private func converting(
        _ voices: [TeamVoice], guests: [SharedGuest], _ client: ServerConnection
    ) async throws -> ([TeamVoice], [SharedGuest]) {
        var voices = voices
        var guests = guests
        var model: VoiceprintNaming?
        for (index, voice) in voices.enumerated() where voice.voiceprint == nil && !unconvertible.contains(voice.id) {
            let guest = guests.firstIndex { $0.voiceId == voice.id }
            guard voice.mine || guest != nil else { continue }
            try requireIdle()
            do {
                if model == nil { model = try await voiceModel() }
                // Loading the model takes a moment, and recording may have started.
                try requireIdle()
                let pcm = try await client.downloadVoice(voice.id)
                guard let print = try await model?.voiceprint(ofSample: pcm) else { throw SyncError.voice }
                try requireIdle()
                if voice.mine {
                    voices[index] = try await client.convertMyVoice(voice.id, to: print)
                } else if let guest {
                    guests[guest] = try await client.convertVoice(voice.id, of: guests[guest], to: print)
                    voices[index] = TeamVoice(id: voice.id, name: voice.name, mine: false, voiceprint: print)
                }
            } catch SyncError.busy {
                throw SyncError.busy
            } catch SyncError.voice, SyncError.rejected {
                unconvertible.insert(voice.id)
            } catch {
                continue
            }
        }
        return (voices, guests)
    }

    /// Follows changes to the voices this device uses, and replaces recordings that an
    /// earlier version downloaded. The cleanup that follows deletes those.
    private func updateDownloads(from voices: [TeamVoice]) async throws {
        // Labeling a meeting may be reading these files.
        try requireIdle()
        let voices = Dictionary(voices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var model: VoiceprintNaming?
        for speaker in try speakers() where speaker.hasSample {
            let old = speaker.audioPath
            guard let id = TeamSample.id(for: old), let voice = voices[id] else { continue }
            let file = try AudioStorage.url(forRelativePath: old)
            var latest = voice.voiceprint
            if latest == nil, TeamSample.isRecording(old) {
                try requireIdle()
                if model == nil { model = try? await voiceModel() }
                latest = try? await model?.voiceprint(of: file)
                try requireIdle()
            }
            // Making one takes a moment, and Participants can remove the voice meanwhile.
            guard let latest, latest != TeamSample.voiceprint(at: file), speaker.modelContext != nil, speaker.hasSample,
                speaker.audioPath == old
            else { continue }
            let new = TeamSample.path(id)
            do {
                try TeamSample.save(latest, to: AudioStorage.url(forRelativePath: new))
                speaker.audioPath = new
                try context.save()
            } catch {
                // Try again at the next refresh. Withdrawn voices must still be removed in this
                // one, and that would delete the recording if its voiceprint stayed here.
                speaker.audioPath = old
                if new != old { try? AudioStorage.removeFile(atRelativePath: new) }
            }
        }
    }

    /// Recording can start during any request. Don't begin another one.
    private func requireIdle() throws {
        guard idle else { throw SyncError.busy }
    }

    /// The iPhone recorder selects voices by name, so follow them through a rename
    /// and drop any that can no longer be recognized.
    private func keepingSelection(_ update: () throws -> Void) throws {
        #if os(iOS)
            let chosen = Set(try speakers().filter { capture.voiceSelection.contains($0.name) }.map(\.persistentModelID))
            try update()
            capture.voiceSelection = Set(
                try speakers().filter { $0.hasSample && chosen.contains($0.persistentModelID) }.map(\.name))
        #else
            try update()
        #endif
    }

    private func applyPeople() throws {
        SharedPeople.apply(people: people, guests: guests, to: try speakers(), ownNames: ownNames)
        do { try context.save() } catch { throw SyncError.storage }
    }

    /// Every change uses the version on screen. If somebody else got there first,
    /// show theirs and let the person decide again.
    private func change(_ done: String, _ action: (ServerConnection) async throws -> Void) async {
        await perform { client in
            do {
                try await action(client)
            } catch let error as SyncError where error == .conflict || error == .notFound {
                try await loadPeople(client)
                throw SyncError.personChanged
            }
            try await loadPeople(client)
            return done
        }
    }

    // MARK: You

    /// Shares or renames this account's identity. This device's own voice, if it
    /// has one, follows the shared name from then on.
    func shareMe(name: String) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Your team now sees you as \(name).") { client in
            let person = try await client.shareMe(name: name, version: me?.version ?? 0)
            guard idle else { throw SyncError.busy }
            try adopt(person)
        }
    }

    /// The person confirmed that this device's "me" is the signed-in account.
    func useSharedIdentity() {
        guard idle, !busy, let me, !me.name.isEmpty else { return }
        do {
            try keepingSelection {
                try adopt(me)
                try applyPeople()
            }
            confirm("This device now uses \(me.name).")
        } catch { report(error) }
    }

    /// Without a voice here, a row with no recording still says which name is
    /// yours. A recording can go to the same row later.
    private func adopt(_ person: SharedPerson) throws {
        let speakers = try self.speakers()
        let owner: EnrolledSpeaker
        if let existing = speakers.first(where: \.isMe) {
            owner = existing
        } else {
            let name = SharedPeople.label(person.name, for: nil, isMe: true, among: speakers.filter { $0.formerOwnerID != person.id })
            owner = EnrolledSpeaker(name: name, audioPath: TeamSample.path(person.id), duration: 0)
            owner.isMe = true
            context.insert(owner)
        }
        for finished in SharedPeople.adopt(person.id, for: owner, among: speakers) { context.delete(finished) }
        do { try context.save() } catch { throw SyncError.storage }
    }

    func withdrawMe() async {
        await change("You’re no longer shared. Teammates can’t get your voiceprint.") { client in
            try await client.withdrawMe()
            voices.removeAll(where: \.mine)
        }
    }

    // MARK: People without an account

    func addGuest(_ name: String, linking speaker: EnrolledSpeaker? = nil, pcm: Data? = nil) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Your team can now see \(name).") { client in
            // Before anything is sent, so that a failure doesn't leave half of it shared.
            let print: Voiceprint? = if let pcm { try await voiceprint(of: pcm) } else { nil }
            try requireIdle()
            let guest = try await client.putGuest(UUID(), name: name, version: 0)
            guard idle else { throw SyncError.busy }
            if let speaker, !speaker.isMe, speaker.modelContext != nil {
                speaker.unlinkFromServer()
                speaker.serverGuestID = guest.id
            }
            if let print { _ = try await client.shareVoice(of: guest, print) }
        }
    }

    func rename(_ guest: SharedGuest, to name: String) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Renamed to \(name) for your team.") { client in
            _ = try await client.putGuest(guest.id, name: name, version: guest.version)
        }
    }

    func shareVoice(of guest: SharedGuest, pcm: Data) async {
        await change("Your team can now recognize \(guest.name).") { client in
            let print = try await voiceprint(of: pcm)
            try requireIdle()
            _ = try await client.shareVoice(of: guest, print)
        }
    }

    func removeVoice(of guest: SharedGuest) async {
        await change("Removed \(guest.name)’s voice from the server.") { client in try await client.removeVoice(of: guest) }
    }

    func remove(_ guest: SharedGuest) async {
        await change("Removed \(guest.name) from the server.") { client in try await client.removeGuest(guest) }
    }

    /// Only the signed-in person can say that a guest is them. The voice somebody
    /// else shared for them is deleted.
    func claim(_ guest: SharedGuest) async {
        await change("\(guest.name) is now you.") { client in try await client.claim(guest) }
    }

    // MARK: Matching this device's voices

    func link(_ speaker: EnrolledSpeaker, person: SharedPerson) {
        guard !person.mine else { return }
        link(speaker) { $0.serverPersonID = person.id }
    }

    func link(_ speaker: EnrolledSpeaker, guest: SharedGuest) {
        link(speaker) { $0.serverGuestID = guest.id }
    }

    private func link(_ speaker: EnrolledSpeaker, _ set: (EnrolledSpeaker) -> Void) {
        guard idle, !busy, !speaker.isMe else { return }
        speaker.unlinkFromServer()
        set(speaker)
        do {
            try keepingSelection { try applyPeople() }
            confirm("Matched with \(speaker.name).")
        } catch { report(error) }
    }

    /// The name and recording on this device stay as they are.
    func unlink(_ speaker: EnrolledSpeaker) {
        guard idle, !busy else { return }
        speaker.unlinkFromServer()
        do {
            try context.save()
            confirm("\(speaker.name) no longer follows the server.")
        } catch { report(SyncError.storage) }
    }

    /// Shared names that no voice on this device has yet, for naming a speaker.
    func otherNames(among speakers: [EnrolledSpeaker]) -> [String] {
        guard !people.isEmpty || !guests.isEmpty else { return [] }
        let linked = Set(speakers.compactMap { $0.serverPersonID ?? $0.serverGuestID })
        let shared = SharedPeople.names(people: people.filter { !$0.mine }, guests: guests)
        return shared.filter { !linked.contains($0.key) }.values.sorted().map {
            SharedPeople.label($0, for: nil, isMe: false, among: speakers, ownNames: ownNames)
        }
    }

    func download(_ id: UUID, asCopy: Bool) async {
        await perform { client in
            let result = try await client.meeting(id)
            guard idle else { throw SyncError.busy }
            if asCopy {
                _ = try result.meeting.importIfAbsent(in: context, asCopy: true)
            } else {
                try download(result, ownerNames: SpeakerLabeling.ownerNames(context: context))
            }
            return asCopy ? "Added a separate server copy to your library." : "Added to your library."
        }
    }

    /// Sharing a voice also shares the name, because a voice without one can't be
    /// attributed. `name` is ignored once this account has a shared name. Only the
    /// voiceprint is sent.
    ///
    /// Uses the identity on screen when the person agreed. Refreshing it first
    /// would let this upload undo a withdrawal they haven't seen.
    func share(name: String, pcm: Data) async {
        let agreed = me
        await perform { client in
            do {
                guard sharesVoiceprints == true else { throw SyncError.conflict }
                let print = try await voiceprint(of: pcm)
                try requireIdle()
                let own: SharedPerson
                if let agreed, !agreed.name.isEmpty {
                    own = agreed
                } else {
                    guard let name = SharedPeople.validName(name) else { throw SyncError.rejected }
                    own = try await client.shareMe(name: name, version: agreed?.version ?? 0)
                    try requireIdle()
                    try adopt(own)
                }
                // Before the upload, because recording or labeling may start during it, and
                // neither should see who you are change partway through.
                try keep(pcm, for: own)
                _ = try await client.share(print, personVersion: own.version)
            } catch SyncError.conflict {
                try await loadPeople(client)
                throw SyncError.personChanged
            }
            try await loadPeople(client)
            return "Your team can now recognize your voice."
        }
    }

    /// Your recording stays on the device that made it, so that a later voice model can
    /// make a new voiceprint from it. One that is already here stays instead.
    private func keep(_ pcm: Data, for person: SharedPerson) throws {
        if try !speakers().contains(where: \.isMe) { try adopt(person) }
        guard let owner = try speakers().first(where: \.isMe), !owner.hasSample || owner.isTeamSample else { return }
        let previous = (owner.audioPath, owner.duration, owner.isDedicatedRecording)
        let (path, file) = try AudioStorage.makeSpeakerSampleFile()
        do {
            try TeamSample.save(pcm, to: file)
            owner.audioPath = path
            owner.duration = Double(pcm.count) / 32_000
            owner.isDedicatedRecording = true
            try context.save()
        } catch {
            (owner.audioPath, owner.duration, owner.isDedicatedRecording) = previous
            try? AudioStorage.removeFile(atRelativePath: path)
            throw SyncError.storage
        }
    }

    func withdraw() async {
        await perform { client in
            try await client.withdraw()
            voices.removeAll(where: \.mine)
            try await loadPeople(client)
            return "Withdrawn. Teammates can no longer get your voiceprint."
        }
    }

    /// Whether this device already uses a voice from the team.
    static func uses(_ voice: TeamVoice, _ speaker: EnrolledSpeaker) -> Bool {
        speaker.hasSample && TeamSample.id(for: speaker.audioPath) == voice.id
    }

    /// Your own shared voice can stand in for you on a device that has no
    /// recording of you yet.
    func canUse(_ voice: TeamVoice, among speakers: [EnrolledSpeaker]) -> Bool {
        !voice.mine || (sharesPeople == true && !speakers.contains { $0.isMe && $0.hasSample })
    }

    func use(_ voice: TeamVoice) async {
        await perform { client in
            let print: Voiceprint
            if let shared = voice.voiceprint {
                print = shared
            } else {
                // Its owner's app hasn't replaced this recording yet. Keep only a voiceprint of it.
                print = try await voiceprint(of: client.downloadVoice(voice.id))
            }
            try requireIdle()
            guard print.model == VoiceprintNaming.model else {
                return "\(voice.name)’s voiceprint comes from a different version of Cheerio. Update Cheerio on both devices."
            }
            let path = TeamSample.path(voice.id)
            let enrolled = try speakers()
            guard canUse(voice, among: enrolled) else { return "This device already has a recording of you." }
            let person = people.first { $0.voiceId == voice.id }?.id
            let guest = guests.first { $0.voiceId == voice.id }?.id
            let existing = enrolled.first {
                TeamSample.id(for: $0.audioPath) == voice.id || (voice.mine && $0.isMe) || (person != nil && $0.serverPersonID == person)
                    || (guest != nil && $0.serverGuestID == guest)
            }
            // Someone whose earlier recording was replaced keeps their history here.
            guard existing?.hasSample != true else { return "This person is already in Participants." }
            let file = try AudioStorage.url(forRelativePath: path)
            // A voiceprint has no length. This only says that there is a voice here.
            let duration = EnrolledSpeaker.recommendedDuration
            let previous = existing.map { ($0.audioPath, $0.duration) }
            var added: EnrolledSpeaker?
            do {
                try TeamSample.save(print, to: file)
                if let existing {
                    existing.audioPath = path
                    existing.duration = duration
                } else {
                    let shared = (person ?? guest).flatMap { SharedPeople.names(people: people, guests: guests)[$0] } ?? voice.name
                    let name = SharedPeople.label(shared, for: nil, isMe: voice.mine, among: enrolled, ownNames: ownNames)
                    let speaker = EnrolledSpeaker(name: name, audioPath: path, duration: duration)
                    speaker.isMe = voice.mine
                    speaker.serverPersonID = person
                    speaker.serverGuestID = guest
                    context.insert(speaker)
                    added = speaker
                }
                try context.save()
            } catch {
                if let added { context.delete(added) }
                if let existing, let previous { (existing.audioPath, existing.duration) = previous }
                try? AudioStorage.removeFile(atRelativePath: path)
                throw SyncError.storage
            }
            return voice.mine ? "This device can now recognize you." : "Added to Participants. Choose the voice under “Who was here”."
        }
    }

    private func removeWithdrawn(keeping ids: Set<UUID>) throws {
        // Files can outlive their row after a crash or a failed removal in
        // Participants. Scan the dedicated directory even if there are no rows, and
        // keep only the files that somebody here still uses.
        let speakers = try self.speakers()
        try TeamSample.removeWithdrawnFiles(keeping: TeamSample.inUse(ids, by: speakers))
        for speaker in SharedPeople.releaseSamples(keeping: ids, from: speakers) { context.delete(speaker) }
        try context.save()
    }
}
